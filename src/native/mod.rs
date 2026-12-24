use super::*;
use std::ffi::c_void;
use windows::Win32::Media::MediaFoundation as mf;

#[repr(C)]
struct Params {
    monitor: u32,
    window: u64,
    fps: u32,
    mbps: u32,
    height: u32,
    cursor: i32,
    test: i32,
    codec: i32,
    preset: i32,
    full: i32,
    hdr: i32,
}
unsafe extern "C" {
    fn vx_open(
        p: *const Params,
        result: *mut *mut c_void,
        w: *mut u32,
        h: *mut u32,
        codec: *mut i32,
    ) -> i32;
    fn vx_frame(d: *mut c_void, flags: i32, ts: i64) -> i32;
    fn vx_packet(
        d: *mut c_void,
        bytes: *mut *const u8,
        len: *mut u32,
        ts: *mut i64,
        key: *mut i32,
    ) -> i32;
    fn vx_close(d: *mut c_void);
}
/// Encoder choice passed to the native side: NVENC first for `auto`, then the
/// GPU vendor's Media Foundation encoder, then the Windows software encoder.
pub(super) fn codec_id(encoder: &str) -> i32 {
    match encoder {
        "nvenc" => 1,
        "hevc" => 2,
        "amf" | "qsv" => 3,
        "cpu" => 4,
        _ => 0,
    }
}
fn failure(code: i32) -> String {
    match code as u32 {
        0x887a0026 | 0x887a0005 | 0x887a0007 => "displayStalled".into(),
        _ if code == -10001 => "desktopDenied".into(),
        0x80070005 | 0x887a002b => "captureDenied".into(),
        _ if code == -8 => "windowGone".into(),
        _ => format!("Encoder {:#x}", code as u32),
    }
}
struct Encoder {
    ptr: *mut c_void,
    w: u32,
    h: u32,
    hevc: bool,
}
impl Drop for Encoder {
    fn drop(&mut self) {
        unsafe { vx_close(self.ptr) }
    }
}
#[cfg(test)]
const WITHOUT_DUPLICATION: u32 = -1i32 as u32;
impl Encoder {
    /// `test` > 0 encodes generated frames of that width instead of a display.
    fn open(cfg: &Options, test: u32) -> Result<Self> {
        Self::open_as(cfg, test, false)
    }
    /// `WITHOUT_DUPLICATION` captures the monitor as if Windows refused duplication.
    /// `hdr` forces the HDR path, so tests can run it on an SDR monitor.
    fn open_as(cfg: &Options, test: u32, hdr: bool) -> Result<Self> {
        let p = Params {
            monitor: cfg.monitor,
            window: cfg.window as u64,
            fps: cfg.fps,
            mbps: cfg.bitrate,
            height: cfg.height,
            cursor: cfg.cursor as i32,
            test: test as i32,
            codec: codec_id(&cfg.encoder),
            preset: match cfg.preset.as_str() {
                "fast" => 0,
                "quality" => 2,
                _ => 1,
            },
            full: cfg.full_color as i32,
            hdr: hdr as i32,
        };
        let mut e = Self {
            ptr: std::ptr::null_mut(),
            w: 0,
            h: 0,
            hevc: false,
        };
        let mut codec = 0;
        let status = unsafe { vx_open(&p, &mut e.ptr, &mut e.w, &mut e.h, &mut codec) };
        if status != 0 {
            return Err(failure(status));
        }
        e.hevc = codec & 0xff == 2;
        Ok(e)
    }
    /// Captures and submits a frame. False when the source did not change.
    /// `repeat` submits an unchanged source again for a constant frame rate.
    fn frame(&mut self, key: bool, repeat: bool, ms: u64) -> Result<bool> {
        let flags = key as i32 | (repeat as i32) << 1;
        match unsafe { vx_frame(self.ptr, flags, ms as i64 * 10_000) } {
            0 => Ok(false),
            1 => Ok(true),
            2 => {
                super::note("display reopened");
                Ok(false)
            }
            code => Err(failure(code)),
        }
    }
    fn packet(&mut self) -> Option<Frame> {
        let (mut ptr, mut len, mut ts, mut key) = (std::ptr::null(), 0, 0, 0);
        if unsafe { vx_packet(self.ptr, &mut ptr, &mut len, &mut ts, &mut key) } == 0 {
            return None;
        }
        let data = if ptr.is_null() {
            vec![]
        } else {
            unsafe { std::slice::from_raw_parts(ptr, len as usize) }.to_vec()
        };
        Some(Frame {
            ms: ts.max(0) as u64 / 10_000,
            key: key != 0,
            data: Arc::new(data),
        })
    }
}

// The replay clock is wall time, not the number of frames. A static desktop
// needs only the independent frame at the start of each second.
#[derive(Clone)]
struct Frame {
    ms: u64,
    key: bool,
    data: Arc<Vec<u8>>,
}
#[derive(Default)]
struct Ring {
    items: VecDeque<Frame>,
    bytes: usize,
}
impl Ring {
    fn push(&mut self, frame: Frame, secs: usize, limit: usize) {
        let cutoff = frame.ms.saturating_sub(secs as u64 * 1000);
        let mut frame = frame;
        if frame.key
            && let Some(prev) = self.items.back()
            && prev.key
            && prev.data == frame.data
        {
            frame.data = prev.data.clone();
        }
        self.bytes += frame.data.len();
        self.items.push_back(frame);
        // Keep the keyframe at or before the cutoff, so a clip is never
        // shorter than requested.
        while self.items.front().is_some_and(|f| {
            !f.key
                || self.bytes > limit
                || (f.ms < cutoff
                    && self
                        .items
                        .iter()
                        .skip(1)
                        .find(|f| f.key)
                        .is_some_and(|k| k.ms <= cutoff))
        }) {
            self.bytes -= self.items.pop_front().unwrap().data.len();
        }
    }
}
#[derive(Default)]
struct Audio {
    packets: VecDeque<(u64, Arc<[u8]>)>,
    next: u64,
    cap: usize,
}
struct Mixer(Arc<Mutex<Audio>>);
impl Write for Mixer {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        // Keep timestamps even when the audio endpoint is silent. Every silent
        // block shares the same immutable stereo PCM, including across clip saves.
        static SILENCE: std::sync::OnceLock<Arc<[u8]>> = std::sync::OnceLock::new();
        let pcm = if buf.len() == 7680 && buf.iter().all(|&b| b == 0) {
            SILENCE.get_or_init(|| Arc::from([0u8; 3840])).clone()
        } else {
            let mut pcm: Arc<[u8]> = if buf.len() == 7680 {
                Arc::new([0u8; 3840])
            } else {
                Arc::from(vec![0u8; buf.len() / 2])
            };
            for (dst, chunk) in Arc::get_mut(&mut pcm)
                .unwrap()
                .chunks_exact_mut(2)
                .zip(buf.chunks_exact(4))
            {
                let s = f32::from_le_bytes(chunk.try_into().unwrap());
                dst.copy_from_slice(&((s * 32767.) as i16).to_le_bytes());
            }
            pcm
        };
        let mut ring = self.0.lock().unwrap();
        let t = ring.next;
        ring.next += 20;
        ring.packets.push_back((t, pcm));
        while ring.packets.len() > ring.cap {
            ring.packets.pop_front();
        }
        Ok(buf.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
/// Continuous 48 kHz stereo s16 PCM for `from..to` ms. Gaps between captured
/// 20 ms packets become silence.
fn pcm<'a>(packets: impl IntoIterator<Item = &'a (u64, Arc<[u8]>)>, from: u64, to: u64) -> Vec<u8> {
    let mut out = Vec::with_capacity((to.saturating_sub(from) * 192) as usize);
    let mut cursor = from;
    for (ms, chunk) in packets {
        let ms = *ms;
        if ms + 20 <= cursor || ms >= to {
            continue;
        }
        if cursor < ms {
            out.resize(out.len() + ((ms - cursor) * 192) as usize, 0);
            cursor = ms;
        }
        let end = (ms + 20).min(to);
        out.extend_from_slice(&chunk[((cursor - ms) * 192) as usize..((end - ms) * 192) as usize]);
        cursor = end;
    }
    out
}
fn nals(data: &[u8]) -> Vec<&[u8]> {
    let mut result = vec![];
    let mut start = None;
    let mut zeroes = 0;
    for (i, &byte) in data.iter().enumerate() {
        if byte == 1 && zeroes >= 2 {
            if let Some(s) = start {
                if i - zeroes > s {
                    result.push(&data[s..i - zeroes]);
                }
            }
            start = Some(i + 1);
        }
        zeroes = if byte == 0 { zeroes + 1 } else { 0 };
    }
    if let Some(s) = start {
        if s < data.len() {
            result.push(&data[s..]);
        }
    }
    result
}

struct MfScope(bool);
impl MfScope {
    fn new() -> Result<Self> {
        use windows::Win32::System::Com::{COINIT_MULTITHREADED, CoInitializeEx, CoUninitialize};
        unsafe {
            let com = CoInitializeEx(None, COINIT_MULTITHREADED).is_ok();
            if let Err(e) = mf::MFStartup(mf::MF_VERSION, 0) {
                if com {
                    CoUninitialize()
                }
                return Err(err(e));
            }
            Ok(Self(com))
        }
    }
}
impl Drop for MfScope {
    fn drop(&mut self) {
        unsafe {
            let _ = mf::MFShutdown();
            if self.0 {
                windows::Win32::System::Com::CoUninitialize()
            }
        }
    }
}
/// Finds how much Media Foundation still holds in memory. Its throttling is off
/// and its statistics leave out the MP4 writer, so compare with the file size.
/// Audio and headers grow the file as well. Measuring from the lowest
/// difference so far keeps them from hiding a stall in a long recording.
#[derive(Default)]
struct Unwritten(i64);
impl Unwritten {
    fn update(&mut self, handed: u64, file: u64) -> usize {
        let missing = handed as i64 - file as i64;
        self.0 = self.0.min(missing);
        (missing - self.0) as usize
    }
}
/// MP4 through the Media Foundation sink writer: the encoded video is passed
/// through, PCM goes to the Windows AAC encoder. No external process.
struct Sink {
    path: PathBuf,
    unwritten: Unwritten,
    /// Video bytes given to the writer, and how many it had not saved.
    handed: u64,
    checked: u64,
    backlog: usize,
    writer: mf::IMFSinkWriter,
    video: u32,
    audio: Option<u32>,
    origin: u64,
    pending: Option<Frame>,
    samples: u64,
    _mf: MfScope,
}
fn sample(bytes: &[u8], time: i64, duration: i64) -> windows::core::Result<mf::IMFSample> {
    unsafe {
        let buffer = mf::MFCreateMemoryBuffer(bytes.len().max(1) as u32)?;
        let mut ptr = std::ptr::null_mut();
        buffer.Lock(&mut ptr, None, None)?;
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr, bytes.len());
        buffer.Unlock()?;
        buffer.SetCurrentLength(bytes.len() as u32)?;
        let s = mf::MFCreateSample()?;
        s.AddBuffer(&buffer)?;
        s.SetSampleTime(time)?;
        s.SetSampleDuration(duration.max(1))?;
        Ok(s)
    }
}
impl Sink {
    fn create(
        path: &Path,
        cfg: &Options,
        (width, height): (u32, u32),
        hevc: bool,
        first: &Frame,
        sound: bool,
    ) -> Result<Self> {
        let parameter = |n: &[u8]| {
            if hevc {
                matches!((n[0] >> 1) & 63, 32..=34)
            } else {
                matches!(n[0] & 31, 7 | 8)
            }
        };
        let headers: Vec<u8> = nals(&first.data)
            .into_iter()
            .filter(|n| parameter(n))
            .flat_map(|n| [&[0, 0, 0, 1][..], n].concat())
            .collect();
        if headers.is_empty() {
            return Err("Missing video header".into());
        }
        let scope = MfScope::new()?;
        unsafe {
            let make = || -> windows::core::Result<(mf::IMFSinkWriter, u32, Option<u32>)> {
                let mut attrs = None;
                mf::MFCreateAttributes(&mut attrs, 2)?;
                let attrs = attrs.unwrap();
                attrs.SetUINT32(&mf::MF_SINK_WRITER_DISABLE_THROTTLING, 1)?;
                attrs.SetGUID(
                    &mf::MF_TRANSCODE_CONTAINERTYPE,
                    &mf::MFTranscodeContainerType_MPEG4,
                )?;
                let writer = mf::MFCreateSinkWriterFromURL(
                    &windows::core::HSTRING::from(path.as_os_str()),
                    None,
                    &attrs,
                )?;
                let v = mf::MFCreateMediaType()?;
                v.SetGUID(&mf::MF_MT_MAJOR_TYPE, &mf::MFMediaType_Video)?;
                v.SetGUID(
                    &mf::MF_MT_SUBTYPE,
                    if hevc {
                        &mf::MFVideoFormat_HEVC
                    } else {
                        &mf::MFVideoFormat_H264
                    },
                )?;
                v.SetUINT64(&mf::MF_MT_FRAME_SIZE, (width as u64) << 32 | height as u64)?;
                v.SetUINT64(&mf::MF_MT_FRAME_RATE, (cfg.fps as u64) << 32 | 1)?;
                v.SetUINT64(&mf::MF_MT_PIXEL_ASPECT_RATIO, 1 << 32 | 1)?;
                v.SetUINT32(
                    &mf::MF_MT_INTERLACE_MODE,
                    mf::MFVideoInterlace_Progressive.0 as u32,
                )?;
                v.SetUINT32(&mf::MF_MT_AVG_BITRATE, cfg.bitrate * 1_000_000)?;
                v.SetBlob(&mf::MF_MT_MPEG_SEQUENCE_HEADER, &headers)?;
                // Media Foundation encoders do not tag the stream. The MP4 colr box does.
                v.SetUINT32(&mf::MF_MT_VIDEO_PRIMARIES, mf::MFVideoPrimaries_BT709.0 as u32)?;
                v.SetUINT32(&mf::MF_MT_TRANSFER_FUNCTION, mf::MFVideoTransFunc_709.0 as u32)?;
                v.SetUINT32(&mf::MF_MT_YUV_MATRIX, mf::MFVideoTransferMatrix_BT709.0 as u32)?;
                v.SetUINT32(&mf::MF_MT_VIDEO_NOMINAL_RANGE, mf::MFNominalRange_16_235.0 as u32)?;
                let video = writer.AddStream(&v)?;
                writer.SetInputMediaType(video, &v, None)?;
                let audio = if sound {
                    let format = |aac: bool| -> windows::core::Result<mf::IMFMediaType> {
                        let t = mf::MFCreateMediaType()?;
                        t.SetGUID(&mf::MF_MT_MAJOR_TYPE, &mf::MFMediaType_Audio)?;
                        t.SetGUID(
                            &mf::MF_MT_SUBTYPE,
                            if aac {
                                &mf::MFAudioFormat_AAC
                            } else {
                                &mf::MFAudioFormat_PCM
                            },
                        )?;
                        t.SetUINT32(&mf::MF_MT_AUDIO_BITS_PER_SAMPLE, 16)?;
                        t.SetUINT32(&mf::MF_MT_AUDIO_SAMPLES_PER_SECOND, 48000)?;
                        t.SetUINT32(&mf::MF_MT_AUDIO_NUM_CHANNELS, 2)?;
                        if aac {
                            // The Windows AAC encoder offers 96 to 192 kb/s.
                            let kbps = cfg.audio_rate.clamp(96, 192) as u32 / 32 * 32;
                            t.SetUINT32(&mf::MF_MT_AUDIO_AVG_BYTES_PER_SECOND, kbps * 125)?;
                            t.SetUINT32(&mf::MF_MT_AAC_PAYLOAD_TYPE, 0)?;
                        } else {
                            t.SetUINT32(&mf::MF_MT_AUDIO_BLOCK_ALIGNMENT, 4)?;
                            t.SetUINT32(&mf::MF_MT_AUDIO_AVG_BYTES_PER_SECOND, 192000)?;
                        }
                        Ok(t)
                    };
                    let index = writer.AddStream(&format(true)?)?;
                    writer.SetInputMediaType(index, &format(false)?, None)?;
                    Some(index)
                } else {
                    None
                };
                writer.BeginWriting()?;
                Ok((writer, video, audio))
            };
            let (writer, video, audio) = make().map_err(err)?;
            Ok(Self {
                path: path.into(),
                unwritten: Default::default(),
                handed: 0,
                checked: 0,
                backlog: 0,
                writer,
                video,
                audio,
                origin: first.ms,
                pending: None,
                samples: 0,
                _mf: scope,
            })
        }
    }
    /// Frames arrive in order. Each one is written when the next one gives its duration.
    fn video(&mut self, frame: Frame) -> Result<()> {
        if let Some(prev) = self.pending.replace(frame) {
            self.write(&prev, self.pending.as_ref().unwrap().ms)?;
            self.handed += prev.data.len() as u64;
            // Once per megabyte is enough and costs nothing noticeable.
            if self.handed - self.checked >= 1024 * 1024
                && let Ok(file) = fs::metadata(&self.path)
            {
                self.checked = self.handed;
                self.backlog = self.unwritten.update(self.handed, file.len());
            }
        }
        Ok(())
    }
    fn write(&self, f: &Frame, until: u64) -> Result<()> {
        unsafe {
            let s = sample(
                &f.data,
                f.ms.saturating_sub(self.origin) as i64 * 10_000,
                until.saturating_sub(f.ms) as i64 * 10_000,
            )
            .map_err(err)?;
            if f.key {
                s.SetUINT32(&mf::MFSampleExtension_CleanPoint, 1)
                    .map_err(err)?;
            }
            self.writer.WriteSample(self.video, &s).map_err(err)
        }
    }
    /// PCM continuing where the previous block ended, starting at the first video frame.
    fn audio(&mut self, pcm: &[u8]) -> Result<()> {
        let Some(index) = self.audio else {
            return Ok(());
        };
        for block in pcm.chunks(3840) {
            let frames = block.len() as u64 / 4;
            let s = sample(
                block,
                (self.samples * 10_000_000 / 48000) as i64,
                (frames * 10_000_000 / 48000) as i64,
            )
            .map_err(err)?;
            unsafe { self.writer.WriteSample(index, &s).map_err(err)? };
            self.samples += frames;
        }
        Ok(())
    }
    fn finish(mut self, end: u64) -> Result<()> {
        if let Some(last) = self.pending.take() {
            self.write(&last, end.max(last.ms + 1))?;
        }
        unsafe { self.writer.Finalize().map_err(err) }
    }
}

struct Clip {
    frames: Vec<Frame>,
    audio: Vec<(u64, Arc<[u8]>)>,
    end: u64,
    size: (u32, u32),
    hevc: bool,
}
impl Clip {
    fn save(self, dir: &Path, cfg: &Options, name: &str) -> Result<PathBuf> {
        let dir = &dir.join("Clips");
        fs::create_dir_all(dir).map_err(err)?;
        let tmp = tempfile::Builder::new()
            .prefix(".quant-")
            .tempdir_in(dir)
            .map_err(err)?;
        let first = self.frames.first().ok_or("warming")?;
        let start = first.ms;
        let target = tmp.path().join(format!("QUANT Clip {name}.mp4"));
        let sound = cfg.system || cfg.mic;
        let mut sink = Sink::create(&target, cfg, self.size, self.hevc, first, sound)?;
        let audio = if sound {
            pcm(&self.audio, start, self.end)
        } else {
            vec![]
        };
        // Interleave both streams by time, in 20 ms audio blocks.
        let mut blocks = audio.chunks(3840).enumerate().peekable();
        for f in self.frames {
            while let Some(&(n, block)) = blocks.peek() {
                if start + n as u64 * 20 > f.ms {
                    break;
                }
                sink.audio(block)?;
                blocks.next();
            }
            sink.video(f)?;
        }
        for (_, block) in blocks {
            sink.audio(block)?;
        }
        sink.finish(self.end)?;
        quant::engine::publish(&target, dir)
    }
}

enum Rec {
    Video(Frame),
    Audio(Vec<u8>),
    End(u64),
}
impl Rec {
    fn bytes(&self) -> usize {
        size_of::<Self>()
            + match self {
                Rec::Video(f) => f.data.len(),
                Rec::Audio(p) => p.len(),
                Rec::End(_) => 0,
            }
    }
}
/// Most memory one recording may hold while the disk is behind. This is about
/// 13 s at the highest bitrate and minutes at the usual ones.
const BACKLOG: usize = 256 * 1024 * 1024;
/// Bytes captured but not written yet: in the channel and in Media Foundation.
#[derive(Default)]
struct Backlog {
    channel: AtomicUsize,
    sink: AtomicUsize,
}
/// A manual recording, written on its own thread as the frames arrive. The
/// file keeps a .part suffix until it is complete.
struct Recorder {
    tx: mpsc::Sender<Rec>,
    backlog: Arc<Backlog>,
    /// The disk fell behind by more than BACKLOG. Nothing more is accepted.
    behind: bool,
    done: thread::JoinHandle<Result<PathBuf>>,
    audio_at: u64,
}
impl Recorder {
    fn start(folder: PathBuf, cfg: Options, size: (u32, u32), hevc: bool, origin: u64) -> Self {
        let (tx, rx) = mpsc::channel::<Rec>();
        let backlog = Arc::new(Backlog::default());
        let load = backlog.clone();
        let app = if cfg.name_app { front_app() } else { String::new() };
        let done = thread::spawn(move || {
            let name = format!("QUANT Recording {app}{}", stamp());
            let folder = folder.join("Recordings");
            let target = (1..)
                .map(|i| {
                    folder.join(if i == 1 {
                        format!("{name}.mp4")
                    } else {
                        format!("{name} ({i}).mp4")
                    })
                })
                .find(|p| !p.exists() && !p.with_extension("mp4.part").exists())
                .unwrap();
            let part = target.with_extension("mp4.part");
            let result = (|| {
                fs::create_dir_all(&folder).map_err(err)?;
                let mut sink = None::<Sink>;
                let mut end = origin;
                for msg in rx {
                    let bytes = msg.bytes();
                    match msg {
                        Rec::Video(f) => {
                            if sink.is_none() {
                                sink = Some(Sink::create(
                                    &part,
                                    &cfg,
                                    size,
                                    hevc,
                                    &f,
                                    cfg.system || cfg.mic,
                                )?);
                            }
                            end = end.max(f.ms);
                            sink.as_mut().unwrap().video(f)?;
                        }
                        Rec::Audio(p) => {
                            if let Some(s) = &mut sink {
                                s.audio(&p)?
                            }
                        }
                        Rec::End(ms) => end = end.max(ms),
                    }
                    load.sink
                        .store(sink.as_ref().map_or(0, |s| s.backlog), Ordering::Relaxed);
                    load.channel.fetch_sub(bytes, Ordering::Relaxed);
                }
                sink.ok_or("warming")?.finish(end)?;
                fs::rename(&part, &target).map_err(err)?;
                Ok(target)
            })();
            if result.is_err() {
                let _ = fs::remove_file(&part);
            }
            result
        });
        Self {
            tx,
            backlog,
            behind: false,
            done,
            audio_at: origin,
        }
    }
    /// False when the writer has ended or is too far behind. A dropped frame
    /// would break the ones that depend on it, so the recording must then close.
    fn push(&mut self, msg: Rec) -> bool {
        let bytes = msg.bytes();
        let held = self.backlog.channel.load(Ordering::Relaxed)
            + self.backlog.sink.load(Ordering::Relaxed);
        self.behind |= held + bytes > BACKLOG;
        if self.behind {
            return false;
        }
        self.backlog.channel.fetch_add(bytes, Ordering::Relaxed);
        self.tx.send(msg).is_ok()
    }
    /// Finalize in the background so the replay keeps capturing meanwhile.
    fn close(self, h: &Hub, end: u64) {
        self.backlog
            .channel
            .fetch_add(Rec::End(end).bytes(), Ordering::Relaxed);
        let _ = self.tx.send(Rec::End(end));
        drop(self.tx);
        {
            let mut s = h.0.lock().unwrap();
            s.saving += 1;
            if self.behind {
                s.error = "diskSlow".into();
            }
        }
        if self.behind {
            super::report_save(h, &Err("diskSlow".into()));
        }
        let hub = h.clone();
        let done = self.done;
        thread::spawn(move || {
            let result = done.join().unwrap_or_else(|_| Err("writeFailed".into()));
            super::report_save(&hub, &result);
            let mut s = hub.0.lock().unwrap();
            s.saving -= 1;
            match result {
                Ok(path) => s.saved = Some(path),
                Err(msg) => s.error = msg,
            }
        });
    }
}

/// Generated 440 Hz stereo float PCM in real time, for tests without devices.
fn tone(mut out: Mixer, live: &AtomicBool) {
    let start = Instant::now();
    let mut n = 0u64;
    while live.load(Ordering::Relaxed) {
        while n < start.elapsed().as_millis() as u64 / 20 {
            let mut block = [0u8; 7680];
            for (i, c) in block.chunks_exact_mut(8).enumerate() {
                let t = (n * 960 + i as u64) as f32 / 48000.;
                let v = ((t * 440. * std::f32::consts::TAU).sin() * 0.2).to_le_bytes();
                c[..4].copy_from_slice(&v);
                c[4..].copy_from_slice(&v);
            }
            let _ = out.write_all(&block);
            n += 1;
        }
        thread::sleep(Duration::from_millis(10));
    }
}

/// Frame slots between two captures. A calm desktop needs fewer of them. Frames
/// carry timestamps, so the encoder and the clip history keep running.
fn stride(fps: u64, idle: u64, calm: bool) -> u64 {
    if calm && idle > 0 { (fps / idle).max(1) } else { 1 }
}
// Timestamp by the scheduled frame slot. A late wakeup may skip slots,
// but its jitter must not turn a 12 fps stream into a burst of short samples.
fn frame_clock(tick: u64, elapsed: Duration, fps: u64) -> (u64, u64) {
    let slot = tick.max(elapsed.as_micros() as u64 * fps / 1_000_000);
    (slot, slot * 1000 / fps)
}

/// Replay buffer and manual recording from one capture and one encoder.
/// `test` > 0 uses generated frames of that width and a generated tone.
pub(super) fn run(
    h: &Hub,
    cfg: &Options,
    test: u32,
    mut switch: impl FnMut() -> bool,
) -> Result<()> {
    let mut gpu = Encoder::open(cfg, test)?;
    let audio = Arc::new(Mutex::new(Audio {
        cap: ((cfg.seconds + 1) * 50).min(cfg.memory * 64),
        ..Default::default()
    }));
    let alive = Arc::new(AtomicBool::new(true));
    let start = Instant::now();
    let sound = cfg.system || cfg.mic;
    let mic = sound.then(|| {
        let a = audio.clone();
        let h = h.clone();
        let live = alive.clone();
        let config = cfg.clone();
        thread::spawn(move || {
            if test > 0 {
                return tone(Mixer(a), &live);
            }
            if super::super::sound::stream(
                Mixer(a),
                &config,
                &live,
                || {
                    let s = h.0.lock().unwrap();
                    (
                        s.cfg.system,
                        s.cfg.system_volume,
                        s.cfg.mic,
                        s.cfg.mic_volume,
                    )
                },
                |id| {
                    h.0.lock()
                        .unwrap()
                        .mic_extra
                        .get(id)
                        .copied()
                        .unwrap_or_default()
                },
                |mic| {
                    let code = if mic { "micLost" } else { "soundLost" };
                    super::report_save(&h, &Err(code.into()));
                },
            )
            .is_err()
            {
                live.store(false, Ordering::Relaxed);
            }
        })
    });
    let mut ring = Ring::default();
    let mut recorder = None::<Recorder>;
    let size = (gpu.w, gpu.h);
    let hevc = gpu.hevc;
    let save_requested = |s: &mut Inner, ring: &Ring, end: u64| {
        if s.clip && !ring.items.is_empty() {
            s.clip = false;
            s.saving += 1;
            let clip = Clip {
                frames: ring.items.iter().cloned().collect(),
                audio: audio.lock().unwrap().packets.iter().cloned().collect(),
                end,
                size,
                hevc,
            };
            let folder = s.folder.clone();
            let app = if s.cfg.name_app { front_app() } else { String::new() };
            let opt = cfg.clone();
            let hub = h.clone();
            thread::spawn(move || {
                let result = clip.save(&folder, &opt, &format!("{app}{}", stamp()));
                super::report_save(&hub, &result);
                let mut s = hub.0.lock().unwrap();
                s.saving -= 1;
                match result {
                    Ok(path) => {
                        s.saved = Some(path);
                        if s.cfg.sounds {
                            drop(s);
                            cues::play(Cue::Saved);
                        }
                    }
                    Err(msg) => s.error = msg,
                }
            });
        }
    };
    let result = (|| {
        let mut last_key = None;
        let mut tick = 0u64;
        let fps = cfg.fps as u64;
        loop {
            if h.0.lock().unwrap().stopping || switch() {
                return Ok(());
            }
            if !alive.load(Ordering::Relaxed) {
                return Err("Audio".into());
            }
            let (slot, ms) = frame_clock(tick, start.elapsed(), fps);
            let (secs, cap, replay, recording, constant_fps, step) = {
                let s = h.0.lock().unwrap();
                (
                    s.cfg.seconds,
                    s.cfg.memory,
                    s.replay || s.clip,
                    s.recording && s.active_revision == s.revision,
                    s.cfg.constant_fps,
                    stride(fps, s.cfg.idle_fps as u64, s.calm && !s.recording),
                )
            };
            // A recording starts on its own keyframe.
            let key = last_key != Some(ms / 1000) || (recording && recorder.is_none());
            let limit = cap * 1024 * 1024;
            let audio_bytes = if mic.is_some() {
                let mut a = audio.lock().unwrap();
                a.cap = ((secs + 1) * 50).min(limit / 3840 / 2);
                a.packets.len() * 3840
            } else {
                0
            };
            // The sink holds each picture until the next timestamp. Repeat
            // static frames only when the user needs a fixed editor cadence.
            if gpu.frame(key, recording && constant_fps, ms)? && key {
                last_key = Some(ms / 1000);
            }
            let mut failed = false;
            let mut produced = 0;
            while let Some(frame) = gpu.packet() {
                produced += 1;
                if recording && recorder.is_none() && frame.key {
                    let (folder, name_app) = {
                        let s = h.0.lock().unwrap();
                        (s.folder.clone(), s.cfg.name_app)
                    };
                    recorder = Some(Recorder::start(
                        folder,
                        Options {
                            name_app,
                            ..cfg.clone()
                        },
                        size,
                        hevc,
                        frame.ms,
                    ));
                    let mut s = h.0.lock().unwrap();
                    if std::mem::take(&mut s.pending_start) && s.cfg.sounds {
                        cues::play(Cue::Start);
                    }
                }
                if let Some(r) = &mut recorder
                    && !failed
                {
                    failed = !r.push(Rec::Video(frame.clone()));
                }
                if replay {
                    ring.push(
                        frame,
                        if audio_bytes > 0 {
                            secs.min(limit / 3840 / 2 / 50)
                        } else {
                            secs
                        },
                        limit.saturating_sub(audio_bytes),
                    );
                }
            }
            if let Some(r) = &mut recorder
                && mic.is_some()
                && !failed
            {
                let a = audio.lock().unwrap();
                if a.next > r.audio_at {
                    let block = pcm(&a.packets, r.audio_at, a.next);
                    r.audio_at = a.next;
                    failed = !r.push(Rec::Audio(block));
                }
            }
            if recorder.is_some() && (!recording || failed) {
                recorder.take().unwrap().close(h, ms);
                let mut s = h.0.lock().unwrap();
                if failed {
                    s.recording = false;
                    s.stopping |= !s.replay;
                }
                if !s.recording {
                    s.since = None;
                }
            }
            {
                let mut s = h.0.lock().unwrap();
                s.frames += produced;
                if s.frames == 0 && ms > 3000 {
                    return Err("No desktop frames".into());
                }
                if s.frames > 0 {
                    s.recovering = false;
                }
                let end = start.elapsed().as_millis() as u64;
                let duration = ring.items.front().map_or(0, |f| end.saturating_sub(f.ms));
                if s.active_revision == s.revision {
                    s.ready = if replay {
                        duration >= 1000 && !ring.items.is_empty()
                    } else {
                        s.frames > 0
                    };
                    s.native_buffer = Some((
                        (duration as usize / 1000).min(secs),
                        ring.bytes + audio_bytes,
                    ));
                    save_requested(&mut s, &ring, end);
                }
            }
            tick = (slot + step).max(start.elapsed().as_micros() as u64 * fps / 1_000_000 + 1);
            thread::sleep(
                Duration::from_micros(tick * 1_000_000 / fps).saturating_sub(start.elapsed()),
            );
        }
    })();
    let end = start.elapsed().as_millis() as u64;
    // A display mode change may interrupt the capture just as the key is
    // pressed. Finish the request and the recording from the intact frames.
    if let Some(r) = recorder.take() {
        r.close(h, end);
    }
    {
        let mut s = h.0.lock().unwrap();
        s.native_buffer = None;
        s.ready = false;
        if s.active_revision == s.revision {
            save_requested(&mut s, &ring, end);
        }
    }
    alive.store(false, Ordering::Relaxed);
    if let Some(t) = mic {
        let _ = t.join();
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use quant::engine::tool;
    use std::process::Command;
    #[test]
    fn frame_clock_ignores_jitter_and_skips_missed_slots() {
        for fps in [12, 15, 30, 60, 120, 144, 240] {
            for i in 0..fps * 2 {
                let elapsed = Duration::from_micros(i * 1_000_000 / fps + 1500);
                assert_eq!(frame_clock(i, elapsed, fps), (i, i * 1000 / fps));
            }
            assert_eq!(frame_clock(2, Duration::from_secs(3), fps), (fps * 3, 3000));
        }
    }

    #[test]
    fn a_calm_desktop_skips_slots() {
        assert_eq!(stride(60, 30, true), 2);
        assert_eq!(stride(144, 30, true), 4);
        // Off, in a game, or a clip rate already below the idle rate.
        for (fps, idle, calm) in [(60, 0, true), (60, 30, false), (15, 30, true)] {
            assert_eq!(stride(fps, idle, calm), 1);
        }
    }

    #[test]
    fn idle_packets_share_storage_without_shortening_the_clip() {
        let a = Arc::new(Mutex::new(Audio {
            cap: 1500,
            ..Default::default()
        }));
        let mut mixer = Mixer(a.clone());
        for _ in 0..1500 {
            mixer.write_all(&[0; 7680]).unwrap();
        }
        let mut active = [0u8; 7680];
        active[..4].copy_from_slice(&0.5f32.to_le_bytes());
        mixer.write_all(&active).unwrap();
        let a = a.lock().unwrap();
        assert_eq!(a.packets.len(), 1500);
        assert!(Arc::ptr_eq(&a.packets[0].1, &a.packets[1498].1));
        assert_eq!(a.packets[1499].0, 30000);
        assert_eq!(&a.packets[1499].1[..2], &16383i16.to_le_bytes());
        // Gaps become silence and the range is exact.
        let parts: Vec<(u64, Arc<[u8]>)> =
            vec![(0, Arc::from([1u8; 3840])), (40, Arc::from([2u8; 3840]))];
        let out = pcm(&parts, 10, 50);
        assert_eq!(out.len(), 40 * 192);
        assert_eq!((out[0], out[10 * 192], out[30 * 192]), (1, 0, 2));
        let mut r = Ring::default();
        for ms in [0, 1000, 2000] {
            r.push(
                Frame {
                    ms,
                    key: true,
                    data: Arc::new(vec![1, 2, 3]),
                },
                1,
                1024,
            );
        }
        assert_eq!(r.items.len(), 2);
        assert!(Arc::ptr_eq(&r.items[0].data, &r.items[1].data));
        assert_eq!(r.items[0].ms, 1000);
        // The memory limit drops whole seconds from the front.
        let mut r = Ring::default();
        for ms in 0..10u64 {
            r.push(
                Frame {
                    ms: ms * 500,
                    key: ms % 2 == 0,
                    data: Arc::new(vec![ms as u8; 400]),
                },
                300,
                1500,
            );
        }
        assert!(r.bytes <= 1500 && r.items.front().unwrap().key);
    }
    fn stalled() -> (Recorder, mpsc::Receiver<Rec>) {
        let (tx, rx) = mpsc::channel();
        let recorder = Recorder {
            tx,
            backlog: Default::default(),
            behind: false,
            done: thread::spawn(|| Ok(PathBuf::from("part.mp4"))),
            audio_at: 0,
        };
        (recorder, rx)
    }
    #[test]
    fn a_stalled_disk_stops_the_recording_at_the_limit() {
        // One shared megabyte stands for every frame, so the test stays small.
        let data = Arc::new(vec![0u8; 1024 * 1024]);
        let frame = |ms| {
            Rec::Video(Frame {
                ms,
                key: false,
                data: data.clone(),
            })
        };
        let (mut recorder, rx) = stalled();
        let accepted = (0..1000).take_while(|&ms| recorder.push(frame(ms))).count();
        assert!((200..256).contains(&accepted), "{accepted}");
        assert!(recorder.behind);
        // A later small block must not slip in behind the missing frame.
        assert!(!recorder.push(Rec::Audio(vec![0; 192])));
        assert!(rx.try_iter().map(|m| m.bytes()).sum::<usize>() <= BACKLOG);
        let hub = Hub::default();
        recorder.close(&hub, 1000);
        let until = Instant::now() + Duration::from_secs(5);
        while hub.view().saving > 0 && Instant::now() < until {
            thread::sleep(Duration::from_millis(5));
        }
        let view = hub.view();
        assert_eq!((view.error.as_str(), view.saving), ("diskSlow", 0));

        // Data already handed to Media Foundation counts too.
        let (mut recorder, _rx) = stalled();
        assert!(recorder.push(frame(0)));
        recorder.backlog.sink.store(BACKLOG, Ordering::Relaxed);
        assert!(!recorder.push(frame(1)) && recorder.behind);
    }
    #[test]
    fn unwritten_counts_only_what_the_file_is_missing() {
        const MB: u64 = 1024 * 1024;
        let mut u = Unwritten::default();
        // Audio also grows the file. It must not hide a later stall.
        for n in 1..=500 {
            assert_eq!(u.update(n * MB, n * MB + n * MB / 4), 0);
        }
        let stopped = 625 * MB;
        assert_eq!(u.update(600 * MB, stopped), 100 * MB as usize);
        assert_eq!(u.update(700 * MB, stopped), 200 * MB as usize);
        // The disk catches up.
        assert_eq!(u.update(701 * MB, stopped + 201 * MB), 0);
    }
    #[test]
    #[ignore = "Uses the Windows encoder and writes 200 MB to the temporary folder"]
    fn a_working_disk_never_trips_the_limit() {
        let cfg = Options {
            encoder: "cpu".into(),
            fps: 30,
            ..Default::default()
        };
        let mut encoder = Encoder::open(&cfg, 640).unwrap();
        assert!(encoder.frame(true, false, 0).unwrap());
        let mut frame = encoder.packet().unwrap();
        // Filler data keeps the stream valid and makes every frame 1 MB.
        let mut data = frame.data.to_vec();
        data.extend([0, 0, 0, 1, 12]);
        data.resize(1024 * 1024, 0xff);
        data.push(0x80);
        frame.data = Arc::new(data);
        let dir = tempfile::tempdir().unwrap();
        let mut recorder = Recorder::start(dir.path().into(), cfg, (640, 360), false, 0);
        for i in 0..200 {
            let next = Frame {
                ms: i * 33,
                ..frame.clone()
            };
            assert!(recorder.push(Rec::Video(next)), "{i}");
            // The MP4 writer interleaves, so it holds video until sound arrives.
            assert!(recorder.push(Rec::Audio(vec![0; 33 * 192])), "{i}");
            thread::sleep(Duration::from_millis(5));
        }
        let load = recorder.backlog.clone();
        drop(recorder.tx);
        let path = recorder.done.join().unwrap().unwrap();
        let held = load.sink.load(Ordering::Relaxed);
        println!("held {} MB", held >> 20);
        assert!(held < 64 * 1024 * 1024, "{held}");
        assert_eq!(load.channel.load(Ordering::Relaxed), 0);
        assert!(fs::metadata(path).unwrap().len() > 199 * 1024 * 1024);
    }
    fn roundtrip(encoder: &str, preset: &str, full: bool) {
        let cfg = Options {
            fps: 15,
            bitrate: 5,
            encoder: encoder.into(),
            preset: preset.into(),
            full_color: full,
            ..Default::default()
        };
        let mut e = Encoder::open(&cfg, 640).unwrap();
        assert_eq!((e.w, e.h), (640, 360));
        let mut ring = Ring::default();
        let audio = Arc::new(Mutex::new(Audio {
            cap: 300,
            ..Default::default()
        }));
        let mut mixer = Mixer(audio.clone());
        for t in 0..250u64 {
            let mut pcm = [0u8; 7680];
            for (i, c) in pcm.chunks_exact_mut(4).enumerate() {
                c.copy_from_slice(&((i as f32 * 0.1).sin() * 0.1).to_le_bytes());
            }
            if (100..150).contains(&t) {
                pcm.fill(0);
            }
            mixer.write_all(&pcm).unwrap();
            if t % 50 == 0 || (t > 150 && t % 4 == 0) {
                assert!(e.frame(t % 50 == 0, false, t * 20).unwrap());
                while let Some(f) = e.packet() {
                    ring.push(f, 3, 2_000_000);
                }
            }
        }
        assert_eq!(ring.items.front().unwrap().ms, 1000);
        let tmp = tempfile::tempdir().unwrap();
        for sound in [true, false] {
            let clip = Clip {
                frames: ring.items.iter().cloned().collect(),
                audio: audio.lock().unwrap().packets.iter().cloned().collect(),
                end: 5000,
                size: (640, 360),
                hevc: e.hevc,
            };
            let out = clip
                .save(
                    tmp.path(),
                    &Options {
                        system: sound,
                        ..cfg.clone()
                    },
                    &format!("{encoder} {full} {sound}"),
                )
                .unwrap();
            // Windows decodes 4:4:4 only as HEVC, which QUANT uses for it.
            if !e.hevc || full {
                crate::media::check_clip_frame(&out);
            }
            let probe = quant::engine::hidden(Command::new(tool("ffprobe.exe")))
                .args([
                    "-v",
                    "error",
                    "-show_entries",
                    "format=duration:stream=codec_name,duration,color_space,color_primaries,color_range,pix_fmt,profile",
                    "-of",
                    "json",
                ])
                .arg(&out)
                .output()
                .unwrap();
            let v: serde_json::Value = serde_json::from_slice(&probe.stdout).unwrap();
            println!("{encoder} {v}");
            assert_eq!(
                v["streams"][0]["codec_name"],
                if e.hevc { "hevc" } else { "h264" }
            );
            let duration: f64 = v["format"]["duration"].as_str().unwrap().parse().unwrap();
            assert!((duration - 4.).abs() < 0.1, "{duration}");
            assert_eq!(v["streams"][0]["color_space"], "bt709", "{v}");
            assert_eq!(
                v["streams"][0]["pix_fmt"],
                if full && encoder != "cpu" { "yuv444p" } else { "yuv420p" },
                "{v}"
            );
            assert_eq!(v["streams"][0]["color_range"], "tv", "{v}");
            if sound {
                assert_eq!(v["streams"][1]["codec_name"], "aac");
            }
            // The synthetic source is RGB 51, 128 and a moving blue. A wrong
            // matrix or range shifts red and green.
            let pixel = quant::engine::hidden(Command::new(tool("ffmpeg.exe")))
                .args(["-v", "error", "-i"])
                .arg(&out)
                .args(["-frames:v", "1", "-vf", "crop=2:2:320:180", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"])
                .output()
                .unwrap()
                .stdout;
            assert!(
                pixel[0].abs_diff(51) <= 4 && pixel[1].abs_diff(128) <= 4,
                "{encoder} {full} {pixel:?}"
            );
            let check = quant::engine::hidden(Command::new(tool("ffmpeg.exe")))
                .args(["-v", "error", "-xerror", "-i"])
                .arg(&out)
                .args(["-f", "null", "-"])
                .output()
                .unwrap();
            assert!(
                check.status.success(),
                "{}",
                String::from_utf8_lossy(&check.stderr)
            );
        }
    }
    #[test]
    #[ignore = "Uses synthetic frames and the Windows encoder"]
    fn sparse_recording_keeps_time_and_audio() {
        let cfg = Options {
            encoder: "cpu".into(),
            fps: 30,
            ..Default::default()
        };
        let mut encoder = Encoder::open(&cfg, 640).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let mut recorder = Recorder::start(dir.path().into(), cfg, (640, 360), false, 0);
        // Static seconds use one keyframe each. Motion resumes at the end.
        for ms in [0, 1000, 2000, 2033, 2067, 2100, 2133, 2167] {
            assert!(encoder.frame(ms % 1000 == 0, false, ms).unwrap());
            while let Some(frame) = encoder.packet() {
                assert!(recorder.push(Rec::Video(frame)));
            }
        }
        assert!(recorder.push(Rec::Audio(vec![0; 2200 * 192])));
        assert!(recorder.push(Rec::End(2200)));
        drop(recorder.tx);
        let path = recorder.done.join().unwrap().unwrap();
        let probe = quant::engine::hidden(Command::new(tool("ffprobe.exe")))
            .args(["-v", "error", "-show_entries", "stream=duration,nb_frames", "-of", "json"])
            .arg(path)
            .output()
            .unwrap();
        let v: serde_json::Value = serde_json::from_slice(&probe.stdout).unwrap();
        let streams = v["streams"].as_array().unwrap();
        assert_eq!(streams.len(), 2);
        assert!(streams[0]["nb_frames"].as_str().unwrap().parse::<u32>().unwrap() <= 8);
        for stream in streams {
            let duration: f64 = stream["duration"].as_str().unwrap().parse().unwrap();
            assert!((duration - 2.2).abs() < 0.1, "{v}");
        }
    }

    #[test]
    #[ignore = "Uses generated textures and synthesized PCM, requires NVIDIA"]
    fn native_roundtrip() {
        for full in [false, true] {
            for preset in ["fast", "balanced", "quality"] {
                roundtrip("nvenc", preset, full);
            }
            roundtrip("hevc", "balanced", full);
        }
    }
    #[test]
    #[ignore = "Uses generated textures and the Media Foundation encoders"]
    fn media_foundation_roundtrip() {
        roundtrip("cpu", "balanced", false);
        roundtrip("amf", "balanced", false);
        // Without NVENC the 4:4:4 request falls back to a normal stream.
        roundtrip("cpu", "balanced", true);
    }
    #[test]
    #[ignore = "Captures the real desktop and the desktop window"]
    fn live_monitor_and_window() {
        use windows_sys::Win32::UI::WindowsAndMessaging::FindWindowW;
        let taskbar: Vec<u16> = "Progman\0".encode_utf16().collect();
        let window = unsafe { FindWindowW(taskbar.as_ptr(), std::ptr::null()) } as usize;
        assert_ne!(window, 0);
        for (window, height, encoder) in [(0, 0, "auto"), (0, 720, "amf"), (window, 0, "nvenc")] {
            let mut e = Encoder::open(
                &Options {
                    window,
                    height,
                    encoder: encoder.into(),
                    cursor: true,
                    ..Default::default()
                },
                0,
            )
            .unwrap();
            println!("{window} {height} {encoder}: {}x{}", e.w, e.h);
            if height > 0 {
                assert_eq!(e.h, height);
            }
            let start = Instant::now();
            let mut packets = 0;
            // The first pass records: every tick gives a frame, changed or not.
            let repeat = encoder == "auto";
            let mut busy = Duration::ZERO;
            for i in 0..60u64 {
                let t = Instant::now();
                let sent = e
                    .frame(i % 30 == 0, repeat, start.elapsed().as_millis() as u64)
                    .unwrap();
                busy += t.elapsed();
                assert!(sent || !repeat, "{i}");
                while let Some(f) = e.packet() {
                    assert!(!f.data.is_empty());
                    packets += 1;
                }
                thread::sleep(Duration::from_millis(16));
            }
            println!("{packets} packets, {:?} per frame", busy / 60);
            assert!(packets >= if repeat { 55 } else { 2 }, "{packets}");
        }
    }
    /// AMD's encoder sometimes froze when it was closed with a frame still inside.
    #[test]
    #[ignore = "Captures the real desktop for 20 seconds"]
    fn capture_closes_with_frames_in_flight() {
        let (tx, rx) = std::sync::mpsc::channel();
        thread::spawn(move || {
            let start = Instant::now();
            for n in 0u64.. {
                let mut e = Encoder::open(&Options::default(), 0).unwrap();
                for i in 0..4 {
                    e.frame(i == 0, true, i * 16).unwrap();
                }
                drop(e);
                tx.send(start.elapsed() > Duration::from_secs(20)).unwrap();
                thread::sleep(Duration::from_millis((n % 7) * 40));
            }
        });
        while !rx.recv_timeout(Duration::from_secs(10)).expect("capture froze") {}
    }
    /// Every monitor in the list of the app must open on its own GPU and with its own
    /// size, also when Windows refuses to duplicate it.
    #[test]
    #[ignore = "Captures the real desktop"]
    fn every_monitor_opens_both_ways() {
        let monitors = crate::monitors();
        assert!(!monitors.is_empty());
        for (i, r) in monitors.iter().enumerate() {
            for test in [0, WITHOUT_DUPLICATION] {
                let cfg = Options { monitor: i as u32, ..Default::default() };
                let mut e = Encoder::open(&cfg, test).unwrap();
                // A test process is not DPI aware, so the list may hold scaled sizes.
                let scale = e.w as f32 / (r.right - r.left) as f32;
                assert!(scale >= 1. && (e.h as f32 - (r.bottom - r.top) as f32 * scale).abs() < 2.);
                let mut packets = 0;
                for n in 0..30u64 {
                    e.frame(n == 0, true, n * 16).unwrap();
                    while let Some(f) = e.packet() {
                        assert!(!f.data.is_empty());
                        packets += 1;
                    }
                    thread::sleep(Duration::from_millis(16));
                }
                println!("monitor {i} {}x{}: {packets} packets", e.w, e.h);
                assert!(packets > 10, "{packets}");
            }
        }
        let missing = Options { monitor: 99, ..Default::default() };
        // The code that lets a running capture wait for the display.
        assert_eq!(Encoder::open(&missing, 0).err().unwrap(), "Encoder 0x887a0002");
    }
    /// First picture of a capture as RGB.
    fn picture(cfg: &Options, test: u32, hdr: bool) -> Vec<u8> {
        let mut e = Encoder::open_as(cfg, test, hdr).unwrap();
        let mut data = Vec::new();
        for i in 0..30u64 {
            e.frame(i == 0, true, i * 16).unwrap();
            while let Some(f) = e.packet() {
                data.extend_from_slice(&f.data);
            }
            thread::sleep(Duration::from_millis(5));
        }
        let dir = tempfile::tempdir().unwrap();
        let (raw, out) = (dir.path().join("a.bin"), dir.path().join("a.rgb"));
        std::fs::write(&raw, data).unwrap();
        let ok = std::process::Command::new("tools/ffmpeg.exe")
            .args(["-v", "error", "-i"])
            .arg(&raw)
            .args(["-frames:v", "1", "-pix_fmt", "rgb24", "-f", "rawvideo"])
            .arg(&out)
            .status()
            .unwrap();
        assert!(ok.success());
        std::fs::read(out).unwrap()
    }
    /// The tone curve of the shader for one pixel.
    fn toned(p: &[u8]) -> [f32; 3] {
        let c = [0, 1, 2].map(|i| {
            let v = p[i] as f32 / 255.;
            if v <= 0.04045 { v / 12.92 } else { ((v + 0.055) / 1.055).powf(2.4) }
        });
        let m = c[0].max(c[1]).max(c[2]);
        let x = (m - 0.8) / 0.2;
        let k = if m > 0.8 { (0.8 + 0.2 * x / (1. + x)) / m } else { 1. };
        c.map(|v| {
            let v = v * k;
            255. * if v <= 0.0031308 { v * 12.92 } else { 1.055 * v.powf(1. / 2.4) - 0.055 }
        })
    }
    fn difference(sdr: &[u8], hdr: &[u8]) -> f32 {
        assert_eq!(sdr.len(), hdr.len());
        let sum: f32 = sdr
            .chunks(3)
            .zip(hdr.chunks(3))
            .map(|(a, b)| {
                let a = toned(a);
                (0..3).map(|i| (a[i] - b[i] as f32).abs()).sum::<f32>()
            })
            .sum();
        sum / sdr.len() as f32
    }
    #[test]
    #[ignore = "Requires NVIDIA. Captures the real desktop and window as HDR"]
    fn hdr_keeps_sdr_colours() {
        use windows_sys::Win32::UI::WindowsAndMessaging::FindWindowW;
        let cfg = Options {
            bitrate: 80,
            cursor: false,
            ..Default::default()
        };
        // 2.5 times brighter than SDR, the way Windows shows the desktop in HDR.
        let (a, b) = (picture(&cfg, 640, false), picture(&cfg, 640, true));
        println!("generated: {:?} {:?} {}", &a[..3], &b[..3], difference(&a, &b));
        assert!(difference(&a, &b) < 2.);
        let class: Vec<u16> = "Progman\0".encode_utf16().collect();
        let window = unsafe { FindWindowW(class.as_ptr(), std::ptr::null()) } as usize;
        for window in [0, window] {
            let cfg = Options { window, ..cfg.clone() };
            let (a, b) = (picture(&cfg, 0, false), picture(&cfg, 0, true));
            println!("window {window}: {}", difference(&a, &b));
            assert!(difference(&a, &b) < 4.);
        }
    }
    /// Load of the video encoder: run with nvidia-smi dmon -s u next to it.
    #[test]
    #[ignore = "Captures the real desktop at 1080p60 for 8 s, requires NVIDIA"]
    fn live_load() {
        let mut e = Encoder::open(
            &Options {
                encoder: "nvenc".into(),
                preset: std::env::var("QUANT_TEST_PRESET").unwrap_or("balanced".into()),
                height: 1080,
                fps: 60,
                bitrate: 12,
                ..Default::default()
            },
            0,
        )
        .unwrap();
        let start = Instant::now();
        for i in 0..480u64 {
            assert!(e.frame(i % 120 == 0, true, i * 1000 / 60).unwrap());
            while e.packet().is_some() {}
            let next = Duration::from_micros((i + 1) * 16_667);
            thread::sleep(next.saturating_sub(start.elapsed()));
        }
    }
    #[test]
    #[ignore = "Requires NVIDIA NVENC. Uses generated textures only."]
    fn synthetic_gpu() {
        for (cursor, height) in [(false, 0), (true, 180), (false, 1440)] {
            let mut e = Encoder::open(
                &Options {
                    cursor,
                    height,
                    ..Default::default()
                },
                640,
            )
            .unwrap();
            assert_eq!(e.h, if height > 0 { height } else { 360 });
            for i in 0..50 {
                assert!(e.frame(i % 15 == 0, false, i * 16).unwrap());
                let f = e.packet().unwrap();
                assert!(f.data.len() > 4 && f.key == (i % 15 == 0));
            }
        }
    }
}

#[test]
fn access_failures_are_distinct() {
    assert_eq!(failure(-10001), "desktopDenied");
    assert_eq!(failure(0x80070005u32 as i32), "captureDenied");
    assert_eq!(failure(-8), "windowGone");
}
