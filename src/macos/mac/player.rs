//! Video playback and exact frames.
use super::c_path;
use super::{Result, err};
use std::ffi::{c_char, c_int, c_void};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering::SeqCst};

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct State {
    pub position: f64,
    pub duration: f64,
    pub volume: f32,
    pub playing: bool,
    pub muted: bool,
    pub failed: bool,
}

unsafe extern "C" {
    fn qm_player_open(path: *const c_char, video: bool) -> *mut c_void;
    fn qm_player_close(h: *mut c_void);
    fn qm_player_play(h: *mut c_void, on: bool);
    fn qm_player_seek(h: *mut c_void, seconds: f64);
    fn qm_player_volume(h: *mut c_void, volume: f32, muted: bool);
    fn qm_player_state(h: *mut c_void) -> State;
    fn qm_player_place(h: *mut c_void, window: isize, x: f64, y: f64, w: f64, h_: f64);
    fn qm_frames_open(path: *const c_char) -> *mut c_void;
    fn qm_frames_close(h: *mut c_void);
    fn qm_frames_read(
        h: *mut c_void,
        at: f64,
        out: *mut *mut u8,
        w: *mut c_int,
        h_: *mut c_int,
    ) -> c_int;
    fn qm_strip(path: *const c_char, count: c_int, height: c_int, got: Got, data: *mut c_void);
}
type Got = extern "C" fn(*mut c_void, c_int, *const u8, c_int, c_int) -> bool;

/// Evenly spaced small pictures of a video: number, width and height, RGBA. Blocks until
/// all are read or `got` answers false.
pub fn strip<F: FnMut(usize, [usize; 2], &[u8]) -> bool>(path: &Path, count: usize, height: usize, mut got: F) {
    extern "C" fn call<F: FnMut(usize, [usize; 2], &[u8]) -> bool>(data: *mut c_void, i: c_int, rgba: *const u8, w: c_int, h: c_int) -> bool {
        let size = [w as usize, h as usize];
        let rgba = unsafe { std::slice::from_raw_parts(rgba, size[0] * size[1] * 4) };
        unsafe { (*data.cast::<F>())(i as usize, size, rgba) }
    }
    if let Ok(path) = c_path(path) {
        unsafe { qm_strip(path.as_ptr(), count as _, height as _, call::<F>, (&raw mut got).cast()) }
    }
}

/// AVPlayer with an optional view over the window content. Main thread only.
pub struct Player(*mut c_void);
impl Player {
    /// None when AVFoundation cannot decode the file.
    pub fn open(path: &Path, video: bool) -> Option<Self> {
        let path = c_path(path).ok()?;
        let h = unsafe { qm_player_open(path.as_ptr(), video) };
        (!h.is_null()).then(|| Self(h))
    }
    pub fn play(&self, on: bool) {
        unsafe { qm_player_play(self.0, on) }
    }
    pub fn seek(&self, seconds: f64) {
        unsafe { qm_player_seek(self.0, seconds) }
    }
    pub fn volume(&self, volume: f32, muted: bool) {
        unsafe { qm_player_volume(self.0, volume, muted) }
    }
    pub fn state(&self) -> State {
        unsafe { qm_player_state(self.0) }
    }
    /// x, y, width, height in points from the top left of the content of the
    /// NSWindow. None hides the video.
    pub fn place(&self, window: isize, area: Option<[f64; 4]>) {
        let [x, y, w, h] = area.unwrap_or_default();
        unsafe { qm_player_place(self.0, window, x, y, w, h) }
    }
}
impl Drop for Player {
    fn drop(&mut self) {
        unsafe { qm_player_close(self.0) }
    }
}

/// Reads exact frames of a video file.
pub struct Reader(*mut c_void);
impl Reader {
    pub fn open(path: &Path) -> Result<Self> {
        let path = c_path(path)?;
        let h = unsafe { qm_frames_open(path.as_ptr()) };
        if h.is_null() {
            return Err("No video frames".into());
        }
        Ok(Self(h))
    }
    /// Width, height and RGBA of the frame at the time. None while it stays the same.
    pub fn read(&mut self, at: f64) -> Result<Option<(usize, usize, Vec<u8>)>> {
        let (mut data, mut w, mut h) = (std::ptr::null_mut(), 0, 0);
        match unsafe { qm_frames_read(self.0, at, &mut data, &mut w, &mut h) } {
            0 => Ok(None),
            1 => {
                let (w, h) = (w as usize, h as usize);
                let pixels = unsafe { std::slice::from_raw_parts(data, w * h * 4) }.to_vec();
                unsafe { libc::free(data.cast()) };
                Ok(Some((w, h, pixels)))
            }
            -2 => Err("Video dimensions".into()),
            _ => Err("No video frames".into()),
        }
    }
}
impl Drop for Reader {
    fn drop(&mut self) {
        unsafe { qm_frames_close(self.0) }
    }
}

/// Makes an MP4 or M4A of a file that AVFoundation cannot open, such as webm,
/// mkv, avi or ogg. Keeps the video stream when that is enough.
pub fn playable_copy(
    ffmpeg: &Path,
    file: &Path,
    folder: &Path,
    video: bool,
    cancel: &AtomicBool,
) -> Result<PathBuf> {
    let out = folder.join(if video { "play.mp4" } else { "play.m4a" });
    let tries: &[&str] = if video {
        &[
            "-map 0:v:0 -map 0:a:0? -c:v copy -c:a aac",
            "-map 0:v:0 -map 0:a:0? -c:v h264_videotoolbox -allow_sw 1 -b:v 12M -pix_fmt yuv420p \
             -vf scale=trunc(iw/2)*2:trunc(ih/2)*2 -c:a aac",
        ]
    } else {
        &["-vn -map 0:a:0 -c:a aac"]
    };
    for args in tries {
        let mut child = Command::new(ffmpeg)
            .args(["-v", "error", "-nostdin", "-y", "-protocol_whitelist", "file", "-i"])
            .arg(file)
            .args(args.split_whitespace())
            .arg(&out)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(err)?;
        let status = loop {
            if cancel.load(SeqCst) {
                let _ = child.kill();
                let _ = child.wait();
                return Err("cancelled".into());
            }
            if let Some(status) = child.try_wait().map_err(err)? {
                break status;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        };
        if status.success() && Player::open(&out, video).is_some() {
            return Ok(out);
        }
    }
    Err("playFailed".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "needs ffmpeg (QUANT_FFMPEG)"]
    fn playback_frames_and_copies_without_a_window() {
        let ffmpeg = PathBuf::from(std::env::var_os("QUANT_FFMPEG").unwrap_or("ffmpeg".into()));
        let tmp = tempfile::tempdir().unwrap();
        // Red above blue, the other way round after one second.
        let source = "color=red:size=320x240:rate=25:duration=4,drawbox=y=120:w=320:h=120:c=blue:t=fill,\
            drawbox=y=0:w=320:h=120:c=blue:t=fill:enable='gte(t,1)',\
            drawbox=y=120:w=320:h=120:c=red:t=fill:enable='gte(t,1)'";
        let make = |name: &str, args: &str| {
            let out = tmp.path().join(name);
            let ok = Command::new(&ffmpeg)
                .args(["-v", "error", "-f", "lavfi", "-i", source])
                .args(["-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-shortest"])
                .args(args.split_whitespace())
                .arg(&out)
                .status()
                .unwrap();
            assert!(ok.success(), "{name}");
            out
        };
        let mp4 = make("Test přehrávání.mp4", "-c:v libx264 -pix_fmt yuv420p -c:a aac");
        let check = |file: &Path| {
            let mut reader = Reader::open(file).unwrap();
            // Forward, the same frame, a jump ahead and back.
            for (at, red_on_top) in [(0.0, true), (0.4, true), (2.0, false), (3.9, false), (0.4, true)] {
                let (w, h, rgba) = reader.read(at).unwrap().unwrap();
                assert_eq!((w, h), (320, 240));
                let pixel = |y: usize| &rgba[(y * w + w / 2) * 4..][..3];
                let red = |p: &[u8]| p[0] > 180 && p[1] < 70 && p[2] < 70;
                assert_eq!(red(pixel(h / 4)), red_on_top, "{at} {file:?} {:?} {:?}", pixel(h / 4), pixel(h * 3 / 4));
                assert_eq!(red(pixel(h * 3 / 4)), !red_on_top, "{at}");
                assert!(reader.read(at).unwrap().is_none());
            }
        };
        check(&mp4);

        let mut tops = vec![];
        strip(&mp4, 8, 120, |i, size, rgba| {
            assert_eq!((i, size), (tops.len(), [160, 120]));
            tops.push(rgba[(30 * 160 + 80) * 4] > 180);
            true
        });
        // The second one, at 0.75 s, may come from the change at 1 s.
        assert!(tops.len() == 8 && tops[0] && !tops[2..].contains(&true), "{tops:?}");
        let mut calls = 0;
        strip(&mp4, 8, 120, |_, _, _| {
            calls += 1;
            false
        });
        assert_eq!(calls, 1);

        // Playback itself advances only while the main run loop runs, which a test thread cannot do.
        let player = Player::open(&mp4, true).unwrap();
        player.volume(0., true);
        let state = player.state();
        assert!((state.duration - 4.).abs() < 0.1 && state.muted && !state.playing);
        player.place(0, Some([0., 0., 10., 10.]));
        drop(player);

        let webm = make("v.webm", "-c:v libvpx-vp9 -b:v 1M -c:a libopus");
        let mkv = make("v.mkv", "-c:v libx264 -pix_fmt yuv420p -c:a aac");
        let avi = make("v.avi", "-c:v mpeg4 -q:v 2 -c:a mp3");
        for file in [webm, mkv, avi] {
            assert!(Player::open(&file, true).is_none(), "{file:?} plays directly");
            let folder = tempfile::tempdir().unwrap();
            let copy =
                playable_copy(&ffmpeg, &file, folder.path(), true, &AtomicBool::new(false)).unwrap();
            println!("{file:?}");
            check(&copy);
        }
        let ogg = tmp.path().join("a.ogg");
        assert!(
            Command::new(&ffmpeg)
                .args(["-v", "error", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo"])
                .args(["-t", "1", "-c:a", "libopus"])
                .arg(&ogg)
                .status()
                .unwrap()
                .success()
        );
        if Player::open(&ogg, false).is_none() {
            let folder = tempfile::tempdir().unwrap();
            playable_copy(&ffmpeg, &ogg, folder.path(), false, &AtomicBool::new(false)).unwrap();
        }
        let folder = tempfile::tempdir().unwrap();
        assert!(
            playable_copy(&ffmpeg, &tmp.path().join("v.avi"), folder.path(), true, &AtomicBool::new(true))
                .is_err()
        );
    }
}
