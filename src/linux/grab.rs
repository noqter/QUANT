//! Pictures of one Wayland monitor through wlr-screencopy, as JPEG frames.
//!
//! gpu-screen-recorder reads monitors from the graphics driver and cannot see
//! one that only exists inside the compositor. The compositor itself can copy
//! any of its monitors into shared memory, and it waits until something on
//! them changes, so a still screen costs nothing.
use super::desktop::{self, Desktop};
use image::{RgbImage, codecs::jpeg::JpegEncoder, imageops};
use quant::engine::{Result, err};
use std::{
    fs::File,
    os::{
        fd::{AsFd, AsRawFd, FromRawFd},
        unix::fs::FileExt,
    },
    time::{Duration, Instant},
};
use wayland_client::{
    Connection, Dispatch, EventQueue, Proxy, QueueHandle, WEnum, delegate_noop,
    globals::{GlobalListContents, registry_queue_init},
    protocol::{
        wl_buffer::WlBuffer,
        wl_output::{self, Transform, WlOutput},
        wl_registry,
        wl_shm::{Format, WlShm},
        wl_shm_pool::WlShmPool,
    },
};
use wayland_protocols_wlr::screencopy::v1::client::{
    zwlr_screencopy_frame_v1::{self, Flags, ZwlrScreencopyFrameV1},
    zwlr_screencopy_manager_v1::ZwlrScreencopyManagerV1,
};

/// The widest picture sent to a phone.
pub const WIDTH: u32 = 1440;
pub const QUALITY: u8 = 75;
/// About 14 pictures a second.
const PACE: Duration = Duration::from_millis(70);
/// Hyprland forgets what changed between two copies, so a screen that went
/// quiet is copied once more.
const SETTLE: Duration = Duration::from_millis(300);

/// Layout of one picture in shared memory.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Spec {
    format: Format,
    width: u32,
    height: u32,
    stride: u32,
}
impl Spec {
    /// Bytes for the whole picture, or nothing for a layout that makes no sense.
    fn bytes(&self) -> Option<i32> {
        let (step, _) = layout(self.format)?;
        let row = self.width.checked_mul(step as u32)?;
        if self.width == 0 || self.height == 0 || self.stride < row {
            return None;
        }
        i32::try_from(self.stride as u64 * self.height as u64).ok()
    }
}

/// Bytes of one pixel, and the lowest bit with the number of bits of red,
/// green and blue in it. The names say the order from the highest bit down.
fn layout(format: Format) -> Option<(usize, [(u32, u32); 3])> {
    let eight = |r, g, b| [(r, 8), (g, 8), (b, 8)];
    let ten = |r, g, b| [(r, 10), (g, 10), (b, 10)];
    Some(match format {
        Format::Argb8888 | Format::Xrgb8888 => (4, eight(16, 8, 0)),
        Format::Abgr8888 | Format::Xbgr8888 => (4, eight(0, 8, 16)),
        Format::Rgba8888 | Format::Rgbx8888 => (4, eight(24, 16, 8)),
        Format::Bgra8888 | Format::Bgrx8888 => (4, eight(8, 16, 24)),
        Format::Argb2101010 | Format::Xrgb2101010 => (4, ten(20, 10, 0)),
        Format::Abgr2101010 | Format::Xbgr2101010 => (4, ten(0, 10, 20)),
        Format::Rgba1010102 | Format::Rgbx1010102 => (4, ten(22, 12, 2)),
        Format::Bgra1010102 | Format::Bgrx1010102 => (4, ten(2, 12, 22)),
        Format::Rgb888 => (3, eight(16, 8, 0)),
        Format::Bgr888 => (3, eight(0, 8, 16)),
        Format::Rgb565 => (2, [(11, 5), (5, 6), (0, 5)]),
        Format::Bgr565 => (2, [(0, 5), (5, 6), (11, 5)]),
        _ => return None,
    })
}

fn to_rgb(spec: &Spec, data: &[u8]) -> Option<RgbImage> {
    let (step, colours) = layout(spec.format)?;
    if data.len() < spec.bytes()? as usize {
        return None;
    }
    let mut rgb = Vec::with_capacity(spec.width as usize * spec.height as usize * 3);
    for row in data.chunks(spec.stride as usize).take(spec.height as usize) {
        let pixels = row[..spec.width as usize * step].chunks_exact(step);
        // Whole bytes are by far the most common case.
        if colours.iter().all(|c| c.1 == 8) {
            let [r, g, b] = colours.map(|c| c.0 as usize / 8);
            for p in pixels {
                rgb.extend([p[r], p[g], p[b]]);
            }
        } else {
            for p in pixels {
                let mut all = [0u8; 4];
                all[..step].copy_from_slice(p);
                let all = u32::from_le_bytes(all);
                rgb.extend(colours.map(|(shift, bits)| {
                    let max = (1 << bits) - 1;
                    ((all >> shift & max) * 255 / max) as u8
                }));
            }
        }
    }
    RgbImage::from_raw(spec.width, spec.height, rgb)
}

/// The copy has the orientation of the monitor's own pixels. Turns it the way
/// the picture is meant to be seen.
fn upright(mut img: RgbImage, y_invert: bool, transform: Transform) -> RgbImage {
    if y_invert {
        imageops::flip_vertical_in_place(&mut img);
    }
    let mut img = match transform {
        Transform::_90 | Transform::Flipped90 => imageops::rotate90(&img),
        Transform::_180 | Transform::Flipped180 => imageops::rotate180(&img),
        Transform::_270 | Transform::Flipped270 => imageops::rotate270(&img),
        _ => img,
    };
    if matches!(
        transform,
        Transform::Flipped | Transform::Flipped90 | Transform::Flipped180 | Transform::Flipped270
    ) {
        imageops::flip_horizontal_in_place(&mut img);
    }
    img
}

/// Even numbers, as encoders like them, and never larger than the original.
pub fn fit(width: u32, height: u32) -> (u32, u32) {
    if width <= WIDTH {
        return (width, height);
    }
    let height = (height as u64 * WIDTH as u64 / width as u64) as u32;
    (WIDTH, (height & !1).max(2))
}

fn jpeg(img: RgbImage) -> Result<Vec<u8>> {
    let (w, h) = fit(img.width(), img.height());
    let img = if w == img.width() {
        img
    } else {
        imageops::thumbnail(&img, w, h)
    };
    let mut out = Vec::new();
    JpegEncoder::new_with_quality(&mut out, QUALITY)
        .encode_image(&img)
        .map_err(err)?;
    Ok(out)
}

// ---------------------------------------------------------------------------

struct Monitor {
    global: u32,
    output: WlOutput,
    name: String,
    transform: Transform,
}
#[derive(Default)]
struct State {
    monitors: Vec<Monitor>,
    // About the copy under way.
    spec: Option<Spec>,
    offered: bool,
    y_invert: bool,
    /// Ready or failed.
    result: Option<bool>,
}
impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for State {
    fn event(
        state: &mut Self,
        _: &wl_registry::WlRegistry,
        event: wl_registry::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let wl_registry::Event::GlobalRemove { name } = event {
            state.monitors.retain(|m| m.global != name);
        }
    }
}
impl Dispatch<WlOutput, u32> for State {
    fn event(
        state: &mut Self,
        _: &WlOutput,
        event: wl_output::Event,
        global: &u32,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        let Some(m) = state.monitors.iter_mut().find(|m| m.global == *global) else {
            return;
        };
        match event {
            wl_output::Event::Name { name } => m.name = name,
            wl_output::Event::Geometry {
                transform: WEnum::Value(t),
                ..
            } => m.transform = t,
            _ => {}
        }
    }
}
impl Dispatch<ZwlrScreencopyFrameV1, ()> for State {
    fn event(
        state: &mut Self,
        frame: &ZwlrScreencopyFrameV1,
        event: zwlr_screencopy_frame_v1::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        use zwlr_screencopy_frame_v1::Event;
        match event {
            Event::Buffer {
                format,
                width,
                height,
                stride,
            } => {
                state.spec = format.into_result().ok().map(|format| Spec {
                    format,
                    width,
                    height,
                    stride,
                });
                // Older versions offer only this one kind of buffer.
                state.offered |= frame.version() < 3;
            }
            Event::BufferDone => state.offered = true,
            Event::Flags {
                flags: WEnum::Value(f),
            } => state.y_invert = f.contains(Flags::YInvert),
            Event::Ready { .. } => state.result = Some(true),
            Event::Failed => state.result = Some(false),
            _ => {}
        }
    }
}
delegate_noop!(State: ignore WlShm);
delegate_noop!(State: ignore WlBuffer);
delegate_noop!(State: WlShmPool);
delegate_noop!(State: ZwlrScreencopyManagerV1);

struct Memory {
    spec: Spec,
    file: File,
    pool: WlShmPool,
    buffer: WlBuffer,
}
impl Memory {
    fn new(shm: &WlShm, spec: Spec, qh: &QueueHandle<State>) -> Result<Self> {
        let bytes = spec.bytes().ok_or("picture format")?;
        // SAFETY: the name is a C string; a valid descriptor is owned below.
        let fd = unsafe { libc::memfd_create(c"quant-screen".as_ptr(), libc::MFD_CLOEXEC) };
        if fd < 0 {
            return Err(err(std::io::Error::last_os_error()));
        }
        // SAFETY: just created and owned by nobody else.
        let file = unsafe { File::from_raw_fd(fd) };
        file.set_len(bytes as u64).map_err(err)?;
        let pool = shm.create_pool(file.as_fd(), bytes, qh, ());
        let buffer = pool.create_buffer(
            0,
            spec.width as i32,
            spec.height as i32,
            spec.stride as i32,
            spec.format,
            qh,
            (),
        );
        Ok(Self {
            spec,
            file,
            pool,
            buffer,
        })
    }
}
impl Drop for Memory {
    fn drop(&mut self) {
        self.buffer.destroy();
        self.pool.destroy();
    }
}

pub struct Grabber {
    conn: Connection,
    queue: EventQueue<State>,
    state: State,
    manager: ZwlrScreencopyManagerV1,
    shm: WlShm,
    global: u32,
    memory: Option<Memory>,
    data: Vec<u8>,
    frame: Option<ZwlrScreencopyFrameV1>,
    copying: bool,
    /// Copy at once instead of waiting for a change.
    whole: bool,
    /// The compositor forgets changes, see `SETTLE`.
    forgetful: bool,
    settled: bool,
    asked: Instant,
    due: Instant,
    /// A picture in `data` that waits for the next copy to be asked for.
    fresh: Option<(Spec, bool, Transform)>,
    failures: u32,
}
impl Grabber {
    /// Fails when the compositor lacks the protocol or the monitor.
    pub fn open(name: &str) -> Result<Self> {
        let conn = Connection::connect_to_env().map_err(err)?;
        let (globals, mut queue) = registry_queue_init::<State>(&conn).map_err(err)?;
        let qh = queue.handle();
        let mut state = State::default();
        for g in globals.contents().clone_list() {
            if g.interface == WlOutput::interface().name {
                let output = globals
                    .registry()
                    .bind(g.name, g.version.min(4), &qh, g.name);
                state.monitors.push(Monitor {
                    global: g.name,
                    output,
                    name: String::new(),
                    transform: Transform::Normal,
                });
            }
        }
        let manager = globals.bind(&qh, 1..=3, ()).map_err(err)?;
        let shm = globals.bind(&qh, 1..=1, ()).map_err(err)?;
        queue.roundtrip(&mut state).map_err(err)?;
        let global = state
            .monitors
            .iter()
            .find(|m| m.name == name)
            .ok_or("monitor")?
            .global;
        let now = Instant::now();
        Ok(Self {
            conn,
            queue,
            state,
            manager,
            shm,
            global,
            memory: None,
            data: Vec::new(),
            frame: None,
            copying: false,
            whole: true,
            forgetful: desktop::current() == Desktop::Hyprland,
            settled: false,
            asked: now,
            due: now,
            fresh: None,
            failures: 0,
        })
    }

    /// Handles what the compositor sent, waiting for it until `until`.
    fn dispatch(&mut self, until: Instant) -> Result<()> {
        if self.queue.dispatch_pending(&mut self.state).map_err(err)? > 0 {
            return Ok(());
        }
        // A full socket is emptied by the next call.
        if let Err(wayland_client::backend::WaylandError::Io(e)) = self.conn.flush()
            && e.kind() != std::io::ErrorKind::WouldBlock
        {
            return Err(err(e));
        }
        let Some(guard) = self.conn.prepare_read() else {
            return Ok(());
        };
        let mut fd = libc::pollfd {
            fd: guard.connection_fd().as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        let wait = until.saturating_duration_since(Instant::now());
        // SAFETY: one valid entry.
        if unsafe { libc::poll(&mut fd, 1, wait.as_millis() as i32 + 1) } > 0 {
            guard.read().map_err(err)?;
        }
        self.queue.dispatch_pending(&mut self.state).map_err(err)?;
        Ok(())
    }

    fn forget(&mut self) {
        if let Some(frame) = self.frame.take() {
            frame.destroy();
        }
        self.copying = false;
    }
    fn ask(&mut self, output: &WlOutput) {
        (self.state.spec, self.state.result) = (None, None);
        (self.state.offered, self.state.y_invert) = (false, false);
        let qh = self.queue.handle();
        self.frame = Some(self.manager.capture_output(1, output, &qh, ()));
        self.asked = Instant::now();
    }
    /// Starts the copy once the compositor has said what it looks like.
    fn copy(&mut self) -> Result<()> {
        let Some(frame) = &self.frame else {
            return Ok(());
        };
        let spec = self.state.spec.ok_or("picture format")?;
        if self.memory.as_ref().is_none_or(|m| m.spec != spec) {
            self.memory = Some(Memory::new(&self.shm, spec, &self.queue.handle())?);
        }
        if let Some(memory) = &self.memory {
            if self.whole || frame.version() < 2 {
                frame.copy(&memory.buffer);
            } else {
                frame.copy_with_damage(&memory.buffer);
            }
            self.copying = true;
        }
        Ok(())
    }
    fn picture(&mut self, from: (Spec, bool, Transform)) -> Result<Option<Vec<u8>>> {
        let (spec, y_invert, transform) = from;
        let img = to_rgb(&spec, &self.data).ok_or("picture format")?;
        jpeg(upright(img, y_invert, transform)).map(Some)
    }

    /// The next frame, or `None` when nothing changed for `wait`.
    pub fn next(&mut self, wait: Duration) -> Result<Option<Vec<u8>>> {
        let until = Instant::now() + wait;
        loop {
            let monitor = self.state.monitors.iter().find(|m| m.global == self.global);
            let (output, transform) = monitor
                .map(|m| (m.output.clone(), m.transform))
                .ok_or("The display was removed")?;
            let now = Instant::now();
            let mut wake = until;
            if self.frame.is_none() {
                if now >= self.due {
                    self.ask(&output);
                } else {
                    wake = until.min(self.due);
                }
            } else if self.copying {
                // A copy that waits for a change leaves time for the picture.
                if let Some(fresh) = self.fresh.take() {
                    self.conn.flush().map_err(err)?;
                    return self.picture(fresh);
                }
            } else if self.state.offered && self.state.result.is_none() {
                self.copy()?;
                continue;
            }
            match self.state.result.take_if(|_| self.frame.is_some()) {
                Some(true) => {
                    self.forget();
                    self.failures = 0;
                    let memory = self.memory.as_ref().ok_or("picture")?;
                    self.data
                        .resize(memory.spec.bytes().unwrap_or(0) as usize, 0);
                    memory.file.read_exact_at(&mut self.data, 0).map_err(err)?;
                    let fresh = (memory.spec, self.state.y_invert, transform);
                    self.settled = std::mem::take(&mut self.whole);
                    if self.forgetful && self.settled {
                        // Ask again first, or a change in between is lost.
                        self.fresh = Some(fresh);
                        continue;
                    }
                    self.due = now + PACE;
                    return self.picture(fresh);
                }
                Some(false) => {
                    // A monitor that changes its size fails one copy.
                    self.forget();
                    self.failures += 1;
                    if self.failures > 20 {
                        return Err("The display cannot be captured".into());
                    }
                    self.whole = true;
                    self.due = now + PACE;
                    continue;
                }
                None => {}
            }
            if self.forgetful && self.copying && !self.whole && !self.settled {
                if now >= self.asked + SETTLE {
                    self.forget();
                    self.whole = true;
                    continue;
                }
                wake = wake.min(self.asked + SETTLE);
            }
            if now >= until {
                return Ok(None);
            }
            self.dispatch(wake)?;
        }
    }
}
impl Drop for Grabber {
    fn drop(&mut self) {
        self.forget();
        let _ = self.conn.flush();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn spec(format: Format, width: u32, height: u32, stride: u32) -> Spec {
        Spec {
            format,
            width,
            height,
            stride,
        }
    }

    #[test]
    fn reads_every_common_format() {
        // One pixel of red 255, green 128 (or close), blue 0.
        for (format, bytes) in [
            (Format::Xrgb8888, &[0, 128, 255, 9][..]),
            (Format::Argb8888, &[0, 128, 255, 9]),
            (Format::Xbgr8888, &[255, 128, 0, 9]),
            (Format::Rgbx8888, &[9, 0, 128, 255]),
            (Format::Bgrx8888, &[9, 255, 128, 0]),
            (Format::Rgb888, &[0, 128, 255]),
            (Format::Bgr888, &[255, 128, 0]),
            (
                Format::Xrgb2101010,
                &(1023u32 << 20 | 514 << 10).to_le_bytes(),
            ),
            (Format::Xbgr2101010, &(514u32 << 10 | 1023).to_le_bytes()),
            (
                Format::Rgbx1010102,
                &(1023u32 << 22 | 514 << 12).to_le_bytes(),
            ),
            (
                Format::Bgra1010102,
                &(514u32 << 12 | 1023 << 2).to_le_bytes(),
            ),
            (Format::Rgb565, &(31u16 << 11 | 32 << 5).to_le_bytes()),
            (Format::Bgr565, &(32u16 << 5 | 31).to_le_bytes()),
        ] {
            let s = spec(format, 1, 1, bytes.len() as u32);
            let p = to_rgb(&s, bytes).unwrap()[(0, 0)].0;
            assert!(
                p[0] == 255 && (128..=130).contains(&p[1]) && p[2] == 0,
                "{format:?} {p:?}"
            );
        }
        assert!(to_rgb(&spec(Format::Nv12, 1, 1, 4), &[0; 4]).is_none());
    }

    #[test]
    fn skips_padding_and_refuses_bad_sizes() {
        let s = spec(Format::Xrgb8888, 1, 2, 8);
        let data = [1, 2, 3, 0, 9, 9, 9, 9, 4, 5, 6, 0, 9, 9, 9, 9];
        let img = to_rgb(&s, &data).unwrap();
        assert_eq!(img.as_raw(), &[3, 2, 1, 6, 5, 4]);
        assert!(to_rgb(&s, &data[..12]).is_none());
        assert!(spec(Format::Xrgb8888, 2, 1, 7).bytes().is_none());
        assert!(spec(Format::Xrgb8888, 0, 1, 8).bytes().is_none());
        assert!(
            spec(Format::Xrgb8888, 1, u32::MAX, u32::MAX)
                .bytes()
                .is_none()
        );
    }

    #[test]
    fn turns_the_picture_upright() {
        // Two pixels side by side: 1, 2.
        let img = || RgbImage::from_fn(2, 1, |x, _| image::Rgb([x as u8 + 1; 3]));
        let look = |y, t| {
            let i = upright(img(), y, t);
            (
                i.dimensions(),
                i.pixels().map(|p| p.0[0]).collect::<Vec<_>>(),
            )
        };
        assert_eq!(look(false, Transform::Normal), ((2, 1), vec![1, 2]));
        assert_eq!(look(true, Transform::Normal), ((2, 1), vec![1, 2]));
        assert_eq!(look(false, Transform::_90), ((1, 2), vec![1, 2]));
        assert_eq!(look(false, Transform::_180), ((2, 1), vec![2, 1]));
        assert_eq!(look(false, Transform::_270), ((1, 2), vec![2, 1]));
        assert_eq!(look(false, Transform::Flipped), ((2, 1), vec![2, 1]));
    }

    #[test]
    fn makes_wide_pictures_smaller() {
        assert_eq!(fit(1280, 720), (1280, 720));
        assert_eq!(fit(1920, 1080), (1440, 810));
        assert_eq!(fit(1080, 1920), (1080, 1920));
        assert_eq!(fit(2560, 1440), (1440, 810));
        let img = image::load_from_memory(&jpeg(RgbImage::new(1920, 1080)).unwrap()).unwrap();
        assert_eq!((img.width(), img.height()), (1440, 810));
    }

    #[test]
    #[ignore = "Compares the first monitor with grim; turn it with wlr-randr --transform first"]
    fn looks_like_a_screenshot() {
        let name = super::super::colour::outputs()[0].name.clone();
        let mut grab = Grabber::open(&name).unwrap();
        let start = Instant::now();
        let ours = loop {
            assert!(start.elapsed() < Duration::from_secs(60));
            if let Some(f) = grab.next(Duration::from_millis(100)).unwrap() {
                break image::load_from_memory(&f).unwrap().to_rgb8();
            }
        };
        let grim = std::process::Command::new("grim")
            .args(["-t", "png", "-o", &name, "-"])
            .output()
            .unwrap();
        let grim = image::load_from_memory(&grim.stdout).unwrap().to_rgb8();
        assert_eq!(fit(grim.width(), grim.height()), ours.dimensions());
        let small = |i: &RgbImage| imageops::thumbnail(i, 16, 16).into_raw();
        let apart = |a: &[u8], b: &[u8]| {
            let sum: u32 = a.iter().zip(b).map(|(a, b)| a.abs_diff(*b) as u32).sum();
            sum as usize / a.len()
        };
        assert!(apart(&small(&ours), &small(&grim)) < 5);
        // The picture must be one that shows a wrong turn.
        let turned = small(&imageops::rotate180(&grim));
        assert!(apart(&small(&ours), &turned) > 10);
    }
}
