// WebKit can deliver length-prefixed AVC with the SPS and PPS in avcC.
// Retain those parameter sets for every keyframe from this encoder.
function makeAVCNormalizer() {
  let params, field;
  return function normalize(bytes, key, metadata) {
    const config = metadata?.decoderConfig;
    if (config) {
      params = null;
      const desc = config.description;
      if (desc) {
        const data = ArrayBuffer.isView(desc)
          ? new Uint8Array(desc.buffer, desc.byteOffset, desc.byteLength)
          : new Uint8Array(desc);
        if (data[0] !== 1 || data[1] !== 66 || (data[5] & 31) !== 1) throw Error();
        field = 1 + (data[4] & 3);
        if (field === 3) throw Error();
        let at = 6;
        params = [7, 8].map(kind => {
          if (kind === 8 && data[at++] !== 1) throw Error();
          const size = 256 * data[at] + data[at + 1];
          at += 2;
          if (!(size >= 4 && at + size <= data.length) || (data[at] & 31) !== kind) throw Error();
          const nal = data.slice(at, at + size);
          at += size;
          return nal;
        });
      }
    }
    if (!params) return bytes;
    const units = key ? [...params] : [];
    for (let i = 0; i < bytes.length;) {
      if (i + field > bytes.length || units.length > 6400) throw Error();
      let size = 0;
      for (let j = 0; j < field; j++) size = size * 256 + bytes[i++];
      if (!size || i + size > bytes.length) throw Error();
      const kind = bytes[i] & 31;
      if (kind !== 7 && kind !== 8) units.push(bytes.subarray(i, i + size));
      i += size;
    }
    const size = units.reduce((sum, nal) => sum + 4 + nal.length, 0);
    if (size > 640000) throw Error();
    const result = new Uint8Array(size);
    let at = 0;
    for (const nal of units) {
      result[at + 3] = 1;
      result.set(nal, at + 4);
      at += 4 + nal.length;
    }
    return result;
  };
}

function validCameraUnit(bytes, key) {
  if (bytes[0] || bytes[1] || !(bytes[2] === 1 || (!bytes[2] && bytes[3] === 1))) return false;
  let sps = false, pps = false;
  for (let i = 2; i + 1 < bytes.length; i++) {
    if (bytes[i] !== 1 || bytes[i - 1] || bytes[i - 2]) continue;
    const kind = bytes[i + 1] & 31;
    if (kind === 7) sps = bytes[i + 2] === 66;
    if (kind === 8) pps = true;
    if (kind === 5) return key && sps && pps;
    if (kind === 1) return !key && !sps && !pps;
  }
  return false;
}

function startCameraSender({video, resolution, running, send, status, error}) {
  // Scale and target bitrate relative to full input. Auto starts at 720p
  // on a 1080p camera. Give motion priority over extra detail.
  const rates = [[1,.8],[1,.62],[1,.46],[2/3,.385],[2/3,.26],[2/3,.18],[.5,.13],[.375,.09],[.25,.06]];
  // After hitting the floor, wait for a stable link. Then climb quickly
  // through the intermediate steps until HD is restored.
  const videoPace = () => new Pace(rates, level => level > 3 && level < rates.length - 1 ? 950 : 1900);
  // Once a large unit is in flight, leave room for it to clear before
  // sampling more frames. Never discard an already encoded reference.
  const startupBytes = 64 * 1024, windowBytes = 96 * 1024;
  let pace = videoPace(), drain, goodput = 0, validUntil = 0;
  if (!resolution && Math.max(video.videoWidth, video.videoHeight) > 1280) pace.level = 3;
  let controller = new AbortController(), pending = 0, pendingBytes = 0;
  let frames = 0, bytes = 0, since = performance.now(), reason = '', note = '';
  let reset = false, failures = 0, healthy = 0, retryAt = Infinity, triedAgain = false;
  let encoder, applied, generation = 0, timer, forceCanvas = false;
  let lastKey = -Infinity, requestedKey = -Infinity;
  let busy = false, preferAVC = false, ceiling = 1920;
  let latency = 'quality';
  let canvas, context, refreshID, videoID, seen = since, stable = 0, polling = false;
  let lastStamp = -1, lastDraw = -Infinity, lastSample = -Infinity, signature, probe;
  const submitted = [];
  pace.since = since;
  const active = () => !controller.signal.aborted && running();
  const unsupported = t('Telefon nepodporuje H.264', 'H.264 unavailable on this phone');
  const stalled = t('H.264 neodpovídá', 'H.264 timed out');
  const failed = t('Kódování H.264 selhalo', 'H.264 encoding failed');

  function release() {
    generation++;
    clearTimeout(timer);
    submitted.length = 0;
    signature = null; // A fresh encoder needs a first image even if the scene is static.
    busy = false;
    if (encoder && encoder.state !== 'closed') encoder.close();
    encoder = null;
  }
  function stop() {
    controller.abort();
    release();
    cancelAnimationFrame(refreshID);
    video.cancelVideoFrameCallback?.(videoID);
  }
  function restart() {
    controller.abort();
    release();
    controller = new AbortController();
    pending = pendingBytes = healthy = 0;
    drain = null;
    reset = true;
  }
  function fallback(code, message) {
    if (reason || !active()) return;
    restart();
    pace = new Pace();
    // Start smaller than 720p to avoid congesting the very link we're recovering.
    if (!resolution) pace.level = 2;
    frames = bytes = failures = 0;
    since = pace.since = performance.now();
    reason = code;
    note = '\n' + message;
    if (!triedAgain && ['upload','timeout','encode'].includes(code)) retryAt = since + 4000;
    status('JPEG' + note);
  }
  // Missing network references require a new keyframe. Don't permanently
  // switch to bandwidth-heavy JPEG because a single POST failed.
  function recover(code, message) {
    if (!active() || reason) return;
    if (++failures > 2) return fallback(code, message);
    if (code === 'decode' || code === 'format') preferAVC = true;
    if (code === 'timeout' || code === 'encode') latency = 'realtime';
    if (code === 'frame' || code === 'encode' || code === 'timeout') forceCanvas = true;
    restart();
    if (code !== 'upload' || failures > 1) pace.lower(performance.now(), code === 'size' || failures > 1 ? 2 : 1);
  }
  function requestFailed(code) {
    if (code === '401' || code === '403' || code === '404') return error();
    if (reason) {
      // JPEGs are independent. One delayed or lost upload must not stop capture.
      if (++failures > 5) return error();
      pace.lower(performance.now());
      return;
    }
    if (code === '504') return recover('upload', t('Přenos H.264 neodpovídá', 'H.264 upload timed out'));
    if (code === '415' || code === '502') return recover('decode', t('Mac odmítl H.264', 'Mac rejected H.264'));
    recover('upload', t('Přenos H.264 selhal', 'H.264 upload failed'));
  }
  // Reserve room for keyframes. A single estimate never forces the
  // smallest size. Sustained congestion can still take that last step.
  function fit(now, budget, bitrate, level) {
    let target = pace.level;
    while (target < rates.length - 2 && bitrate * rates[target][1] > budget * rates[level][1]) target++;
    if (target > pace.level) pace.lower(now, target - pace.level);
  }
  // Estimate the drain rate over several slow replies. A burst of
  // acknowledgements after a short interruption does not count as a drop.
  function pressure(now, size, delay, bitrate, level) {
    if (healthy < 5 || pending < 3 || delay < 160) { drain = null; return; }
    if (!drain || now - drain.start > 900) {
      drain = {start:now, bytes:0, replies:1};
      return;
    }
    const span = now - drain.start;
    drain.bytes += size;
    if (++drain.replies < 3 || span < 160) return;
    const bytes = drain.bytes;
    drain = null;
    if (bytes >= 16 * 1024) fit(now, bytes * 8000 / span * .42, bitrate, level);
  }
  async function upload(body, key, w, h) {
    if (!active()) return;
    const {signal} = controller;
    const headers = {'X-Sequence': String(++seqMedia)};
    if (reason) headers['X-Fallback'] = reason;
    else {
      headers['X-Key'] = key ? '1' : '0';
      if (reset && key) { headers['X-Reset'] = '1'; reset = false; }
    }
    const size = body.byteLength ?? body.size, start = performance.now(), level = pace.level;
    const targetRate = applied?.bitrate;
    pending++;
    pendingBytes += size;
    const timeout = setTimeout(() => {
      if (signal.aborted || !active()) return;
      if (reason) restart();
      requestFailed('504');
    }, reason ? 1200 : 750);
    try {
      await send(reason ? 'put' : 'video', body, headers, signal);
      if (signal.aborted || !active()) return;
      const now = performance.now(), elapsed = now - since;
      // Large pictures give a better rate estimate than latency-bound deltas.
      // React immediately to a faster link and smooth isolated slow replies.
      if (!reason && !resolution && size >= 32 * 1024 && now > start) {
        const rate = size * 8000 / (now - start);
        goodput = now < validUntil ? Math.max(rate, goodput * .75 + rate * .25) : rate;
        validUntil = now + 4500;
      }
      // The first reply also includes decoder startup. Don't treat that
      // delay or the initial queue limit as sustained network congestion.
      if (!reason && !healthy) {
        pace.count(Math.max(now, pace.from));
        if (key && size >= startupBytes && now - start > 180 && level === pace.level) {
          fit(now, size * 8000 / (now - start) * .35, targetRate, level);
        }
      }
      if (!reason && !resolution) pressure(now, size, now - start, targetRate, level);
      // React quickly to a full queue, but don't punish a high, stable RTT.
      if ((reason || healthy >= 5) && level === pace.level && now - start > 240 && now - pace.since > 450 && pending >= 3)
        pace.lower(now, now - start > 400 ? 2 : 1);
      healthy++;
      if (reason || healthy >= 15) failures = 0;
      frames++;
      bytes += size;
      if (elapsed >= 1000) {
        status((reason ? 'JPEG' : 'H.264') + ' · ' + w + ' × ' + h + ' · ' +
          Math.round(1000 * frames / elapsed) + ' FPS · ' + (bytes * 8 / elapsed / 1000).toFixed(1) + ' Mbit/s' + note);
        frames = bytes = 0;
        since = now;
      }
    } catch (e) {
      if (!signal.aborted && active()) requestFailed(e.message);
    } finally {
      clearTimeout(timeout);
      if (!signal.aborted) { pending--; pendingBytes -= size; }
    }
  }

  function paint(w, h) {
    if (!canvas) {
      canvas = document.createElement('canvas');
      context = canvas.getContext('2d', {alpha:false});
    }
    if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
    context.drawImage(video, 0, 0, w, h);
    return canvas;
  }
  function sample(w, h, timestamp) {
    // WebKit can expose a landscape buffer with a portrait display transform.
    if (!forceCanvas && video.videoWidth === w && video.videoHeight === h) {
      try {
        const frame = new VideoFrame(video, {timestamp});
        if (frame.codedWidth === w && frame.codedHeight === h && !frame.rotation && !frame.flip) return frame;
        frame.close();
      } catch { forceCanvas = true; }
    }
    return new VideoFrame(paint(w, h), {timestamp});
  }
  // Real-time WebKit can dequeue an input without producing any output.
  // Keep feeding fresh pictures. A later baseline frame retires earlier
  // skipped timestamps. Only actual outputs get a network sequence number.
  function encoded(chunk, metadata, normalize) {
    const key = chunk.type === 'key';
    const match = submitted.findIndex(ts => Math.abs(ts - chunk.timestamp) < 100);
    if (!submitted.length || (lastKey === -Infinity && !key)) return recover('format', failed);
    // A dequeued picture can still arrive late. Its own slot may have
    // expired, but its successors and their reference chain remain valid.
    const late = match < 0 && chunk.timestamp < submitted[0] - 100;
    if (!late) submitted.splice(0, Math.max(1, match + 1));
    if (pending >= 5) return recover('upload', stalled);
    clearTimeout(timer);
    if (submitted.length) timer = setTimeout(() => recover('timeout', stalled), 450);
    if (chunk.byteLength > 640000) return recover('size', failed);
    try {
      const data = new Uint8Array(chunk.byteLength);
      chunk.copyTo(data);
      const unit = normalize(data, key, metadata);
      if (!validCameraUnit(unit, key)) return recover('format', failed);
      if (key) lastKey = performance.now();
      upload(unit, key, applied.width, applied.height);
    } catch { recover('format', failed); }
  }
  async function configure(width, height, bitrate) {
    release();
    busy = true;
    const id = generation, normalize = makeAVCNormalizer();
    const blocks = Math.ceil(width / 16) * Math.ceil(height / 16);
    const level = blocks <= 3600 ? '1F' : blocks <= 5120 ? '20' : '28';
    timer = setTimeout(() => fallback('probe', stalled), 1000);
    try {
      // WebKit's realtime rate control can skip many consecutive inputs on
      // motion. Prefer quality, but cap the queue and switch to realtime if
      // the implementation buffers the first frames instead of sending them.
      const variants = [['annexb','prefer-hardware'], ['annexb','no-preference'], ['avc','no-preference']];
      if (preferAVC) variants.reverse();
      for (const [format, hardwareAcceleration] of variants) {
        const config = {
          codec: 'avc1.42E0' + level, width, height, bitrate, framerate: 30,
          avc: {format}, latencyMode: latency, hardwareAcceleration
        };
        let supported = false;
        try { supported = (await VideoEncoder.isConfigSupported(config)).supported; } catch {}
        if (generation !== id || !active()) return;
        if (!supported) continue;
        encoder = new VideoEncoder({
          output(chunk, metadata) {
            if (generation === id && active()) encoded(chunk, metadata, normalize);
          },
          error() { if (generation === id) recover('encode', failed); }
        });
        lastKey = requestedKey = -Infinity;
        encoder.configure(config);
        applied = config;
        clearTimeout(timer);
        busy = false;
        return;
      }
      // Full HD may be unsupported even when a smaller profile works.
      if (latency === 'quality') {
        latency = 'realtime';
        release();
      } else if (Math.max(width,height) > 960) {
        ceiling = Math.max(width,height) > 1280 ? 1280 : 960;
        release();
      } else fallback('probe', unsupported);
    } catch { if (generation === id) recover('encode', failed); }
  }

  function jpeg(w, h, quality) {
    const id = generation;
    busy = true;
    function failedJPEG() {
      if (generation !== id || !active()) return;
      release();
      canvas = context = null;
      requestFailed();
    }
    timer = setTimeout(failedJPEG, 500);
    try {
      paint(w,h).toBlob(blob => {
        if (generation !== id || !active()) return;
        clearTimeout(timer);
        busy = false;
        if (!blob) return failedJPEG();
        if (blob.size > 630000) return pace.lower(performance.now());
        upload(blob, false, w, h);
      }, 'image/jpeg', quality);
    } catch { clearTimeout(timer); failedJPEG(); }
  }

  function draw(fresh) {
    const now = performance.now(), vw = video.videoWidth, vh = video.videoHeight;
    if (!vw || !vh || video.readyState < 2 || now - lastDraw < 8) return;
    if (reason && now >= retryAt && !busy && healthy >= 10) {
      restart();
      triedAgain = true;
      retryAt = Infinity;
      pace = videoPace();
      pace.level = 4;
      pace.since = since = now;
      reason = note = '';
      frames = bytes = failures = 0;
    }
    // A real-time encoder may silently discard several pictures in a row.
    // Once dequeued, retire a missing input after three frame intervals.
    if (latency === 'realtime' && submitted.length === 3 && encoder?.encodeQueueSize === 0 &&
        now * 1000 - submitted[0] >= 95000) submitted.shift();
    const full = reason ? pending >= 4 || pendingBytes > 160000
      : pendingBytes >= (healthy ? windowBytes : startupBytes) || pending + submitted.length >= 5 ||
        submitted.length >= 3 || encoder?.encodeQueueSize >= 2;
    // A larger first picture temporarily fills the byte window. Wait
    // for normal traffic before judging the new size.
    if (!reason && pendingBytes >= windowBytes && now - pace.raised < 350) return;
    const limit = reason ? resolution || 1280 : Math.min(ceiling, resolution || 1920);
    const scale = Math.min(1, limit / Math.max(vw, vh), Math.sqrt(2073600 / (vw * vh)));
    const pixels = vw * vh * scale * scale;
    // Leave room for bursts when trying a higher resolution in Auto.
    const level = pace.level;
    const canRaise = !!reason || !!resolution || !level || now >= validUntil ||
      rates[level][0] === rates[level - 1][0] ||
      goodput >= pixels * 3 * rates[level - 1][1] * 1.35;
    if (!pace.take(now, busy || full, fresh, canRaise)) return;
    // Keep the sample up to date if the clocks overlap during recovery.
    if (polling && !changedImage() && !fresh) return;
    if (!fresh) lastSample = now;
    lastDraw = now;
    const [size, quality] = pace.steps[pace.level];
    const w = 2 * Math.floor(vw * scale * size / 2), h = 2 * Math.floor(vh * scale * size / 2);
    if (reason) return jpeg(w, h, quality);
    const bitrate = Math.max(220000, Math.round(pixels * 3 * quality));
    // A rate change can keep its references. Reopening at the same size
    // forces a large keyframe exactly when the link is already busy.
    if (encoder && applied.width === w && applied.height === h && applied.bitrate !== bitrate) {
      try {
        const next = {...applied, bitrate};
        encoder.configure(next);
        applied = next;
      } catch { release(); }
    }
    if (!encoder || applied.width !== w || applied.height !== h) {
      // A resize forces a fresh independent picture. Let the previous
      // backlog drain first so the two sizes don't compete for the link.
      if (pendingBytes > 24 * 1024) { signature = null; return; }
      configure(w, h, bitrate);
      return;
    }
    let frame;
    try {
      lastStamp = Math.max(lastStamp + 1, Math.round(now * 1000));
      frame = sample(w, h, lastStamp);
      if (!submitted.length) timer = setTimeout(() => recover('timeout', stalled), lastKey === -Infinity ? 800 : 450);
      // Even an encoder that always buffers one input needs a refresh.
      const keyFrame = now - Math.max(lastKey, requestedKey) >= 4000;
      if (keyFrame) requestedKey = now;
      submitted.push(lastStamp);
      encoder.encode(frame, {keyFrame});
    } catch {
      if (!forceCanvas) { forceCanvas = true; release(); }
      else recover(frame ? 'encode' : 'frame', failed);
    } finally { frame?.close(); }
  }

  // Safari sometimes delivers very few video callbacks. Poll only then,
  // avoiding repeated uploads of a stale image and duplicate frame counts.
  function changedImage() {
    if (!probe) {
      const small = document.createElement('canvas');
      small.width = 64; small.height = 36;
      probe = small.getContext('2d',{alpha:false,willReadFrequently:true});
    }
    if (!probe?.getImageData) return true;
    probe.drawImage(video,0,0,64,36);
    const pixels = new Uint32Array(probe.getImageData(0,0,64,36).data.buffer);
    const changed = !signature || pixels.some((v,i) => v !== signature[i]);
    signature = pixels;
    return changed;
  }
  function fresh() {
    if (!active()) return;
    videoID = video.requestVideoFrameCallback(fresh);
    const now = performance.now();
    stable = now - seen < 80 ? stable + 1 : 0;
    seen = now;
    // A scheduled animation callback can stall in WebKit. Only defer
    // to the fallback when it actually sampled a recent camera frame.
    if (stable >= 4) polling = false;
    if (!polling || now - lastSample >= 80) draw(true);
  }
  function refresh() {
    if (!active()) return;
    refreshID = requestAnimationFrame(refresh);
    if (!video.requestVideoFrameCallback || performance.now() - seen > 100) polling = true;
    if (polling) draw(false);
  }
  if (typeof VideoFrame !== 'function' || typeof VideoEncoder !== 'function' ||
      typeof VideoEncoder.isConfigSupported !== 'function') fallback('unavailable', unsupported);
  if (video.requestVideoFrameCallback) videoID = video.requestVideoFrameCallback(fresh);
  refresh();
  return {stop};
}
