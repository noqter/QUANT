//! Caption window for X11, and for GNOME on Wayland through XWayland because
//! GNOME offers no layer-shell.
//!
//! The window is override-redirect, so no window manager places, focuses or
//! stacks it. With a compositor it is a see-through ARGB window. Without one it
//! is opaque and the SHAPE extension cuts the transparent corners away.
use super::{Area, Picture, Screen, Surface};
use quant::engine::{Result, err};
use std::time::{Duration, Instant};
use x11rb::{
    NONE,
    connection::{Connection as _, RequestConnection as _},
    properties::WmHints,
    protocol::{
        Event,
        randr::ConnectionExt as _,
        shape::{self, ConnectionExt as _},
        xproto::*,
    },
    rust_connection::RustConnection,
    wrapper::ConnectionExt as _,
};

x11rb::atom_manager! {
    Atoms: AtomsCookie {
        _NET_WM_NAME,
        UTF8_STRING,
        _NET_WM_WINDOW_TYPE,
        _NET_WM_WINDOW_TYPE_NOTIFICATION,
        _NET_WM_STATE,
        _NET_WM_STATE_ABOVE,
        _NET_WM_STATE_SKIP_TASKBAR,
        _NET_WM_STATE_SKIP_PAGER,
        _NET_WM_BYPASS_COMPOSITOR,
    }
}

/// Shown behind see-through parts when nothing blends the window for us.
const DARK: [u8; 3] = [25, 21, 16];
/// Also how often the window may raise itself: two programs that both insist on
/// being on top must not fight at full speed.
const CHECK: Duration = Duration::from_millis(500);

/// How pixels are laid out in a visual the window can use.
#[derive(Clone, Copy, Debug)]
struct Look {
    visual: Visualid,
    depth: u8,
    /// Bytes per pixel, and the byte count every row is padded to.
    bytes: usize,
    pad: usize,
    big_endian: bool,
    /// Blue, green, red, alpha. The alpha mask is 0 for an opaque window.
    masks: [u32; 4],
}

impl Look {
    fn stride(&self, width: usize) -> usize {
        (width * self.bytes).next_multiple_of(self.pad)
    }

    fn convert(&self, picture: &Picture) -> Vec<u8> {
        let width = picture.width as usize;
        let straight = self.bytes == 4
            && !self.big_endian
            && self.masks == [0xff, 0xff00, 0xff_0000, 0xff00_0000];
        if straight {
            return picture.data.clone();
        }
        let stride = self.stride(width);
        let mut out = vec![0; stride * picture.height as usize];
        for (from, to) in picture
            .data
            .chunks_exact(width * 4)
            .zip(out.chunks_exact_mut(stride))
        {
            for (p, to) in from.chunks_exact(4).zip(to.chunks_exact_mut(self.bytes)) {
                let mut colour = [p[0], p[1], p[2], p[3]];
                if self.masks[3] == 0 {
                    for (c, dark) in colour.iter_mut().zip(DARK) {
                        let behind = dark as u32 * (255 - p[3] as u32) / 255;
                        *c = (*c as u32 + behind).min(255) as u8;
                    }
                }
                let value = colour
                    .iter()
                    .zip(self.masks)
                    .fold(0, |all, (c, mask)| all | channel(*c, mask));
                if self.big_endian {
                    to.copy_from_slice(&value.to_be_bytes()[4 - self.bytes..]);
                } else {
                    to.copy_from_slice(&value.to_le_bytes()[..self.bytes]);
                }
            }
        }
        out
    }
}

/// Stretches or squeezes an 8-bit channel into the bits of `mask`.
fn channel(value: u8, mask: u32) -> u32 {
    if mask == 0 {
        return 0;
    }
    let shift = mask.trailing_zeros();
    let max = (mask >> shift) as u64;
    (((value as u64 * max + 127) / 255) as u32) << shift
}

/// Rows of rectangles covering every pixel that isn't fully transparent.
fn solid(picture: &Picture) -> Vec<Rectangle> {
    let mut all: Vec<Rectangle> = Vec::new();
    // Most rows match the one above, which then only grows taller.
    let mut above = 0;
    for (y, row) in picture
        .data
        .chunks_exact(picture.width as usize * 4)
        .enumerate()
    {
        let start = all.len();
        let mut x = 0;
        for run in row
            .chunks_exact(4)
            .collect::<Vec<_>>()
            .chunk_by(|a, b| (a[3] == 0) == (b[3] == 0))
        {
            if run[0][3] != 0 {
                all.push(Rectangle {
                    x,
                    y: y as i16,
                    width: run.len() as u16,
                    height: 1,
                });
            }
            x += run.len() as i16;
        }
        let same = start - above == all.len() - start
            && all[above..start].iter().zip(&all[start..]).all(|(a, b)| {
                a.x == b.x && a.width == b.width && a.y as i32 + a.height as i32 == y as i32
            });
        if same {
            all.truncate(start);
            all[above..].iter_mut().for_each(|r| r.height += 1);
        } else {
            above = start;
        }
    }
    all
}

struct Live {
    id: u32,
    colormap: Colormap,
    see_through: bool,
    mapped: bool,
}

pub(super) struct Window {
    conn: RustConnection,
    root: u32,
    atoms: Atoms,
    /// Selection a compositing manager owns while it runs.
    compositor: Atom,
    xwayland: bool,
    monitors: bool,
    argb: Option<Look>,
    opaque: Look,
    live: Option<Live>,
    /// Kept to skip repeated work and to redraw in a new window.
    shown: Option<(Rectangle, Picture)>,
    /// Something moved in the window stack since the last check.
    restacked: bool,
    checked: Instant,
}

impl Window {
    pub(super) fn open() -> Result<Self> {
        Self::connect(None)
    }

    fn connect(display: Option<&str>) -> Result<Self> {
        let (conn, number) = x11rb::connect(display).map_err(err)?;
        let screen = &conn.setup().roots[number];
        let root = screen.root;
        let looks = looks(conn.setup(), screen);
        let argb = looks
            .iter()
            .copied()
            .find(|l| l.depth == 32 && l.masks[3] != 0);
        let mut opaque = looks
            .iter()
            .copied()
            .find(|l| l.visual == screen.root_visual)
            // A palette screen may still offer a visual with direct colours.
            .or_else(|| looks.iter().copied().find(|l| l.depth != 32))
            .or(argb)
            .ok_or("This X server has no true-colour mode")?;
        opaque.masks[3] = 0;

        if conn
            .extension_information(shape::X11_EXTENSION_NAME)
            .map_err(err)?
            .is_none()
        {
            return Err("This X server has no SHAPE extension".into());
        }
        let version = conn
            .shape_query_version()
            .map_err(err)?
            .reply()
            .map_err(err)?;
        // Without 1.1 the window would swallow clicks.
        if (version.major_version, version.minor_version) < (1, 1) {
            return Err("This X server's SHAPE extension is too old".into());
        }
        let monitors = conn
            .extension_information(x11rb::protocol::randr::X11_EXTENSION_NAME)
            .map_err(err)?
            .is_some()
            && conn
                .randr_query_version(1, 5)
                .map_err(err)?
                .reply()
                .is_ok_and(|v| (v.major_version, v.minor_version) >= (1, 5));
        let xwayland = is_xwayland(&conn, root, monitors)?;
        let atoms = Atoms::new(&conn).map_err(err)?.reply().map_err(err)?;
        let compositor = conn
            .intern_atom(false, format!("_NET_WM_CM_S{number}").as_bytes())
            .map_err(err)?
            .reply()
            .map_err(err)?
            .atom;
        // VisibilityNotify stays silent once a compositor redirects windows, so
        // watch the root's children instead: that works either way.
        conn.change_window_attributes(
            root,
            &ChangeWindowAttributesAux::new().event_mask(EventMask::SUBSTRUCTURE_NOTIFY),
        )
        .map_err(err)?
        .check()
        .map_err(err)?;
        Ok(Self {
            conn,
            root,
            atoms,
            compositor,
            xwayland,
            monitors,
            argb,
            opaque,
            live: None,
            shown: None,
            restacked: false,
            checked: Instant::now(),
        })
    }

    /// Whether something will blend a see-through window over the others.
    /// A Wayland compositor always does, without announcing itself on X11.
    fn blended(&self) -> Result<bool> {
        if self.argb.is_none() {
            return Ok(false);
        }
        if self.xwayland {
            return Ok(true);
        }
        let owner = self
            .conn
            .get_selection_owner(self.compositor)
            .map_err(err)?
            .reply()
            .map_err(err)?
            .owner;
        Ok(owner != NONE)
    }

    fn look(&self, see_through: bool) -> Look {
        match self.argb {
            Some(argb) if see_through => argb,
            _ => self.opaque,
        }
    }

    fn create(&self, see_through: bool) -> Result<Live> {
        let conn = &self.conn;
        let look = self.look(see_through);
        let colormap = conn.generate_id().map_err(err)?;
        conn.create_colormap(ColormapAlloc::NONE, colormap, self.root, look.visual)
            .map_err(err)?;
        let id = conn.generate_id().map_err(err)?;
        let made = conn
            .create_window(
                look.depth,
                id,
                self.root,
                0,
                0,
                1,
                1,
                0,
                WindowClass::INPUT_OUTPUT,
                look.visual,
                // The border colour is required when the depth isn't the root's.
                &CreateWindowAux::new()
                    .override_redirect(1)
                    .border_pixel(0)
                    .colormap(colormap),
            )
            .map_err(err)?;
        let a = &self.atoms;
        // An empty input region lets every click through.
        let clicks = conn
            .shape_rectangles(
                shape::SO::SET,
                shape::SK::INPUT,
                ClipOrdering::UNSORTED,
                id,
                0,
                0,
                &[],
            )
            .map_err(err)?;
        let set = PropMode::REPLACE;
        let title = b"QUANT captions";
        conn.change_property8(set, id, AtomEnum::WM_NAME, AtomEnum::STRING, title)
            .map_err(err)?;
        conn.change_property8(set, id, a._NET_WM_NAME, a.UTF8_STRING, title)
            .map_err(err)?;
        conn.change_property8(
            set,
            id,
            AtomEnum::WM_CLASS,
            AtomEnum::STRING,
            b"quant-caption\0QUANT\0",
        )
        .map_err(err)?;
        let kind = [a._NET_WM_WINDOW_TYPE_NOTIFICATION];
        conn.change_property32(set, id, a._NET_WM_WINDOW_TYPE, AtomEnum::ATOM, &kind)
            .map_err(err)?;
        let state = [
            a._NET_WM_STATE_ABOVE,
            a._NET_WM_STATE_SKIP_TASKBAR,
            a._NET_WM_STATE_SKIP_PAGER,
        ];
        conn.change_property32(set, id, a._NET_WM_STATE, AtomEnum::ATOM, &state)
            .map_err(err)?;
        // 2 asks the compositor to keep running over fullscreen programs, which
        // would otherwise go straight to the screen without the caption.
        let bypass = a._NET_WM_BYPASS_COMPOSITOR;
        conn.change_property32(set, id, bypass, AtomEnum::CARDINAL, &[2])
            .map_err(err)?;
        let hints = WmHints {
            input: Some(false),
            ..WmHints::new()
        };
        hints.set(conn, id).map_err(err)?;
        made.check().map_err(err)?;
        clicks.check().map_err(err)?;
        Ok(Live {
            id,
            colormap,
            see_through,
            mapped: false,
        })
    }

    fn destroy(&self, live: &Live) -> Result<()> {
        self.conn.destroy_window(live.id).map_err(err)?;
        self.conn.free_colormap(live.colormap).map_err(err)?;
        self.conn.flush().map_err(err)
    }

    /// Puts the picture on screen, in a new window when a compositor came or
    /// went. The old window goes last so the caption never disappears.
    fn present(&mut self, place: Rectangle, picture: &Picture) -> Result<()> {
        let blended = self.blended()?;
        let mut old = None;
        if self.live.as_ref().is_none_or(|l| l.see_through != blended) {
            let new = self.create(blended)?;
            old = self.live.replace(new);
        }
        let drawn = self.draw(place, picture);
        if let Some(old) = old {
            self.destroy(&old)?;
        }
        drawn
    }

    fn draw(&mut self, place: Rectangle, picture: &Picture) -> Result<()> {
        let conn = &self.conn;
        let Some(live) = &self.live else {
            return Ok(());
        };
        let look = self.look(live.see_through);
        let id = live.id;

        let pixmap = conn.generate_id().map_err(err)?;
        let gc = conn.generate_id().map_err(err)?;
        conn.create_pixmap(look.depth, pixmap, id, place.width, place.height)
            .map_err(err)?
            .check()
            .map_err(err)?;
        let stride = look.stride(place.width as usize);
        // PutImage has a 24-byte header, 28 with a long request.
        let rows = ((conn.maximum_request_bytes() - 28) / stride).max(1);
        let paint = || -> Result<()> {
            conn.create_gc(gc, pixmap, &CreateGCAux::new())
                .map_err(err)?;
            let mut last = None;
            for (i, part) in look.convert(picture).chunks(rows * stride).enumerate() {
                last = Some(
                    conn.put_image(
                        ImageFormat::Z_PIXMAP,
                        pixmap,
                        gc,
                        place.width,
                        (part.len() / stride) as u16,
                        0,
                        (i * rows) as i16,
                        0,
                        look.depth,
                        part,
                    )
                    .map_err(err)?,
                );
            }
            if let Some(last) = last {
                last.check().map_err(err)?;
            }
            conn.free_gc(gc).map_err(err)?;
            Ok(())
        };
        if let Err(e) = paint() {
            let _ = conn.free_pixmap(pixmap);
            return Err(e);
        }

        // From here nothing waits for the server, so the picture, its place and
        // its outline change together. As the background, the picture also comes
        // back by itself whenever the server has to repaint the window.
        let mut sent = Vec::new();
        if !live.see_through {
            let most = (conn.maximum_request_bytes() - 20) / 8;
            let outline = solid(picture);
            let mut how = shape::SO::SET;
            for part in outline
                .chunks(most)
                .chain(outline.is_empty().then_some(&[][..]))
            {
                sent.push(
                    conn.shape_rectangles(
                        how,
                        shape::SK::BOUNDING,
                        ClipOrdering::YX_BANDED,
                        id,
                        0,
                        0,
                        part,
                    )
                    .map_err(err)?,
                );
                how = shape::SO::UNION;
            }
        }
        let background = ChangeWindowAttributesAux::new().background_pixmap(pixmap);
        sent.push(
            conn.change_window_attributes(id, &background)
                .map_err(err)?,
        );
        let mut geometry = ConfigureWindowAux::new()
            .x(place.x as i32)
            .y(place.y as i32)
            .width(place.width as u32)
            .height(place.height as u32);
        if !live.mapped {
            geometry = geometry.stack_mode(StackMode::ABOVE);
        }
        sent.push(conn.configure_window(id, &geometry).map_err(err)?);
        if live.mapped {
            sent.push(conn.clear_area(false, id, 0, 0, 0, 0).map_err(err)?);
        } else {
            sent.push(conn.map_window(id).map_err(err)?);
        }
        sent.push(conn.free_pixmap(pixmap).map_err(err)?);
        conn.flush().map_err(err)?;
        for request in sent {
            request.check().map_err(err)?;
        }
        if let Some(live) = &mut self.live {
            live.mapped = true;
        }
        Ok(())
    }

    /// Whether a visible window above ours overlaps `place`.
    fn covered(&self, place: Rectangle, screens: &[Screen]) -> Result<bool> {
        let conn = &self.conn;
        let Some(live) = &self.live else {
            return Ok(false);
        };
        let tree = conn
            .query_tree(self.root)
            .map_err(err)?
            .reply()
            .map_err(err)?;
        let above = tree.children.iter().rev().take_while(|w| **w != live.id);
        let mut asked = Vec::new();
        for w in above {
            asked.push((
                conn.get_window_attributes(*w).map_err(err)?,
                conn.get_geometry(*w).map_err(err)?,
            ));
        }
        let mut covered = false;
        for (look, geometry) in asked {
            // Windows may close while we ask about them.
            let (Ok(look), Ok(g)) = (look.reply(), geometry.reply()) else {
                continue;
            };
            let border = g.border_width as i32 * 2;
            let overlap = |a: i16, a_len: u16, b: i16, b_len: i32| {
                (a as i32) < b as i32 + b_len && (b as i32) < a as i32 + a_len as i32
            };
            if look.map_state == MapState::VIEWABLE
                && look.class == WindowClass::INPUT_OUTPUT
                && overlap(place.x, place.width, g.x, g.width as i32 + border)
                && overlap(place.y, place.height, g.y, g.height as i32 + border)
            {
                // Screen lockers look like this. A caption has no business on
                // top of one, and lockers would fight back.
                let whole = Area {
                    x: g.x as f64,
                    y: g.y as f64,
                    w: g.width as f64,
                    h: g.height as f64,
                };
                if look.override_redirect
                    && screens
                        .iter()
                        .any(|s| whole.overlap(&s.area) >= s.area.w * s.area.h)
                {
                    return Ok(false);
                }
                covered = true;
            }
        }
        Ok(covered)
    }
}

impl Surface for Window {
    fn screens(&mut self) -> Result<Vec<Screen>> {
        let mut screens = Vec::new();
        if self.monitors {
            let found = self
                .conn
                .randr_get_monitors(self.root, true)
                .map_err(err)?
                .reply()
                .map_err(err)?;
            for m in found.monitors {
                if m.width == 0 || m.height == 0 {
                    continue;
                }
                let name = self
                    .conn
                    .get_atom_name(m.name)
                    .map_err(err)?
                    .reply()
                    .map_err(err)?
                    .name;
                screens.push(Screen {
                    name: String::from_utf8_lossy(&name).into_owned(),
                    area: Area {
                        x: m.x as f64,
                        y: m.y as f64,
                        w: m.width as f64,
                        h: m.height as f64,
                    },
                    scale: 1.0,
                });
            }
        }
        if screens.is_empty() {
            // The size from connecting goes stale when the screen is resized.
            let root = self
                .conn
                .get_geometry(self.root)
                .map_err(err)?
                .reply()
                .map_err(err)?;
            screens.push(Screen {
                name: "X11".into(),
                area: Area {
                    x: 0.0,
                    y: 0.0,
                    w: root.width as f64,
                    h: root.height as f64,
                },
                scale: 1.0,
            });
        }
        Ok(screens)
    }

    fn show(&mut self, _screen: &Screen, _slot: Area, at: Area, picture: &Picture) -> Result<()> {
        let (width, height) = (picture.width as usize, picture.height as usize);
        if width == 0 || height == 0 {
            return self.hide();
        }
        let most = i16::MAX as usize;
        if width > most || height > most || picture.data.len() != width * height * 4 {
            return Err(format!(
                "Caption picture has a wrong size: {width}x{height}"
            ));
        }
        // Casting a float stops at the type's limits.
        let place = Rectangle {
            x: at.x.round() as i16,
            y: at.y.round() as i16,
            width: width as u16,
            height: height as u16,
        };
        if self
            .shown
            .as_ref()
            .is_some_and(|(p, old)| (p.x, p.y) == (place.x, place.y) && old == picture)
        {
            return Ok(());
        }
        // Forget the old one first, so a failure is tried again next time.
        self.shown = None;
        self.present(place, picture)?;
        self.shown = Some((place, picture.clone()));
        Ok(())
    }

    fn hide(&mut self) -> Result<()> {
        self.shown = None;
        if let Some(live) = self.live.as_mut().filter(|l| l.mapped) {
            live.mapped = false;
            self.conn.unmap_window(live.id).map_err(err)?;
            self.conn.flush().map_err(err)?;
        }
        Ok(())
    }

    fn pump(&mut self) -> Result<()> {
        let ours = self.live.as_ref().map_or(NONE, |l| l.id);
        while let Some(event) = self.conn.poll_for_event().map_err(err)? {
            self.restacked |= match event {
                Event::ConfigureNotify(e) => e.window != ours,
                Event::MapNotify(e) => e.window != ours,
                Event::CirculateNotify(_)
                | Event::ReparentNotify(_)
                | Event::UnmapNotify(_)
                | Event::DestroyNotify(_) => true,
                _ => false,
            };
        }
        if self.checked.elapsed() < CHECK || self.shown.is_none() {
            return Ok(());
        }
        let screens = if self.restacked {
            self.screens()?
        } else {
            Vec::new()
        };
        let (Some((place, picture)), Some(live)) = (self.shown.take(), &self.live) else {
            return Ok(());
        };
        self.checked = Instant::now();
        if live.see_through != self.blended()? {
            self.present(place, &picture)?;
        } else if std::mem::take(&mut self.restacked) && self.covered(place, &screens)? {
            let top = ConfigureWindowAux::new().stack_mode(StackMode::ABOVE);
            self.conn.configure_window(ours, &top).map_err(err)?;
            self.conn.flush().map_err(err)?;
        }
        self.shown = Some((place, picture));
        Ok(())
    }
}

impl Drop for Window {
    fn drop(&mut self) {
        if let Some(live) = self.live.take() {
            let _ = self.destroy(&live);
        }
    }
}

/// Every true-colour visual of the screen that pictures can be sent to.
fn looks(setup: &Setup, screen: &x11rb::protocol::xproto::Screen) -> Vec<Look> {
    let mut all = Vec::new();
    for depth in &screen.allowed_depths {
        let Some(format) = setup
            .pixmap_formats
            .iter()
            .find(|f| f.depth == depth.depth && matches!(f.bits_per_pixel, 8 | 16 | 24 | 32))
        else {
            continue;
        };
        for v in &depth.visuals {
            if v.class != VisualClass::TRUE_COLOR {
                continue;
            }
            let colours = v.red_mask | v.green_mask | v.blue_mask;
            all.push(Look {
                visual: v.visual_id,
                depth: depth.depth,
                bytes: format.bits_per_pixel as usize / 8,
                pad: (format.scanline_pad as usize / 8).max(1),
                big_endian: setup.image_byte_order == ImageOrder::MSB_FIRST,
                masks: [
                    v.blue_mask,
                    v.green_mask,
                    v.red_mask,
                    if depth.depth == 32 { !colours } else { 0 },
                ],
            });
        }
    }
    all
}

/// XWayland names itself through an extension since 23.1 and through its
/// output names before that.
fn is_xwayland(conn: &RustConnection, root: u32, monitors: bool) -> Result<bool> {
    let extension = conn
        .query_extension(b"XWAYLAND")
        .map_err(err)?
        .reply()
        .map_err(err)?;
    if extension.present || !monitors {
        return Ok(extension.present);
    }
    let Ok(outputs) = conn
        .randr_get_screen_resources_current(root)
        .map_err(err)?
        .reply()
    else {
        return Ok(false);
    };
    for id in outputs.outputs {
        let info = conn
            .randr_get_output_info(id, outputs.config_timestamp)
            .map_err(err)?
            .reply();
        if info.is_ok_and(|i| i.name.starts_with(b"XWAYLAND")) {
            return Ok(true);
        }
    }
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        io::{BufRead, BufReader},
        process::{Child, Command, Stdio},
    };

    /// A private X server, stopped with the test.
    struct Server {
        process: Child,
        display: String,
    }
    impl Server {
        /// `None` when Xvfb isn't installed.
        fn start(screen: &str) -> Option<Self> {
            let mut process = Command::new("Xvfb")
                .args([
                    "-displayfd",
                    "1",
                    "-nolisten",
                    "tcp",
                    "-screen",
                    "0",
                    screen,
                ])
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()
                .ok()?;
            let mut number = String::new();
            BufReader::new(process.stdout.take()?)
                .read_line(&mut number)
                .unwrap();
            Some(Self {
                process,
                display: format!(":{}", number.trim()),
            })
        }
        fn window(&self) -> Window {
            Window::connect(Some(&self.display)).unwrap()
        }
        fn client(&self) -> Client {
            let (conn, number) = x11rb::connect(Some(&self.display)).unwrap();
            let root = conn.setup().roots[number].root;
            Client { conn, root }
        }
    }
    impl Drop for Server {
        fn drop(&mut self) {
            let _ = self.process.kill();
            let _ = self.process.wait();
        }
    }

    /// Some other program on the same server.
    struct Client {
        conn: RustConnection,
        root: u32,
    }
    impl Client {
        fn window(&self, x: i16, y: i16, width: u16, height: u16, colour: u32) -> u32 {
            let id = self.conn.generate_id().unwrap();
            let look = CreateWindowAux::new()
                .override_redirect(1)
                .background_pixel(colour)
                .event_mask(EventMask::BUTTON_PRESS);
            self.conn
                .create_window(
                    x11rb::COPY_DEPTH_FROM_PARENT,
                    id,
                    self.root,
                    x,
                    y,
                    width,
                    height,
                    0,
                    WindowClass::INPUT_OUTPUT,
                    x11rb::COPY_FROM_PARENT,
                    &look,
                )
                .unwrap();
            self.conn.map_window(id).unwrap().check().unwrap();
            id
        }
        fn raise(&self, id: u32) {
            let top = ConfigureWindowAux::new().stack_mode(StackMode::ABOVE);
            self.conn
                .configure_window(id, &top)
                .unwrap()
                .check()
                .unwrap();
        }
        fn raw(&self, x: i16, y: i16) -> u32 {
            let all = !0;
            let image = self
                .conn
                .get_image(ImageFormat::Z_PIXMAP, self.root, x, y, 1, 1, all)
                .unwrap()
                .reply()
                .unwrap();
            let d = &image.data;
            if image.depth == 16 {
                return u16::from_le_bytes([d[0], d[1]]) as u32;
            }
            u32::from_le_bytes([d[0], d[1], d[2], 0])
        }
        fn top(&self) -> u32 {
            let tree = self.conn.query_tree(self.root).unwrap().reply().unwrap();
            *tree.children.last().unwrap()
        }
    }

    const WHERE: Screen = Screen {
        name: String::new(),
        area: AREA,
        scale: 1.0,
    };
    const AREA: Area = Area {
        x: 0.0,
        y: 0.0,
        w: 800.0,
        h: 600.0,
    };

    fn at(x: f64, y: f64) -> Area {
        Area {
            x,
            y,
            w: 0.0,
            h: 0.0,
        }
    }

    /// One colour, with see-through 4 pixel squares in the corners.
    fn picture(width: u32, height: u32, bgra: [u8; 4]) -> Picture {
        let edge = |v: u32, len: u32| v < 4 || v >= len - 4;
        let data = (0..width * height)
            .flat_map(|i| {
                let corner = edge(i % width, width) && edge(i / width, height);
                if corner { [0; 4] } else { bgra }
            })
            .collect();
        Picture {
            width,
            height,
            data,
        }
    }

    fn show(w: &mut Window, x: f64, y: f64, p: &Picture) {
        w.show(&WHERE, AREA, at(x, y), p).unwrap();
    }

    fn pump_until(w: &mut Window, what: &str, done: impl Fn(&Window) -> bool) {
        let start = Instant::now();
        while !done(w) {
            assert!(start.elapsed() < Duration::from_secs(5), "{what}");
            w.pump().unwrap();
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    const RED: [u8; 4] = [0, 0, 255, 255];
    const GREEN: u32 = 0x00ff00;

    #[test]
    fn picture_is_drawn_in_place_and_hidden() {
        let Some(server) = Server::start("800x600x24") else {
            return;
        };
        let (mut w, other) = (server.window(), server.client());
        let under = other.window(0, 0, 800, 600, GREEN);
        show(&mut w, 100.0, 50.0, &picture(200, 40, RED));
        for (x, y, colour) in [
            (100, 60, 0xff0000),
            (299, 60, 0xff0000),
            (200, 50, 0xff0000),
            (200, 89, 0xff0000),
            // Outside, and the corners that are cut away.
            (99, 60, GREEN),
            (300, 60, GREEN),
            (200, 49, GREEN),
            (200, 90, GREEN),
            (100, 50, GREEN),
            (299, 89, GREEN),
        ] {
            assert_eq!(other.raw(x, y), colour, "{x},{y}");
        }

        // Half see-through red over the caption's own dark colour.
        show(&mut w, 300.0, 200.0, &picture(400, 80, [0, 0, 128, 128]));
        assert_eq!(other.raw(310, 210), 0x870a0c);
        assert_eq!(other.raw(699, 240), 0x870a0c);
        assert_eq!(other.raw(200, 60), GREEN);

        // Repainted by the server after something covered it.
        other.raise(under);
        assert_eq!(other.raw(310, 210), GREEN);
        other.conn.unmap_window(under).unwrap().check().unwrap();
        assert_eq!(other.raw(310, 210), 0x870a0c);
        other.conn.map_window(under).unwrap().check().unwrap();

        w.hide().unwrap();
        w.conn.sync().unwrap();
        assert_eq!(other.raw(310, 210), GREEN);
        show(&mut w, 300.0, 200.0, &picture(400, 80, RED));
        assert_eq!(other.raw(310, 210), 0xff0000);
        drop(w);
        other.conn.sync().unwrap();
        wait_until(|| other.raw(310, 210) == GREEN);
    }

    fn wait_until(done: impl Fn() -> bool) {
        let start = Instant::now();
        while !done() {
            assert!(start.elapsed() < Duration::from_secs(5));
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    #[test]
    fn same_caption_twice_sends_nothing() {
        let Some(server) = Server::start("800x600x24") else {
            return;
        };
        let mut w = server.window();
        let p = picture(200, 40, RED);
        show(&mut w, 10.0, 10.0, &p);
        let next = |w: &Window| w.conn.get_input_focus().unwrap().sequence_number();
        let before = next(&w);
        show(&mut w, 10.0, 10.0, &p);
        assert_eq!(next(&w), before + 1);
        show(&mut w, 11.0, 10.0, &p);
        assert!(next(&w) > before + 2);
    }

    #[test]
    fn clicks_go_through() {
        let Some(server) = Server::start("800x600x24") else {
            return;
        };
        let (mut w, other) = (server.window(), server.client());
        let under = other.window(0, 0, 800, 600, GREEN);
        let focus = |c: &Client| c.conn.get_input_focus().unwrap().reply().unwrap().focus;
        let focused = focus(&other);
        show(&mut w, 100.0, 50.0, &picture(200, 40, RED));
        let id = w.live.as_ref().unwrap().id;
        assert_eq!(other.top(), id);
        assert_eq!(focus(&other), focused);
        let look = other
            .conn
            .get_window_attributes(id)
            .unwrap()
            .reply()
            .unwrap();
        assert!(look.override_redirect);

        other
            .conn
            .warp_pointer(NONE, other.root, 0, 0, 0, 0, 200, 70)
            .unwrap();
        let pointer = other.conn.query_pointer(other.root).unwrap();
        let pointer = pointer.reply().unwrap();
        assert_eq!((pointer.root_x, pointer.root_y), (200, 70));
        assert_eq!(pointer.child, under);

        let clicked = Command::new("xdotool")
            .env("DISPLAY", &server.display)
            .args(["click", "1"])
            .status();
        if clicked.is_ok_and(|s| s.success()) {
            other.conn.sync().unwrap();
            let Some(Event::ButtonPress(e)) = other.conn.poll_for_event().unwrap() else {
                panic!("no click arrived");
            };
            assert_eq!((e.event, e.root_x, e.root_y), (under, 200, 70));
        }
    }

    #[test]
    fn comes_back_on_top_without_fighting() {
        let Some(server) = Server::start("800x600x24") else {
            return;
        };
        let (mut w, other) = (server.window(), server.client());
        show(&mut w, 100.0, 50.0, &picture(200, 40, RED));
        let cover = other.window(0, 0, 799, 600, GREEN);
        assert_eq!(other.raw(200, 70), GREEN);
        pump_until(&mut w, "still covered", |_| other.raw(200, 70) == 0xff0000);

        // Something next to the caption may stay above it.
        let aside = other.window(400, 300, 50, 50, 0xff);
        let start = Instant::now();
        while start.elapsed() < Duration::from_millis(1200) {
            w.pump().unwrap();
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(other.top(), aside);

        // Against a program that always raises itself, twice a second at most.
        let ours = w.live.as_ref().unwrap().id;
        let (mut raised, start) = (0, Instant::now());
        while start.elapsed() < Duration::from_millis(1700) {
            other.raise(cover);
            w.pump().unwrap();
            w.conn.sync().unwrap();
            raised += (other.top() == ours) as u32;
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!((2..=4).contains(&raised), "raised {raised} times");

        // A screen locker is left alone, and what it hid is dealt with later.
        let locker = other.window(0, 0, 800, 600, 0xff);
        let start = Instant::now();
        while start.elapsed() < Duration::from_millis(1200) {
            w.pump().unwrap();
            assert_eq!(other.raw(200, 70), 0xff);
            std::thread::sleep(Duration::from_millis(20));
        }
        other.conn.destroy_window(locker).unwrap();
        pump_until(&mut w, "still covered", |_| other.raw(200, 70) == 0xff0000);
    }

    #[test]
    fn follows_the_compositor() {
        let Some(server) = Server::start("800x600x24") else {
            return;
        };
        let (mut w, other) = (server.window(), server.client());
        let depth = |w: &Window| {
            let id = w.live.as_ref().unwrap().id;
            other.conn.get_geometry(id).unwrap().reply().unwrap().depth
        };
        show(&mut w, 100.0, 50.0, &picture(200, 40, RED));
        assert_eq!(depth(&w), 24);
        let first = w.live.as_ref().unwrap().id;

        let owner = other.window(700, 500, 1, 1, 0);
        let atom = w.compositor;
        let own = |owner| {
            other
                .conn
                .set_selection_owner(owner, atom, x11rb::CURRENT_TIME)
                .unwrap()
                .check()
                .unwrap()
        };
        own(owner);
        pump_until(&mut w, "not see-through", |w| depth(w) == 32);
        assert_eq!(other.raw(200, 70), 0xff0000);
        assert!(other.conn.get_geometry(first).unwrap().reply().is_err());
        own(NONE);
        pump_until(&mut w, "still see-through", |w| depth(w) == 24);
        assert_eq!(other.raw(200, 70), 0xff0000);
    }

    #[test]
    fn sixteen_bit_screen_and_big_pictures() {
        let Some(server) = Server::start("2000x1200x16") else {
            return;
        };
        let (mut w, other) = (server.window(), server.client());
        other.window(0, 0, 2000, 1200, 0);
        show(&mut w, 0.0, 0.0, &picture(1999, 1100, RED));
        assert_eq!(other.raw(5, 5), 0xf800);
        assert_eq!(other.raw(1990, 1090), 0xf800);
        assert_eq!(other.raw(0, 0), 0);
    }

    #[test]
    fn reports_screens_and_a_lost_server() {
        let Some(server) = Server::start("800x600x24") else {
            return;
        };
        let mut w = server.window();
        let screens = w.screens().unwrap();
        assert_eq!(screens.len(), 1);
        assert_eq!((screens[0].area, screens[0].scale), (AREA, 1.0));
        w.monitors = false;
        assert_eq!(w.screens().unwrap()[0].area, AREA);

        let p = picture(200, 40, RED);
        let short = Picture {
            data: vec![0; 5],
            ..p.clone()
        };
        assert!(w.show(&WHERE, AREA, at(0.0, 0.0), &short).is_err());
        show(&mut w, 0.0, 0.0, &p);
        drop(server);
        assert!(w.screens().is_err());
        assert!(w.show(&WHERE, AREA, at(5.0, 0.0), &p).is_err());
        assert!(w.pump().is_err());
        assert!(Window::connect(Some(":no")).is_err());
    }

    #[test]
    fn outline_and_byte_order() {
        let r = |x, y, width, height| Rectangle {
            x,
            y,
            width,
            height,
        };
        let tuple = |r: &Rectangle| (r.x, r.y, r.width, r.height);
        let outline: Vec<_> = solid(&picture(20, 12, RED)).iter().map(tuple).collect();
        let wanted = [r(4, 0, 12, 4), r(0, 4, 20, 4), r(4, 8, 12, 4)];
        assert_eq!(outline, wanted.iter().map(tuple).collect::<Vec<_>>());
        assert!(solid(&picture(8, 8, RED)).is_empty());

        let mut look = Look {
            visual: 0,
            depth: 24,
            bytes: 3,
            pad: 4,
            big_endian: true,
            masks: [0xff, 0xff00, 0xff0000, 0],
        };
        let one = Picture {
            width: 1,
            height: 1,
            data: vec![1, 2, 3, 255],
        };
        assert_eq!(look.convert(&one), [3, 2, 1, 0]);
        look.bytes = 2;
        look.big_endian = false;
        look.masks = [0x1f, 0x7e0, 0xf800, 0];
        let white = Picture {
            data: vec![255; 4],
            ..one
        };
        assert_eq!(look.convert(&white), [255, 255, 0, 0]);
    }
}
