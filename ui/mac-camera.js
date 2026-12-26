// Browser encoders may return length-prefixed AVC and a separate avcC
// description. Convert that form only, keeping Annex B on the zero-copy path.
function makeAVCNormalizer() {
  let params = null, field = 0;
  return function normalize(bytes, key, metadata) {
    const config = metadata?.decoderConfig;
    if (config?.description) {
      // An AVCDecoderConfigurationRecord carries parameter sets separately
      // and specifies the number of bytes in each NAL length field.
      const desc = config.description;
      const data = ArrayBuffer.isView(desc)
        ? new Uint8Array(desc.buffer, desc.byteOffset, desc.byteLength)
        : new Uint8Array(desc);
      if (data.length < 11 || data[0] !== 1 || data[1] !== 66 || (data[5] & 31) !== 1) throw Error('avc-config');
      field = 1 + (data[4] & 3);
      if (field === 3) throw Error('avc-length');
      let offset = 6;
      params = [7, 8].map(kind => {
        if (kind === 8 && data[offset++] !== 1) throw Error('avc-pps');
        const size = 256 * data[offset] + data[offset + 1];
        offset += 2;
        if (!(size >= 4 && offset + size <= data.length) || (data[offset] & 31) !== kind) throw Error('avc-params');
        const nal = data.slice(offset, offset + size);
        offset += size;
        return nal;
      });
    } else if (config) {
      params = null;
    }
    if (!params) return bytes;
    const units = key ? [...params] : [];
    for (let i = 0; i < bytes.length;) {
      if (i + field > bytes.length || units.length > 6410) throw Error('avc-length');
      let n = 0;
      for (let j = 0; j < field; j++) n = n * 256 + bytes[i++];
      if (!n || i + n > bytes.length) throw Error('avc-length');
      const kind = bytes[i] & 31;
      if (kind !== 7 && kind !== 8) units.push(bytes.subarray(i, i + n));
      i += n;
    }
    const size = units.reduce((sum,nal) => sum + 4 + nal.length, 0);
    if (size > 640000) throw Error('avc-large');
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

// The Mac camera page owns capture, scheduling and transport. This encoder owns
// at most one submitted frame, so a dropped packet cannot leave dependent
// pictures sitting in a queue. The scheduler calls draw() again on fresh input.
function startAVCCamera({video, current, running, send, fallback, status, adaptive = false}) {
  let closed = false, generation = 0, encoder, timer, pending;
  let peak, normal, compact, applied, pressure = 0;
  let width = 0, height = 0, canvas, context;
  let lastStamp = -1, lastKey = -Infinity, sinceKey = 0, needKey = true;
  let first = true, slow = 0, compatible = false, normalize;

  function release() {
    generation++;
    clearTimeout(timer);
    pending = null;
    const previous = encoder;
    encoder = null;
    peak = normal = compact = applied = null;
    if (previous && previous.state !== 'closed') previous.close();
    canvas = context = null;
  }
  function stop() {
    if (closed) return;
    closed = true;
    release();
  }
  function fail(reason = 'encoder') {
    if (closed) return;
    stop();
    if (running()) fallback(reason);
  }

  function setRate(limited) {
    const fixed = normal && compact === normal;
    normal = limited ? {...peak, bitrate: 2500000} : peak;
    compact = fixed ? normal : {...normal, bitrate: Math.round(normal.bitrate * 0.55)};
    pressure = 0;
  }

  // Large formats start conservatively. An acknowledged packet measures a
  // lower bound on usable throughput including the round trip. Apply changes
  // only at the next draw, never while an input is still being encoded.
  function feedback(ms, size) {
    if (compatible || !adaptive || !applied || peak.bitrate <= 2550000) return;
    pressure = ms > 125 ? pressure + 1 : 0;
    if (normal === peak) {
      if (pressure >= 4 || (ms > 320 && size >= 80000)) setRate(true);
    } else if (ms > 0 && size >= 20000 && size * 8 > 3500 * ms) {
      setRate(false);
    }
  }

  // An Annex B key must be independently decodable, including after a dropped
  // upload or a rotation. Reject AVCC length prefixes and non-baseline streams.
  function validAccessUnit(bytes, key) {
    if (bytes[0] || bytes[1] || !(bytes[2] === 1 || (!bytes[2] && bytes[3] === 1))) return false;
    let sps = false, pps = false;
    for (let i = 2; i + 1 < bytes.length; i++) {
      if (bytes[i] !== 1 || bytes[i - 1] || bytes[i - 2]) continue;
      const type = bytes[i + 1] & 31;
      if (type === 7) sps = bytes[i + 2] === 66 && !!(bytes[i + 3] & 64);
      if (type === 8) pps = true;
      if (type === 5) return key && sps && pps;
      if (type === 1) return !key;
    }
    return false;
  }

  function output(chunk, metadata) {
    if (!running()) return stop();
    clearTimeout(timer);
    const job = pending;
    pending = null;
    const key = chunk.type === 'key';
    // WebKit can round timestamps down by a microsecond. The generation and
    // single outstanding frame identify the output without timestamp equality.
    if (!job || (job.key && !key) ||
        chunk.byteLength < 5 || chunk.byteLength > 640000) return fail('output');
    // Ignore hardware startup cost, but never let a slow path accumulate lag.
    slow = !first && performance.now() - job.start > 60 ? slow + 1 : 0;
    first = false;
    if (slow >= 4) return fail('slow');
    try {
      let bytes = new Uint8Array(chunk.byteLength);
      chunk.copyTo(bytes);
      try { bytes = normalize(bytes, key, metadata); }
      catch { return fail('bitstream'); }
      if (!validAccessUnit(bytes, key)) return fail('bitstream');
      // Some encoders restart with another IDR on a rate change. Leave those
      // at the normal rate to avoid a double burst on every keyframe.
      if (key && !job.key && sinceKey === 0 && applied === normal) compact = normal;
      needKey = !send(bytes, key);
      if (key && !needKey) {
        lastKey = job.stamp;
        sinceKey = 0;
      } else {
        sinceKey++;
      }
    } catch { fail(); }
  }

  async function configure(w, h) {
    release();
    width = w;
    height = h;
    first = needKey = true;
    slow = sinceKey = 0;
    const id = generation;
    const blocks = Math.ceil(w / 16) * Math.ceil(h / 16);
    const level = blocks <= 3600 ? '1F' : blocks <= 5120 ? '20' : '28';
    const config = {
      codec: 'avc1.42E0' + level, width: w, height: h,
      avc: {format: 'annexb'}, latencyMode: 'realtime',
      hardwareAcceleration: 'prefer-hardware', framerate: 30,
      bitrate: Math.round(Math.max(850000, Math.min(4000000, w * h * 4.85))),
      bitrateMode: 'variable'
    };
    timer = setTimeout(() => fail('setup'), 700);
    try {
      // Some mobile implementations reject an acceleration preference even
      // when the same baseline profile is available via their default path.
      let supported = false;
      const variants = [['annexb', 'prefer-hardware'], ['annexb', 'no-preference'], ['avc', 'no-preference']];
      for (const [format, acceleration] of variants) {
        config.hardwareAcceleration = acceleration;
        config.avc.format = format;
        try { supported = (await VideoEncoder.isConfigSupported(config)).supported; }
        catch { supported = false; }
        if (id !== generation) return;
        if (!running()) return stop();
        if (supported) break;
      }
      if (!supported) return fail('profile');
      normalize = makeAVCNormalizer();
      encoder = new VideoEncoder({
        output: (chunk, metadata) => { if (id === generation) output(chunk, metadata); },
        error: error => {
          if (id !== generation) return;
          if (!compatible && (first || pending?.reconfigured)) return retry();
          if (error?.name === 'NotSupportedError') return fail('profile');
          fail(first ? 'startup' : 'encoder');
        }
      });
      // A large IDR blocks every following upload on slower Wi-Fi. Limit its
      // burst, then restore detail on the next input after encoding completes.
      peak = config;
      setRate(adaptive && config.bitrate > 2550000);
      if (compatible) compact = normal;
      encoder.configure(compact);
      applied = compact;
      clearTimeout(timer);
    } catch {
      if (id === generation) fail('setup');
    }
  }

  // A camera-backed VideoFrame can be rejected even when the configuration
  // is supported. Retry once with an upright canvas and a fixed startup rate.
  function retry() {
    compatible = true;
    configure(width, height);
  }

  function sample(stamp) {
    // Avoid a canvas round trip for a matching, upright capture. The video
    // element applies rotation metadata when a canvas redraw is necessary.
    if (!compatible && !canvas && video.videoWidth === width && video.videoHeight === height) {
      try {
        const frame = new VideoFrame(video, {timestamp: stamp});
        if (frame.codedWidth === width && frame.codedHeight === height && !frame.rotation && !frame.flip) return frame;
        frame.close();
      } catch { /* Some implementations support only canvas input. */ }
    }
    if (!canvas) {
      canvas = document.createElement('canvas');
      canvas.width = width;
      canvas.height = height;
      context = canvas.getContext('2d', {alpha: false});
    }
    context.drawImage(video, 0, 0, width, height);
    return new VideoFrame(canvas, {timestamp: stamp});
  }

  function draw(now) {
    if (closed) return;
    if (!running()) return stop();
    const vw = video.videoWidth, vh = video.videoHeight;
    if (!vw || !vh || video.readyState < 2) return;
    const scale = Math.min(1, (resolution || 960) / Math.max(vw, vh));
    const w = Math.max(2, Math.floor(vw * scale / 2) * 2);
    const h = Math.max(2, Math.floor(vh * scale / 2) * 2);
    if (w !== width || h !== height) {
      configure(w, h);
      return;
    }
    if (!encoder || pending) return;
    const start = performance.now();
    const stamp = Math.max(lastStamp + 1, Math.round((Number.isFinite(now) ? now : start) * 1000));
    lastStamp = stamp;
    // HTTPS delivers in order. A dropped input still forces immediate recovery.
    const key = needKey || sinceKey >= 134 || stamp - lastKey >= 4500000;
    const mode = key ? compact : normal;
    const reconfigured = mode !== applied;
    let frame, reading = false;
    try {
      if (reconfigured) {
        encoder.configure(mode);
        applied = mode;
      }
      reading = true;
      frame = sample(stamp);
      pending = {start, stamp, key, reconfigured};
      timer = setTimeout(() => fail(first ? 'timeout' : 'stalled'), first ? 750 : 350);
      encoder.encode(frame, {keyFrame: key});
    } catch {
      if (!compatible && (first || reconfigured)) retry();
      else fail(reading && !frame ? 'input' : 'encoder');
    }
    finally { frame?.close(); }
  }

  if (typeof VideoFrame !== 'function' || typeof VideoEncoder !== 'function' ||
      typeof VideoEncoder.isConfigSupported !== 'function') timer = setTimeout(() => fail('api'), 0);
  return {draw, stop, feedback};
}

// Allow several HTTPS round trips to overlap, but limit queued input. The
// previous sequence lets the receiver restore decode order across sockets.
function startVideoUpload({video, current, running, fallback}) {
  const cancel = new AbortController(), queue = [];
  let active = true, previous = 0, pending = 0, slow = 0;
  let frames = 0, bytes = 0, since = performance.now(), encoder;
  function stop() {
    active = false;
    encoder?.stop();
    queue.length = 0;
    cancel.abort();
  }
  function fail(reason = 'transport') {
    if (!active) return;
    stop();
    if (running()) fallback(reason);
  }
  function flush() {
    if (!running() || !active || !queue.length || pending >= 3) return;
    const batch = [];
    let size = 0;
    while (queue.length && batch.length < 4 && size + queue[0].length <= 640005) {
      size += queue[0].length;
      batch.push(queue.shift());
    }
    const now = performance.now(), seq = ++seqMedia;
    const headers = {'X-Sequence': String(seq), 'X-Previous': String(previous)};
    previous = seq;
    pending++;
    const deadline = setTimeout(() => fail('network'), 1500);
    request('video', new Blob(batch), headers, cancel.signal).then(() => {
      if (!active || !running()) return;
      const end = performance.now(), elapsed = end - since;
      encoder.feedback?.(end - now, size);
      slow = end - now > 470 ? slow + 1 : 0;
      if (slow >= 4) return fail('network');
      frames += batch.length;
      bytes += size;
      if (elapsed >= 1000) {
        const rate = Math.round(1000 * frames / elapsed);
        const scale = Math.min(1, (resolution || 960) / Math.max(video.videoWidth, video.videoHeight));
        const w = Math.floor(video.videoWidth * scale / 2) * 2;
        const h = Math.floor(video.videoHeight * scale / 2) * 2;
        statusLine('H.264 · ' + w + ' × ' + h + ' · ' + rate + ' fps · ' +
                   (bytes * 8 / elapsed / 1000).toFixed(1) + ' Mbit/s');
        frames = bytes = 0;
        since = end;
      }
    }).catch(error => {
      if (error?.message === '415') fail('decoder');
      else if (error?.message === '409' || error?.message === '429') fail('order');
      else fail('transport');
    }).finally(() => {
      clearTimeout(deadline);
      pending--;
      flush();
    });
  }
  function send(data, key) {
    if (!active || !running() || queue.length >= 3) return false;
    const packet = new Uint8Array(5 + data.length);
    packet[0] = key ? 1 : 2;
    new DataView(packet.buffer).setUint32(1, data.length);
    packet.set(data, 5);
    queue.push(packet);
    flush();
    return true;
  }
  encoder = startAVCCamera({video, current, running, send, fallback: fail, adaptive: true});
  return {
    draw(now) { if (active && queue.length < 3) encoder.draw(now); },
    stop
  };
}
