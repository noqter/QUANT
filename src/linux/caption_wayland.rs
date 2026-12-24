//! Caption on a layer-shell surface: Hyprland, Sway and other wlroots-style
//! compositors, KDE Plasma and COSMIC. GNOME does not offer it.
//!
//! The surface always fills the whole slot and is see-through where nothing is
//! drawn. It is neither resized nor unmapped, because compositors animate both
//! and a moving caption could slide into the area being read.
use super::{Area, Picture, Screen, Surface};
use quant::engine::{Result, err};
use std::{
    io::Write,
    os::fd::{AsFd, AsRawFd},
};
use wayland_client::{
    Connection, Dispatch, EventQueue, Proxy, QueueHandle, WEnum, delegate_noop,
    globals::{GlobalList, GlobalListContents, registry_queue_init},
    protocol::{
        wl_buffer, wl_compositor, wl_output, wl_region, wl_registry, wl_shm, wl_shm_pool,
        wl_surface,
    },
};
use wayland_protocols::{
    wp::viewporter::client::{wp_viewport::WpViewport, wp_viewporter::WpViewporter},
    xdg::xdg_output::zv1::client::{
        zxdg_output_manager_v1::ZxdgOutputManagerV1,
        zxdg_output_v1::{self, ZxdgOutputV1},
    },
};
use wayland_protocols_wlr::layer_shell::v1::client::{
    zwlr_layer_shell_v1::{self, ZwlrLayerShellV1},
    zwlr_layer_surface_v1::{self, Anchor, KeyboardInteractivity, ZwlrLayerSurfaceV1},
};

#[derive(Default)]
struct Monitor {
    global: u32,
    output: Option<wl_output::WlOutput>,
    logical: Option<ZxdgOutputV1>,
    name: String,
    /// Logical place and size, from xdg-output.
    at: Option<(i32, i32)>,
    size: Option<(i32, i32)>,
    /// What wl_output says, used without xdg-output.
    corner: (i32, i32),
    mode: (i32, i32),
    turned: bool,
    whole: i32,
}

impl Monitor {
    fn screen(&self) -> Option<Screen> {
        let (mut w, mut h) = self.mode;
        if self.turned {
            std::mem::swap(&mut w, &mut h);
        }
        let whole = self.whole.max(1);
        let size = self.size.unwrap_or((w / whole, h / whole));
        if size.0 <= 0 || size.1 <= 0 || w <= 0 {
            return None;
        }
        let at = self.at.unwrap_or(self.corner);
        Some(Screen {
            name: if self.name.is_empty() {
                self.global.to_string()
            } else {
                self.name.clone()
            },
            area: Area {
                x: at.0 as f64,
                y: at.1 as f64,
                w: size.0 as f64,
                h: size.1 as f64,
            },
            // Gives the true fraction, wl_output only knows whole numbers.
            scale: w as f64 / size.0 as f64,
        })
    }
}

#[derive(Default)]
struct State {
    monitors: Vec<Monitor>,
    added: Vec<(u32, u32)>,
    ready: bool,
    closed: bool,
}

struct Shown {
    screen: Screen,
    slot: Area,
    surface: wl_surface::WlSurface,
    layer: ZwlrLayerSurfaceV1,
    view: Option<WpViewport>,
}

impl Drop for Shown {
    fn drop(&mut self) {
        if let Some(view) = &self.view {
            view.destroy();
        }
        self.layer.destroy();
        self.surface.destroy();
    }
}

pub(super) struct Layer {
    connection: Connection,
    queue: EventQueue<State>,
    state: State,
    globals: GlobalList,
    compositor: wl_compositor::WlCompositor,
    shm: wl_shm::WlShm,
    shell: ZwlrLayerShellV1,
    logical: Option<ZxdgOutputManagerV1>,
    viewporter: Option<WpViewporter>,
    shown: Option<Shown>,
}

impl Layer {
    pub(super) fn open() -> Result<Self> {
        Self::on(Connection::connect_to_env().map_err(err)?)
    }

    fn on(connection: Connection) -> Result<Self> {
        let (globals, queue) = registry_queue_init::<State>(&connection).map_err(err)?;
        let qh = queue.handle();
        let mut all = Self {
            shell: globals.bind(&qh, 1..=4, ()).map_err(err)?,
            compositor: globals.bind(&qh, 4..=6, ()).map_err(err)?,
            shm: globals.bind(&qh, 1..=1, ()).map_err(err)?,
            logical: globals.bind(&qh, 1..=3, ()).ok(),
            viewporter: globals.bind(&qh, 1..=1, ()).ok(),
            state: State {
                added: globals.contents().with_list(|list| {
                    list.iter()
                        .filter(|g| g.interface == wl_output::WlOutput::interface().name)
                        .map(|g| (g.name, g.version))
                        .collect()
                }),
                ..Default::default()
            },
            connection,
            queue,
            globals,
            shown: None,
        };
        all.outputs()?;
        Ok(all)
    }

    /// Binds screens that appeared and waits for their details.
    fn outputs(&mut self) -> Result<()> {
        let qh = self.queue.handle();
        if self.state.added.is_empty() {
            return Ok(());
        }
        for (global, version) in std::mem::take(&mut self.state.added) {
            let output: wl_output::WlOutput =
                self.globals
                    .registry()
                    .bind(global, version.min(4), &qh, global);
            self.state.monitors.push(Monitor {
                global,
                logical: self
                    .logical
                    .as_ref()
                    .map(|m| m.get_xdg_output(&output, &qh, global)),
                output: Some(output),
                ..Default::default()
            });
        }
        self.queue.roundtrip(&mut self.state).map_err(err)?;
        Ok(())
    }

    fn map(&mut self, screen: &Screen, slot: Area) -> Result<()> {
        let qh = self.queue.handle();
        let output = self
            .state
            .monitors
            .iter()
            .find(|m| m.screen().is_some_and(|s| s.name == screen.name))
            .and_then(|m| m.output.as_ref())
            .ok_or("Display changed")?;
        let surface = self.compositor.create_surface(&qh, ());
        let layer = self.shell.get_layer_surface(
            &surface,
            Some(output),
            zwlr_layer_shell_v1::Layer::Overlay,
            "quant-captions".into(),
            &qh,
            (),
        );
        layer.set_size(slot.w as u32, slot.h as u32);
        layer.set_anchor(Anchor::Top | Anchor::Left);
        layer.set_margin(
            (slot.y - screen.area.y) as i32,
            0,
            0,
            (slot.x - screen.area.x) as i32,
        );
        // Bars must not push it away from the slot.
        layer.set_exclusive_zone(-1);
        layer.set_keyboard_interactivity(KeyboardInteractivity::None);
        let nothing = self.compositor.create_region(&qh, ());
        surface.set_input_region(Some(&nothing));
        nothing.destroy();
        let view = self
            .viewporter
            .as_ref()
            .map(|v| v.get_viewport(&surface, &qh, ()));
        self.state.ready = false;
        self.state.closed = false;
        surface.commit();
        self.shown = Some(Shown {
            screen: screen.clone(),
            slot,
            surface,
            layer,
            view,
        });
        for _ in 0..20 {
            self.queue.roundtrip(&mut self.state).map_err(err)?;
            if self.state.ready || self.state.closed {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        if !self.state.ready {
            self.shown = None;
            return Err("Layer surface refused".into());
        }
        Ok(())
    }

    /// Draws `picture` at `at`, or nothing, on the mapped surface.
    fn draw(&mut self, content: Option<(Area, &Picture)>) -> Result<()> {
        let Some(shown) = &self.shown else {
            return Ok(());
        };
        let qh = self.queue.handle();
        let scale = shown.screen.scale;
        let (w, h) = (
            (shown.slot.w * scale).round() as usize,
            (shown.slot.h * scale).round() as usize,
        );
        let mut pixels = vec![0u8; w * h * 4];
        if let Some((at, picture)) = content {
            paste(
                &mut pixels,
                (w, h),
                (
                    ((at.x - shown.slot.x) * scale).round() as usize,
                    ((at.y - shown.slot.y) * scale).round() as usize,
                ),
                picture,
            );
        }
        let mut file = tempfile::tempfile().map_err(err)?;
        file.write_all(&pixels).map_err(err)?;
        let pool = self
            .shm
            .create_pool(file.as_fd(), pixels.len() as i32, &qh, ());
        let buffer = pool.create_buffer(
            0,
            w as i32,
            h as i32,
            w as i32 * 4,
            wl_shm::Format::Argb8888,
            &qh,
            (),
        );
        pool.destroy();
        if let Some(view) = &shown.view {
            view.set_destination(shown.slot.w as i32, shown.slot.h as i32);
        } else {
            shown.surface.set_buffer_scale(scale as i32);
        }
        shown.surface.attach(Some(&buffer), 0, 0);
        shown.surface.damage_buffer(0, 0, w as i32, h as i32);
        shown.surface.commit();
        self.connection.flush().map_err(err)
    }
}

/// Copies `picture` into a larger picture, cutting off what doesn't fit.
fn paste(pixels: &mut [u8], (w, h): (usize, usize), (x, y): (usize, usize), picture: &Picture) {
    let width = picture.width as usize;
    let row = width.min(w.saturating_sub(x)) * 4;
    if row == 0 {
        return;
    }
    for (i, from) in picture
        .data
        .chunks_exact(width * 4)
        .take(h.saturating_sub(y))
        .enumerate()
    {
        let start = ((y + i) * w + x) * 4;
        pixels[start..start + row].copy_from_slice(&from[..row]);
    }
}

impl Surface for Layer {
    fn screens(&mut self) -> Result<Vec<Screen>> {
        self.outputs()?;
        let mut all: Vec<_> = self
            .state
            .monitors
            .iter()
            .filter_map(Monitor::screen)
            .collect();
        if self.viewporter.is_none() {
            // Only whole scales can be told to the compositor then.
            for screen in &mut all {
                screen.scale = screen.scale.ceil();
            }
        }
        Ok(all)
    }

    fn show(&mut self, screen: &Screen, slot: Area, at: Area, picture: &Picture) -> Result<()> {
        if self
            .shown
            .as_ref()
            .is_some_and(|s| s.screen != *screen || s.slot != slot)
        {
            self.shown = None;
        }
        if self.shown.is_none() {
            self.map(screen, slot)?;
        }
        self.draw(Some((at, picture)))
    }

    fn hide(&mut self) -> Result<()> {
        self.draw(None)
    }

    fn pump(&mut self) -> Result<()> {
        self.queue.dispatch_pending(&mut self.state).map_err(err)?;
        self.connection.flush().map_err(err)?;
        if let Some(guard) = self.queue.prepare_read() {
            let mut fd = libc::pollfd {
                fd: guard.connection_fd().as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            };
            if unsafe { libc::poll(&mut fd, 1, 0) } > 0 {
                guard.read().map_err(err)?;
            }
        }
        self.queue.dispatch_pending(&mut self.state).map_err(err)?;
        if self.shown.is_some() && self.state.closed {
            return Err("Layer surface closed".into());
        }
        Ok(())
    }
}

impl Drop for Layer {
    fn drop(&mut self) {
        self.shown = None;
        let _ = self.connection.flush();
    }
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
        match event {
            wl_registry::Event::Global {
                name,
                interface,
                version,
            } if interface == wl_output::WlOutput::interface().name => {
                state.added.push((name, version));
            }
            wl_registry::Event::GlobalRemove { name } => {
                state.added.retain(|(global, _)| *global != name);
                state.monitors.retain(|m| {
                    if m.global == name {
                        if let Some(logical) = &m.logical {
                            logical.destroy();
                        }
                        if let Some(output) = m.output.as_ref().filter(|o| o.version() >= 3) {
                            output.release();
                        }
                    }
                    m.global != name
                });
            }
            _ => {}
        }
    }
}

impl Dispatch<wl_output::WlOutput, u32> for State {
    fn event(
        state: &mut Self,
        _: &wl_output::WlOutput,
        event: wl_output::Event,
        global: &u32,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        let Some(monitor) = state.monitors.iter_mut().find(|m| m.global == *global) else {
            return;
        };
        match event {
            wl_output::Event::Geometry {
                x, y, transform, ..
            } => {
                use wl_output::Transform::*;
                monitor.corner = (x, y);
                monitor.turned =
                    matches!(transform, WEnum::Value(_90 | _270 | Flipped90 | Flipped270));
            }
            wl_output::Event::Mode {
                flags: WEnum::Value(flags),
                width,
                height,
                ..
            } if flags.contains(wl_output::Mode::Current) => monitor.mode = (width, height),
            wl_output::Event::Scale { factor } => monitor.whole = factor,
            wl_output::Event::Name { name } => monitor.name = name,
            _ => {}
        }
    }
}

impl Dispatch<ZxdgOutputV1, u32> for State {
    fn event(
        state: &mut Self,
        _: &ZxdgOutputV1,
        event: zxdg_output_v1::Event,
        global: &u32,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        let Some(monitor) = state.monitors.iter_mut().find(|m| m.global == *global) else {
            return;
        };
        match event {
            zxdg_output_v1::Event::LogicalPosition { x, y } => monitor.at = Some((x, y)),
            zxdg_output_v1::Event::LogicalSize { width, height } => {
                monitor.size = Some((width, height));
            }
            _ => {}
        }
    }
}

impl Dispatch<ZwlrLayerSurfaceV1, ()> for State {
    fn event(
        state: &mut Self,
        layer: &ZwlrLayerSurfaceV1,
        event: zwlr_layer_surface_v1::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            zwlr_layer_surface_v1::Event::Configure { serial, .. } => {
                layer.ack_configure(serial);
                state.ready = true;
            }
            zwlr_layer_surface_v1::Event::Closed => state.closed = true,
            _ => {}
        }
    }
}

impl Dispatch<wl_buffer::WlBuffer, ()> for State {
    fn event(
        _: &mut Self,
        buffer: &wl_buffer::WlBuffer,
        event: wl_buffer::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        // Every picture gets its own buffer, so a released one is done.
        if let wl_buffer::Event::Release = event {
            buffer.destroy();
        }
    }
}

delegate_noop!(State: wl_compositor::WlCompositor);
delegate_noop!(State: wl_region::WlRegion);
delegate_noop!(State: wl_shm_pool::WlShmPool);
delegate_noop!(State: ZwlrLayerShellV1);
delegate_noop!(State: ZxdgOutputManagerV1);
delegate_noop!(State: WpViewporter);
delegate_noop!(State: WpViewport);
delegate_noop!(State: ignore wl_shm::WlShm);
delegate_noop!(State: ignore wl_surface::WlSurface);

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::{Child, Command, Stdio};
    use std::time::{Duration, Instant};
    use wayland_client::protocol::{wl_pointer, wl_seat};
    use wayland_protocols_wlr::virtual_pointer::v1::client::{
        zwlr_virtual_pointer_manager_v1::ZwlrVirtualPointerManagerV1,
        zwlr_virtual_pointer_v1::ZwlrVirtualPointerV1,
    };

    #[test]
    fn pasting_cuts_off_what_does_not_fit() {
        let picture = Picture {
            width: 3,
            height: 3,
            data: vec![9; 36],
        };
        let mut pixels = vec![0; 4 * 4 * 4];
        paste(&mut pixels, (4, 4), (2, 2), &picture);
        let filled: Vec<_> = (0..16).filter(|i| pixels[i * 4] == 9).collect();
        assert_eq!(filled, [10, 11, 14, 15]);
        paste(&mut pixels, (4, 4), (9, 9), &picture);
    }

    /// Counts clicks that reach a client's surfaces.
    #[derive(Default)]
    struct Clicks {
        pointer: bool,
        inside: bool,
        count: usize,
    }

    impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for Clicks {
        fn event(
            _: &mut Self,
            _: &wl_registry::WlRegistry,
            _: wl_registry::Event,
            _: &GlobalListContents,
            _: &Connection,
            _: &QueueHandle<Self>,
        ) {
        }
    }

    impl Dispatch<wl_seat::WlSeat, ()> for Clicks {
        fn event(
            state: &mut Self,
            seat: &wl_seat::WlSeat,
            event: wl_seat::Event,
            _: &(),
            _: &Connection,
            qh: &QueueHandle<Self>,
        ) {
            if let wl_seat::Event::Capabilities {
                capabilities: WEnum::Value(all),
            } = event
                && all.contains(wl_seat::Capability::Pointer)
                && !std::mem::replace(&mut state.pointer, true)
            {
                seat.get_pointer(qh, ());
            }
        }
    }

    impl Dispatch<wl_pointer::WlPointer, ()> for Clicks {
        fn event(
            state: &mut Self,
            _: &wl_pointer::WlPointer,
            event: wl_pointer::Event,
            _: &(),
            _: &Connection,
            _: &QueueHandle<Self>,
        ) {
            match event {
                wl_pointer::Event::Enter { .. } => state.inside = true,
                wl_pointer::Event::Leave { .. } => state.inside = false,
                wl_pointer::Event::Button {
                    state: WEnum::Value(wl_pointer::ButtonState::Pressed),
                    ..
                } => state.count += 1,
                _ => {}
            }
        }
    }

    delegate_noop!(Clicks: ZwlrVirtualPointerManagerV1);
    delegate_noop!(Clicks: ZwlrVirtualPointerV1);

    struct Sway(Child, tempfile::TempDir);
    impl Drop for Sway {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }

    /// Draws on a private Sway without any real screen. Skipped where Sway or
    /// grim is missing.
    #[test]
    fn caption_covers_a_fractional_screen_without_taking_input() {
        let has = |name: &str| {
            Command::new(name)
                .arg("-h")
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .is_ok()
        };
        if !has("sway") || !has("grim") {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let config = dir.path().join("config");
        std::fs::write(
            &config,
            "xwayland disable\noutput HEADLESS-1 mode 1500x900 scale 1.5 bg #204060 solid_color\n",
        )
        .unwrap();
        // Paths of sockets must be short, which the default temporary folder is.
        let child = Command::new("sway")
            .arg("--unsupported-gpu")
            .arg("-c")
            .arg(&config)
            .env("XDG_RUNTIME_DIR", dir.path())
            .env("WLR_BACKENDS", "headless")
            .env("WLR_RENDERER", "pixman")
            .env("WLR_LIBINPUT_NO_DEVICES", "1")
            .env_remove("WAYLAND_DISPLAY")
            .env_remove("DISPLAY")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let sway = Sway(child, dir);
        let socket = |wait: Duration| {
            let start = Instant::now();
            loop {
                let found = std::fs::read_dir(sway.1.path())
                    .unwrap()
                    .flatten()
                    .map(|e| e.path())
                    .find(|p| {
                        let name = p.file_name().unwrap().to_string_lossy().into_owned();
                        name.starts_with("wayland-") && !name.ends_with(".lock")
                    });
                if found.is_some() || start.elapsed() > wait {
                    return found;
                }
                std::thread::sleep(Duration::from_millis(50));
            }
        };
        let Some(socket) = socket(Duration::from_secs(10)) else {
            eprintln!("Sway does not start here");
            return;
        };
        let connect = || {
            let stream = std::os::unix::net::UnixStream::connect(&socket).unwrap();
            Layer::on(Connection::from_socket(stream).unwrap()).unwrap()
        };
        let mut layer = connect();
        let start = Instant::now();
        let screen = loop {
            let screens = layer.screens().unwrap();
            if let [screen] = &screens[..]
                && screen.scale == 1.5
            {
                break screen.clone();
            }
            assert!(start.elapsed() < Duration::from_secs(10), "{screens:?}");
            std::thread::sleep(Duration::from_millis(50));
            layer.pump().unwrap();
        };
        assert_eq!((screen.area.w, screen.area.h), (1000., 600.));

        let slot = Area {
            x: 100.,
            y: 400.,
            w: 600.,
            h: 120.,
        };
        let at = Area {
            x: 200.,
            y: 440.,
            w: 300.,
            h: 60.,
        };
        let picture = Picture {
            width: 450,
            height: 90,
            data: [0, 0, 255, 255].repeat(450 * 90),
        };
        let look = |layer: &mut Layer| {
            for _ in 0..10 {
                layer.pump().unwrap();
                std::thread::sleep(Duration::from_millis(30));
            }
            let out = Command::new("grim")
                .arg("-")
                .env("XDG_RUNTIME_DIR", sway.1.path())
                .env("WAYLAND_DISPLAY", socket.file_name().unwrap())
                .output()
                .unwrap();
            image::load_from_memory(&out.stdout).unwrap().to_rgb8()
        };
        let red = |img: &image::RgbImage| -> Option<[u32; 4]> {
            let mut all = img
                .enumerate_pixels()
                .filter(|(_, _, p)| p.0 == [255, 0, 0])
                .map(|(x, y, _)| (x, y));
            let first = all.next()?;
            Some(all.fold([first.0, first.1, first.0, first.1], |r, (x, y)| {
                [r[0].min(x), r[1].min(y), r[2].max(x), r[3].max(y)]
            }))
        };
        // Another program below, that does take clicks.
        let mut below = connect();
        let dark = Picture {
            width: 1500,
            height: 900,
            data: [60, 60, 60, 255].repeat(1500 * 900),
        };
        below.map(&screen, screen.area).unwrap();
        let shown = below.shown.as_ref().unwrap();
        shown.surface.set_input_region(None);
        shown.layer.set_layer(zwlr_layer_shell_v1::Layer::Top);
        below.draw(Some((screen.area, &dark))).unwrap();
        let (globals, mut events) = registry_queue_init::<Clicks>(&below.connection).unwrap();
        let qh = events.handle();
        let seat: wl_seat::WlSeat = globals.bind(&qh, 1..=1, ()).unwrap();
        let mouse: ZwlrVirtualPointerManagerV1 = globals.bind(&qh, 1..=1, ()).unwrap();
        let mouse = mouse.create_virtual_pointer(Some(&seat), &qh, ());
        let mut clicks = Clicks::default();
        let mut click = |x: u32, y: u32| {
            for _ in 0..5 {
                events.roundtrip(&mut clicks).unwrap();
                std::thread::sleep(Duration::from_millis(20));
            }
            mouse.motion_absolute(0, x, y, 1000, 600);
            mouse.frame();
            for pressed in [
                wl_pointer::ButtonState::Pressed,
                wl_pointer::ButtonState::Released,
            ] {
                mouse.button(0, 0x110, pressed);
                mouse.frame();
            }
            for _ in 0..5 {
                events.roundtrip(&mut clicks).unwrap();
                std::thread::sleep(Duration::from_millis(20));
            }
            (clicks.inside, clicks.count)
        };
        assert_eq!(click(20, 20), (true, 1));
        layer.show(&screen, slot, at, &picture).unwrap();
        // Sharp and in place: every pixel of the picture is one of the screen.
        assert_eq!(red(&look(&mut layer)), Some([300, 660, 749, 749]));
        // On the picture, and on the empty rest of the slot.
        assert_eq!(click(350, 470), (true, 2));
        assert_eq!(click(110, 410), (true, 3));
        layer.hide().unwrap();
        assert_eq!(red(&look(&mut layer)), None);
        layer.show(&screen, slot, at, &picture).unwrap();
        assert!(red(&look(&mut layer)).is_some());
        let seen = layer.connection.clone();
        drop(layer);
        seen.roundtrip().unwrap();
        // A second caption works after the first one is gone.
        let mut layer = connect();
        assert_eq!(red(&look(&mut layer)), None);
        drop(sway);
        assert!((0..50).any(|_| {
            std::thread::sleep(Duration::from_millis(20));
            layer.pump().is_err()
        }));
    }
}
