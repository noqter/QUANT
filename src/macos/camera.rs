//! Decoding runs on the bridge reader thread. Every H.264 picture is decoded in
//! order, but the UI only ever holds the newest preview. OBS needs the full image.
use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use eframe::egui::ColorImage;
use serde_json::{Value, json};
use std::{ffi::c_void, ptr::NonNull, sync::mpsc::SyncSender, time::Instant};

const LONG_EDGE: u32 = 960;
const SHORT_EDGE: u32 = 540;

fn preview_bounds(w: u32, h: u32) -> [u32; 2] {
    let [pw, ph] = if w >= h {
        [LONG_EDGE, SHORT_EDGE]
    } else {
        [SHORT_EDGE, LONG_EDGE]
    };
    [w.min(pw), h.min(ph)]
}

unsafe extern "C" {
    fn q_camera_new() -> *mut c_void;
    fn q_camera_free(decoder: *mut c_void);
    fn q_camera_decode(
        decoder: *mut c_void,
        annexb: *const u8,
        len: usize,
        key: bool,
        rgba: *mut u8,
        rgba_capacity: usize,
        width: *mut u32,
        height: *mut u32,
        preview_width: *mut u32,
        preview_height: *mut u32,
    ) -> bool;
    fn q_camera_jpeg(decoder: *mut c_void, jpeg: *mut *const u8, jpeg_len: *mut usize) -> bool;
}

pub(super) enum Update {
    Clear,
    Frame(ColorImage, String),
}

fn label(codec: &str, w: u32, h: u32, fps: u64, kbps: u64) -> String {
    let mut line = format!("{codec} · {w} × {h}");
    if fps > 0 {
        line.push_str(&format!(" · {fps} FPS · {:.2} Mbit/s", kbps as f64 / 1000.));
    }
    line
}

// Never display arbitrary text supplied by a paired phone.
fn fallback_reason(code: &str) -> Option<&'static str> {
    Some(match code {
        "unavailable" => "H.264 unavailable",
        "probe" => "H.264 setup failed",
        "frame" => "Camera frame unavailable",
        "encode" => "H.264 encoding failed",
        "format" => "Unsupported H.264 format",
        "decode" => "Mac could not decode H.264",
        "upload" => "H.264 upload failed",
        "timeout" => "H.264 timed out",
        "size" => "H.264 frame too large",
        _ => return None,
    })
}

fn jpeg(encoded: &str, fps: u64, kbps: u64, fallback: Option<&str>) -> Option<Update> {
    let data = B64.decode(encoded).ok()?;
    let mut reader =
        image::ImageReader::with_format(std::io::Cursor::new(data), image::ImageFormat::Jpeg);
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(1920);
    limits.max_image_height = Some(1920);
    limits.max_alloc = Some(24 << 20);
    reader.limits(limits);
    let image = reader.decode().ok()?;
    let (w, h) = (image.width(), image.height());
    let [pw, ph] = preview_bounds(w, h);
    let preview = if w > pw || h > ph {
        image.thumbnail(pw, ph)
    } else {
        image
    }
    .into_rgb8();
    let mut status = label("JPEG", w, h, fps, kbps);
    if let Some(reason) = fallback.and_then(fallback_reason) {
        status.push_str(" · ");
        status.push_str(reason);
    }
    Some(Update::Frame(
        ColorImage::from_rgb([preview.width() as _, preview.height() as _], &preview),
        status,
    ))
}

struct Decoder {
    native: NonNull<c_void>,
    rgba: Vec<u8>,
    last: u64,
    since: Instant,
    frames: u64,
    bytes: u64,
    fps: u64,
    kbps: u64,
}

impl Drop for Decoder {
    fn drop(&mut self) {
        unsafe { q_camera_free(self.native.as_ptr()) }
    }
}

impl Decoder {
    fn new() -> Option<Self> {
        Some(Self {
            native: NonNull::new(unsafe { q_camera_new() })?,
            rgba: vec![0; (LONG_EDGE * SHORT_EDGE * 4) as usize],
            last: 0,
            since: Instant::now(),
            frames: 0,
            bytes: 0,
            fps: 0,
            kbps: 0,
        })
    }

    fn snapshot(&mut self) -> Option<String> {
        let (mut ptr, mut len) = (std::ptr::null(), 0);
        let ok = unsafe { q_camera_jpeg(self.native.as_ptr(), &mut ptr, &mut len) };
        if !ok || ptr.is_null() || len == 0 {
            return None;
        }
        // Core Image owns the bytes until the next decode or drop. Copy now.
        Some(B64.encode(unsafe { std::slice::from_raw_parts(ptr, len) }))
    }

    fn decode(&mut self, data: &[u8], seq: u64, key: bool) -> Option<Update> {
        if seq <= self.last || (!key && (self.last == 0 || seq != self.last + 1)) {
            return None;
        }
        let (mut w, mut h, mut pw, mut ph) = (0, 0, 0, 0);
        // The native side writes at most rgba.len() bytes before returning.
        let ok = unsafe {
            q_camera_decode(
                self.native.as_ptr(),
                data.as_ptr(),
                data.len(),
                key,
                self.rgba.as_mut_ptr(),
                self.rgba.len(),
                &mut w,
                &mut h,
                &mut pw,
                &mut ph,
            )
        };
        let [max_w, max_h] = preview_bounds(w, h);
        if !ok || pw == 0 || ph == 0 || pw > max_w || ph > max_h {
            return None;
        }
        let preview = ColorImage::from_rgba_premultiplied(
            [pw as usize, ph as usize],
            &self.rgba[..(pw * ph * 4) as usize],
        );
        self.last = seq;
        self.frames += 1;
        self.bytes += data.len() as u64;
        let elapsed = self.since.elapsed().as_secs_f64();
        if elapsed >= 1. {
            self.fps = (self.frames as f64 / elapsed).round() as u64;
            self.kbps = (self.bytes as f64 * 8. / elapsed / 1000.).round() as u64;
            self.frames = 0;
            self.bytes = 0;
            self.since = Instant::now();
        }
        Some(Update::Frame(
            preview,
            label("H.264", w, h, self.fps, self.kbps),
        ))
    }
}

#[derive(Default)]
pub(super) struct Receiver(Option<Decoder>);

impl Receiver {
    pub(super) fn receive(&mut self, msg: &Value, bridge: &SyncSender<Value>) -> Option<Update> {
        if msg["clear"] == true {
            self.0 = None;
            return Some(Update::Clear);
        }
        if let Some(data) = msg["jpeg"].as_str() {
            self.0 = None;
            return jpeg(
                data,
                msg["fps"].as_u64().unwrap_or(0),
                msg["kbps"].as_u64().unwrap_or(0),
                msg["fallback"].as_str(),
            );
        }
        if msg["snapshot"] == true {
            let reply = self.0.as_mut().and_then(|d| {
                let jpeg = d.snapshot()?;
                Some(json!({"snapshot":d.last, "jpeg":jpeg}))
            });
            let _ = bridge.try_send(reply.unwrap_or_else(|| json!({"snapshot":0})));
            return None;
        }
        let encoded = msg["h264"].as_str()?;
        let seq = msg["seq"].as_u64()?;
        let key = msg["key"] == true;
        if self.0.is_none() && key {
            self.0 = Decoder::new();
        }
        let decoded = self.0.as_mut().and_then(|decoder| {
            let preview = decoder.decode(&B64.decode(encoded).ok()?, seq, key)?;
            let reply = if msg["obs"] == true {
                let jpeg = decoder.snapshot()?;
                json!({"decoded":seq, "jpeg":jpeg})
            } else {
                json!({"decoded":seq, "ok":true})
            };
            Some((preview, reply))
        });
        if let Some((preview, reply)) = decoded {
            if bridge.try_send(reply).is_ok() {
                return Some(preview);
            }
        } else {
            // Complete the pending request immediately so the phone can switch to JPEG.
            let _ = bridge.try_send(json!({"decoded":seq}));
        }
        self.0 = None;
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

    // Two red 64 × 48 frames from FFmpeg's color source, x264 baseline, Annex B.
    const IDR: &str = "AAAAAQkQAAAAAWdCwAraEewEQAAAAwBAAAAPI8SJqAAAAAFozg/IAAABZYiEBL///wRRQABEt8cAAR9Y4AAsIScnJ111111114A=";
    const DELTA: &str = "AAAAAQkwAAABQZogF/Gw";

    #[test]
    fn preview_and_obs_follow_the_same_ordered_stream() {
        let (tx, rx) = mpsc::sync_channel(1);
        let mut camera = Receiver::default();
        for (seq, data, ok) in [
            (1, DELTA, false),
            (2, IDR, true),
            (3, DELTA, true),
            (5, DELTA, false),
            (6, DELTA, false),
            (7, IDR, true),
        ] {
            let frame = json!({"seq":seq,"key":data==IDR,"h264":data,"obs":seq!=3});
            let preview = camera.receive(&frame, &tx);
            let reply = rx.try_recv().unwrap();
            assert_eq!(reply["decoded"], seq);
            if !ok {
                assert!(preview.is_none() && reply["jpeg"].is_null());
                continue;
            }
            let Some(Update::Frame(pixels, label)) = preview else {
                panic!("no preview")
            };
            assert_eq!(pixels.size, [64, 48]);
            // VideoToolbox and Core Image apply colour-space conversions to this lossy fixture.
            let red = pixels.pixels[0];
            assert!(red.r() > 200 && red.g() < 60 && red.b() < 60, "{red:?}");
            assert!(label.starts_with("H.264 · 64 × 48"));
            let reply = if seq == 3 {
                assert_eq!(reply, json!({"decoded":seq, "ok":true}));
                camera.receive(&json!({"snapshot":true}), &tx);
                let snapshot = rx.try_recv().unwrap();
                assert_eq!(snapshot["snapshot"], seq);
                snapshot
            } else {
                reply
            };
            let bytes = B64.decode(reply["jpeg"].as_str().unwrap()).unwrap();
            let obs =
                image::load_from_memory_with_format(&bytes, image::ImageFormat::Jpeg).unwrap();
            assert_eq!((obs.width(), obs.height()), (64, 48));
            assert!(obs.to_rgb8()[(0, 0)][0] > 200);
        }
        assert!(matches!(
            camera.receive(&json!({"clear":true}), &tx),
            Some(Update::Clear)
        ));
        camera.receive(&json!({"snapshot":true}), &tx);
        assert_eq!(rx.try_recv().unwrap(), json!({"snapshot":0}));
        let next = json!({"seq":8, "key":false, "h264":DELTA});
        assert!(camera.receive(&next, &tx).is_none());
        assert_eq!(rx.try_recv().unwrap(), json!({"decoded":8}));
    }

    #[test]
    fn rejected_video_allows_jpeg_at_full_resolution() {
        let mut camera = Receiver::default();
        let (tx, rx) = mpsc::sync_channel(1);
        for bad in ["!", "AAAAAWU=", DELTA] {
            let packet = json!({"seq":1, "key":true, "h264":bad});
            assert!(camera.receive(&packet, &tx).is_none());
            assert_eq!(rx.try_recv().unwrap(), json!({"decoded":1}));
        }
        let mut bytes = Vec::new();
        image::codecs::jpeg::JpegEncoder::new(&mut bytes)
            .encode_image(&image::RgbImage::new(1080, 1920))
            .unwrap();
        let msg = json!({"jpeg":B64.encode(bytes), "fps":28, "kbps":2340});
        let Some(Update::Frame(pixels, label)) = camera.receive(&msg, &tx) else {
            panic!("no fallback")
        };
        assert_eq!(label, "JPEG · 1080 × 1920 · 28 FPS · 2.34 Mbit/s");
        assert_eq!(pixels.size, [540, 960]);
        assert!(rx.try_recv().is_err());
    }

    #[test]
    fn jpeg_uses_only_known_fallback_reasons_and_never_upscales() {
        let (tx, _) = mpsc::sync_channel(1);
        let mut camera = Receiver::default();
        let mut bytes = Vec::new();
        image::codecs::jpeg::JpegEncoder::new(&mut bytes)
            .encode_image(&image::RgbImage::new(240, 320))
            .unwrap();
        let encoded = B64.encode(bytes);
        for (code, expected) in [
            ("decode", "JPEG · 240 × 320 · Mac could not decode H.264"),
            ("timeout", "JPEG · 240 × 320 · H.264 timed out"),
            ("decode\nUnexpected message", "JPEG · 240 × 320"),
            ("TIMEOUT", "JPEG · 240 × 320"),
        ] {
            let msg = json!({"jpeg":encoded, "fallback":code});
            let Some(Update::Frame(pixels, label)) = camera.receive(&msg, &tx) else {
                panic!("no preview")
            };
            assert_eq!(pixels.size, [240, 320]);
            assert_eq!(label, expected);
        }
    }
}
