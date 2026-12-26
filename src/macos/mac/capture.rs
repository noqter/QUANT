//! Screen and window recording.
use std::ffi::{c_char, c_void};
use std::path::Path;

#[repr(C)]
pub struct Params {
    pub monitor: u32,
    pub window: u64,
    pub fps: u32,
    pub mbps: u32,
    pub height: u32,
    pub cursor: i32,
    pub test: i32,
    pub codec: i32,
    pub preset: i32,
    pub full: i32,
    pub hdr: i32,
}

unsafe extern "C" {
    pub fn vx_open(
        p: *const Params,
        result: *mut *mut c_void,
        w: *mut u32,
        h: *mut u32,
        codec: *mut i32,
    ) -> i32;
    pub fn vx_frame(d: *mut c_void, flags: i32, ts: i64) -> i32;
    pub fn vx_packet(
        d: *mut c_void,
        bytes: *mut *const u8,
        len: *mut u32,
        ts: *mut i64,
        key: *mut i32,
    ) -> i32;
    pub fn vx_close(d: *mut c_void);
    fn qm_capture_exclude(window: u32);
    fn qm_capture_owner(window: u32) -> u32;
    fn qm_mp4_open(
        path: *const c_char,
        hevc: bool,
        headers: *const u8,
        len: usize,
        aac: u32,
        error: *mut i32,
    ) -> *mut c_void;
    fn qm_mp4_video(m: *mut c_void, data: *const u8, len: usize, ms: i64, duration: i64, key: bool) -> i32;
    fn qm_mp4_audio(m: *mut c_void, pcm: *const u8, len: usize, at: i64) -> i32;
    fn qm_mp4_pending(m: *mut c_void) -> usize;
    fn qm_mp4_finish(m: *mut c_void, end: i64) -> i32;
    fn qm_mp4_close(m: *mut c_void);
}

/// Process of a window, also a minimised one. 0 when it is gone.
pub fn owner(window: u32) -> u32 {
    unsafe { qm_capture_owner(window) }
}
/// Leaves this window (a CGWindowID, 0 for none) out of the running display capture.
pub fn exclude(window: u32) {
    unsafe { qm_capture_exclude(window) }
}

fn check(code: i32) -> Result<(), String> {
    match code {
        0 => Ok(()),
        code => Err(format!("MP4 writer {code}")),
    }
}

/// MP4 writer: encoded video is passed through, PCM becomes AAC.
/// Dropping it without `finish` leaves no usable file.
pub struct Mp4(*mut c_void);
impl Mp4 {
    /// `headers` holds the parameter sets in Annex B. `aac` is the audio bit rate, 0 for no sound.
    pub fn open(path: &Path, hevc: bool, headers: &[u8], aac: u32) -> Result<Self, String> {
        let path = super::c_path(path)?;
        let mut error = 0;
        let m = unsafe {
            qm_mp4_open(path.as_ptr(), hevc, headers.as_ptr(), headers.len(), aac, &mut error)
        };
        if m.is_null() {
            return Err(format!("MP4 writer {error}"));
        }
        Ok(Self(m))
    }
    /// One Annex B picture, times in ms.
    pub fn video(&mut self, data: &[u8], ms: u64, duration: u64, key: bool) -> Result<(), String> {
        check(unsafe {
            qm_mp4_video(self.0, data.as_ptr(), data.len(), ms as i64, duration as i64, key)
        })
    }
    /// 48 kHz stereo s16; `at` is the index of the first sample frame.
    pub fn audio(&mut self, pcm: &[u8], at: u64) -> Result<(), String> {
        check(unsafe { qm_mp4_audio(self.0, pcm.as_ptr(), pcm.len(), at as i64) })
    }
    /// Bytes handed over that the writer has not taken yet.
    pub fn pending(&self) -> usize {
        unsafe { qm_mp4_pending(self.0) }
    }
    pub fn finish(mut self, end: u64) -> Result<(), String> {
        let m = std::mem::replace(&mut self.0, std::ptr::null_mut());
        check(unsafe { qm_mp4_finish(m, end as i64) })
    }
}
impl Drop for Mp4 {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { qm_mp4_close(self.0) }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;
    use std::time::{Duration, Instant};

    struct Packet {
        data: Vec<u8>,
        ms: u64,
        key: bool,
    }
    struct Encoder(*mut c_void, u32, u32, i32);
    impl Encoder {
        fn open(p: &Params) -> Result<Self, i32> {
            let mut e = Self(std::ptr::null_mut(), 0, 0, 0);
            match unsafe { vx_open(p, &mut e.0, &mut e.1, &mut e.2, &mut e.3) } {
                0 => Ok(e),
                code => Err(code),
            }
        }
        fn frame(&mut self, flags: i32, ms: u64) -> i32 {
            unsafe { vx_frame(self.0, flags, ms as i64 * 10_000) }
        }
        fn packets(&mut self, out: &mut Vec<Packet>) {
            let (mut ptr, mut len, mut ts, mut key) = (std::ptr::null(), 0, 0, 0);
            while unsafe { vx_packet(self.0, &mut ptr, &mut len, &mut ts, &mut key) } == 1 {
                out.push(Packet {
                    data: unsafe { std::slice::from_raw_parts(ptr, len as usize) }.to_vec(),
                    ms: ts as u64 / 10_000,
                    key: key != 0,
                });
            }
        }
    }
    impl Drop for Encoder {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { vx_close(self.0) }
            }
        }
    }
    fn params(test: i32, codec: i32, full: i32) -> Params {
        Params {
            monitor: 0,
            window: 0,
            fps: 30,
            mbps: 8,
            height: 0,
            cursor: 0,
            test,
            codec,
            preset: 1,
            full,
            hdr: 0,
        }
    }
    fn write(path: &Path, hevc: bool, packets: &[Packet], sound_ms: u64, sound: bool, end: u64) {
        let aac = if sound { 160_000 } else { 0 };
        let mut mp4 = Mp4::open(path, hevc, &packets[0].data, aac).unwrap();
        let mut at = 0;
        for (i, p) in packets.iter().enumerate() {
            while at / 48 < p.ms.min(sound_ms) {
                let tone: Vec<u8> = (0..960u64)
                    .flat_map(|n| {
                        let t = (at + n) as f32 / 48000.;
                        let v = ((t * 440. * std::f32::consts::TAU).sin() * 3000.) as i16;
                        [v, v].into_iter().flat_map(i16::to_le_bytes)
                    })
                    .collect();
                mp4.audio(&tone, at).unwrap();
                at += 960;
            }
            let until = packets.get(i + 1).map_or(end, |n| n.ms);
            mp4.video(&p.data, p.ms, until - p.ms, p.key).unwrap();
        }
        mp4.finish(end).unwrap();
    }
    fn probe(path: &Path) -> String {
        let out = Command::new("ffprobe")
            .args(["-v", "error", "-of", "compact", "-show_entries"])
            .arg("stream=codec_name,pix_fmt,color_range,color_space,width,height,nb_frames:format=duration")
            .arg(path)
            .output()
            .expect("ffprobe");
        String::from_utf8_lossy(&out.stdout).into_owned()
    }
    fn seconds(probe: &str) -> f64 {
        let at = probe.find("duration=").unwrap() + 9;
        probe[at..].trim().parse().unwrap()
    }

    #[test]
    #[ignore = "needs the hardware encoder, ffprobe and ffmpeg (QUANT_FFMPEG)"]
    fn generated_frames_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        for (codec, full, out, name, pix) in [
            (0, 0, 1, "h264", "yuv420p"),
            (2, 0, 2, "hevc", "yuv420p"),
            (4, 0, 4, "h264", "yuv420p"),
            (0, 1, 0x102, "hevc", "yuv444p"),
        ] {
            let mut e = Encoder::open(&params(640, codec, full)).unwrap();
            assert_eq!((e.1, e.2, e.3), (640, 360, out), "codec {codec} full {full}");
            let mut packets = vec![];
            for i in 0..60u64 {
                assert_eq!(e.frame((i % 30 == 0) as i32, 1000 + i * 1000 / 30), 1);
                let before = packets.len();
                e.packets(&mut packets);
                assert_eq!(packets.len(), before + 1, "frame {i} not ready");
                assert_eq!(packets[before].key, i % 30 == 0);
            }
            for p in &mut packets {
                p.ms -= 1000;
            }
            // Full sound, sound that ends early, sound that never comes, no sound.
            for (sound, sound_ms) in [(true, 2000), (true, 500), (true, 0), (false, 0)] {
                let path = dir.path().join(format!("{codec}-{full}-{sound_ms}-{sound}.mp4"));
                write(&path, out & 0xff == 2, &packets, sound_ms, sound, 2000);
                let p = probe(&path);
                for want in [
                    format!("codec_name={name}"),
                    format!("pix_fmt={pix}"),
                    "color_range=tv".into(),
                    "color_space=bt709".into(),
                    "nb_frames=60".into(),
                ] {
                    assert!(p.contains(&want), "{want} missing in {p}");
                }
                // A track that never got data may stay as an empty one.
                if !sound || sound_ms > 0 {
                    assert_eq!(p.contains("codec_name=aac"), sound, "{p}");
                }
                assert!((seconds(&p) - 2.0).abs() < 0.1, "{p}");
            }
            let ffmpeg = std::env::var_os("QUANT_FFMPEG").unwrap_or_else(|| "ffmpeg".into());
            let pixel = Command::new(ffmpeg)
                .args(["-v", "error", "-xerror", "-i"])
                .arg(dir.path().join(format!("{codec}-{full}-2000-true.mp4")))
                .args(["-vf", "scale=in_color_matrix=bt709:in_range=tv", "-frames:v", "1"])
                .args(["-f", "rawvideo", "-pix_fmt", "rgb24", "-"])
                .output()
                .expect("ffmpeg")
                .stdout;
            let at = (180 * 640 + 320) * 3;
            let rgb = &pixel[at..at + 3];
            println!("codec {codec} full {full}: {rgb:?}");
            assert!(rgb[0].abs_diff(51) <= 4 && rgb[1].abs_diff(128) <= 4, "{rgb:?}");
        }
    }

    #[test]
    #[ignore = "needs a video encoder and the screen"]
    fn size_rule_and_missing_monitor() {
        for (height, want) in [(0, (640, 360)), (180, (320, 180)), (720, (640, 360)), (1440, (2560, 1440))] {
            let e = Encoder::open(&Params {
                height,
                ..params(640, 0, 0)
            })
            .unwrap();
            assert_eq!((e.1, e.2), want);
        }
        assert_eq!(Encoder::open(&params(64, 0, 0)).err(), Some(-3));
        let missing = Encoder::open(&Params {
            monitor: 99,
            ..params(0, 0, 0)
        });
        assert_eq!(missing.err(), Some(0x887a0002u32 as i32));
        let gone = Encoder::open(&Params {
            window: u32::MAX as u64,
            ..params(0, 0, 0)
        });
        assert_eq!(gone.err(), Some(-8));
    }

    fn cpu_seconds() -> f64 {
        let mut u: libc::rusage = unsafe { std::mem::zeroed() };
        unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut u) };
        let t = |v: libc::timeval| v.tv_sec as f64 + v.tv_usec as f64 / 1e6;
        t(u.ru_utime) + t(u.ru_stime)
    }

    /// QUANT_LIVE_HEIGHT, _CODEC, _FULL and _WINDOW=1 choose the variant.
    #[test]
    #[ignore = "records the real desktop for 8 s into a temp dir"]
    fn live_desktop() {
        let env = |name: &str| std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(0);
        let window = crate::mac::windows()
            .into_iter()
            .find(|w| w.layer == 0 && w.rect.right - w.rect.left > 300)
            .map(|w| w.id);
        let single = env("QUANT_LIVE_WINDOW") == 1;
        let opened = Instant::now();
        let mut e = Encoder::open(&Params {
            window: if single { window.unwrap() as u64 } else { 0 },
            fps: 60,
            mbps: 20,
            height: env("QUANT_LIVE_HEIGHT") as u32,
            cursor: 1,
            ..params(0, env("QUANT_LIVE_CODEC"), env("QUANT_LIVE_FULL"))
        })
        .unwrap();
        println!("open {} ms", opened.elapsed().as_millis());
        let (mut packets, mut fresh) = (vec![], 0u32);
        let (start, cpu) = (Instant::now(), cpu_seconds());
        for i in 0..480u64 {
            match e.frame((i % 60 == 0) as i32, i * 1000 / 60) {
                1 => fresh += 1,
                0 => {}
                code => panic!("vx_frame {code:#x}"),
            }
            e.packets(&mut packets);
            // Swapping the filter must not stall or fail the stream.
            if i == 240 && !single {
                let t = Instant::now();
                exclude(window.unwrap_or(0));
                assert!(matches!(e.frame(0, i * 1000 / 60 + 1), 0 | 1));
                println!("exclude {} ms", t.elapsed().as_millis());
            }
            std::thread::sleep(Duration::from_micros((i + 1) * 1_000_000 / 60).saturating_sub(start.elapsed()));
        }
        let (wall, cpu) = (start.elapsed().as_secs_f64(), cpu_seconds() - cpu);
        std::thread::sleep(Duration::from_millis(200));
        e.packets(&mut packets);
        exclude(0);
        println!(
            "{}x{} codec {:#x}: {fresh} pictures in {wall:.1} s = {:.1} fps, CPU {:.1} % of one core, {} packets, {:.1} Mb/s",
            e.1,
            e.2,
            e.3,
            fresh as f64 / wall,
            cpu / wall * 100.,
            packets.len(),
            packets.iter().map(|p| p.data.len()).sum::<usize>() as f64 * 8e-6 / wall,
        );
        assert!(!packets.is_empty() && packets[0].key);
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("live.mp4");
        let end = packets.last().unwrap().ms + 16;
        write(&path, e.3 & 0xff == 2, &packets, end, true, end);
        let p = probe(&path);
        println!("{p}");
        assert!((seconds(&p) - end as f64 / 1000.).abs() < 0.2, "{p}");
        let closing = Instant::now();
        // Close with frames still in flight.
        e.frame(1, end + 1);
        drop(e);
        println!("close {} ms", closing.elapsed().as_millis());
    }
}
