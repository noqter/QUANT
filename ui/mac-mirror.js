// The ordinary image loop takes over whenever this optional receiver returns.
let activeMacMirror;
function stopMacMirror() {
  activeMacMirror?.();
}

async function startMacMirror() {
  if (!alive || mode !== 'second' || typeof VideoDecoder !== 'function' ||
      typeof VideoDecoder.isConfigSupported !== 'function' ||
      typeof EncodedVideoChunk !== 'function' || typeof AbortController !== 'function') return;
  stopMacMirror();
  const canvas = el('videoDisplay'), image = el('display');
  if (!canvas || !image) return;
  // Omitting description selects Annex B. Each IDR includes the SPS and PPS.
  const config = {codec: 'avc1.42E01F', optimizeForLatency: true};
  let context, decoder, controller, wake, deadline, watchdog;
  let stopped = false, first, pending, retries = 0, timestamp = 0;
  const pictures = [];
  let presentation, lastDraw = -Infinity;

  // A slow connection can deliver several pictures in a single reply. Space
  // those draws across refreshes without delaying normally spaced 30 Hz input.
  function paint() {
    presentation = null;
    if (stopped || !alive || document.hidden) {
      pictures.splice(0).forEach(frame => frame.close());
      return;
    }
    const now = performance.now(), wait = lastDraw + 20 - now;
    if (wait > 1) {
      presentation = setTimeout(paint, wait);
      return;
    }
    const frame = pictures.shift();
    try {
      const w = frame.displayWidth, h = frame.displayHeight;
      if (canvas.width !== w || canvas.height !== h) {
        canvas.width = w;
        canvas.height = h;
      }
      context.drawImage(frame, 0, 0, w, h);
      image.hidden = true;
      canvas.hidden = false;
      lastDraw = now;
      if (pictures.length) presentation = setTimeout(paint, 20);
    } catch { stop(); }
    finally { frame.close(); }
  }

  function reset() {
    clearTimeout(presentation);
    presentation = null;
    lastDraw = -Infinity;
    pictures.splice(0).forEach(frame => frame.close());
    clearTimeout(watchdog);
    controller?.abort();
    const old = decoder;
    decoder = null;
    if (old && old.state !== 'closed') old.close();
  }
  function visibility() {
    // A long-poll reply can already be in transit. Discard its decoder and
    // ask for a new independent frame when the page becomes visible again.
    if (document.hidden) reset();
    else wake?.();
  }
  function stop() {
    if (stopped) return;
    stopped = true;
    activeMacMirror = null;
    document.removeEventListener('visibilitychange', visibility);
    canvas.removeEventListener('contextlost', stop);
    clearTimeout(deadline);
    reset();
    wake?.();
    if (document.fullscreenElement === canvas) document.exitFullscreen().catch(() => {});
    canvas.hidden = true;
    canvas.width = canvas.height = 0;
    canvas.removeAttribute('style');
    image.hidden = false;
  }
  function open() {
    const current = new VideoDecoder({
      output(frame) {
        if (current !== decoder || !alive || document.hidden) return frame.close();
        clearTimeout(watchdog);
        pending--;
        if (pending) watchdog = setTimeout(stop, 1500);
        retries = 0;
        // Only decoded frames can be skipped without losing the reference chain.
        if (pictures.length >= 3) pictures.shift().close();
        pictures.push(frame);
        if (presentation == null) paint();
      },
      error() { if (current === decoder) stop(); }
    });
    decoder = current;
    decoder.configure(config);
    first = true;
    pending = 0;
  }

  activeMacMirror = stop;
  try {
    const support = await Promise.race([
      VideoDecoder.isConfigSupported(config),
      new Promise(resolve => { wake = resolve; deadline = setTimeout(resolve, 1500); })
    ]);
    clearTimeout(deadline);
    wake = null;
    if (!support?.supported || !alive || stopped) return;
    context = canvas.getContext('2d', {alpha: false});
    if (!context) return;
    document.addEventListener('visibilitychange', visibility);
    canvas.addEventListener('contextlost', stop);
    while (alive && !stopped) {
      if (document.hidden) {
        await new Promise(resolve => { wake = resolve; });
        wake = null;
        continue;
      }
      const key = !decoder;
      if (key) open();
      const current = decoder;
      controller = new AbortController();
      deadline = setTimeout(stop, 2500);
      try {
        const headers = {'X-Video': key ? 'key' : '1', 'X-Wait': '1'};
        const response = await request('get', undefined, headers, controller.signal);
        if (current !== decoder || !alive || response.status === 204) continue;
        if (response.status !== 200 || !response.headers.get('Content-Type')?.startsWith('application/octet-stream')) return;
        const buffer = await response.arrayBuffer();
        if (current !== decoder || !alive || document.hidden) continue;
        const view = new DataView(buffer);
        if (!view.byteLength) return;
        let count = 0;
        for (let i = 0; i < view.byteLength;) {
          if (++count > 8 || i + 5 > view.byteLength) return;
          const kind = view.getUint8(i), size = view.getUint32(i + 1);
          i += 5;
          if ((kind !== 1 && kind !== 2) || !size || size > 1048576 || i + size > view.byteLength) return;
          // Dependent pictures cannot be dropped individually. On a gap or
          // slow decoder, throw away the chain and restart with a fresh IDR.
          if ((first && kind !== 1) || pending >= 12) {
            if (++retries > 2) return;
            reset();
            break;
          }
          if (!pending) watchdog = setTimeout(stop, 1500);
          pending++;
          timestamp += 33333;
          decoder.decode(new EncodedVideoChunk({
            type: kind === 1 ? 'key' : 'delta',
            timestamp,
            data: new Uint8Array(buffer, i, size)
          }));
          first = false;
          i += size;
        }
      } catch {
        if (current === decoder) return;
      } finally {
        clearTimeout(deadline);
        controller = null;
      }
    }
  } catch { /* Unsupported codec or unusable canvas. Continue with JPEG. */ }
  finally { stop(); }
}
