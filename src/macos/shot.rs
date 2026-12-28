//! Screenshot and screen colour picker. The desktop is frozen first, then a
//! borderless native window lets the user pick an area, a window or a pixel.
//!
//! Positions here are steps of one pixel on the finest display. A display with
//! fewer pixels per point has several steps for each of its pixels.
use super::*;
use layout::{MUTED, green, tr};
use mac::{Pick, PickView};

#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(default)]
pub struct Settings {
    pub copy: bool,
    pub save: bool,
    pub delay: u32,
}
impl Default for Settings {
    fn default() -> Self {
        Self {
            copy: true,
            save: true,
            delay: 0,
        }
    }
}
#[derive(Clone, Copy, PartialEq)]
pub enum Mode {
    Pick,
    Screen,
}
#[derive(Default)]
pub struct Panel {
    path: Option<PathBuf>,
    preview: Option<TextureHandle>,
    color: Option<[u8; 3]>,
}
/// The shortcut works while the main window is hidden and its UI is asleep.
static LIVE: Mutex<Option<(Settings, bool)>> = Mutex::new(None);
static THUMB: Mutex<Option<image::RgbImage>> = Mutex::new(None);
static BUSY: AtomicBool = AtomicBool::new(false);
pub fn configure(s: &Settings, sounds: bool) {
    *LIVE.lock().unwrap() = Some((s.clone(), sounds));
}

struct Screen {
    id: u32,
    area: RECT,
    /// Steps per pixel.
    step: i32,
    image: image::RgbaImage,
}
/// A frozen copy of all displays.
struct Frozen {
    screens: Vec<Screen>,
    /// Steps per point.
    scale: f64,
}
fn freeze() -> Result<Frozen> {
    if !mac::allowed(mac::Permission::Screen, true) {
        return Err("captureDenied".into());
    }
    let displays = mac::displays();
    let scale = displays.iter().fold(1f32, |s, d| s.max(d.scale)) as f64;
    // All at the same moment.
    let images: Vec<_> = std::thread::scope(|s| {
        let work: Vec<_> = displays
            .iter()
            .map(|d| s.spawn(|| mac::grab(d.id, d.rect, d.width.max(d.height), false)))
            .collect();
        work.into_iter().map(|w| w.join().ok().flatten()).collect()
    });
    let screens = displays
        .iter()
        .zip(images)
        .map(|(d, image)| {
            Ok(Screen {
                id: d.id,
                area: steps(d.rect, scale),
                step: (scale / d.scale as f64).round() as i32,
                image: image.ok_or("timeout")?,
            })
        })
        .collect::<Result<_>>()?;
    Ok(Frozen { screens, scale })
}
fn steps(r: RECT, scale: f64) -> RECT {
    let [left, top, right, bottom] = [r.left, r.top, r.right, r.bottom].map(|v| (v as f64 * scale) as i32);
    RECT { left, top, right, bottom }
}
fn intersect(a: RECT, b: RECT) -> RECT {
    RECT {
        left: a.left.max(b.left),
        top: a.top.max(b.top),
        right: a.right.min(b.right),
        bottom: a.bottom.min(b.bottom),
    }
}
fn contains(r: &RECT, p: POINT) -> bool {
    p.x >= r.left && p.x < r.right && p.y >= r.top && p.y < r.bottom
}
/// The dragged rectangle includes the pixels under both ends.
fn between(a: POINT, b: POINT) -> RECT {
    RECT {
        left: a.x.min(b.x),
        top: a.y.min(b.y),
        right: a.x.max(b.x) + 1,
        bottom: a.y.max(b.y) + 1,
    }
}
impl Screen {
    fn pixel(&self, p: POINT) -> [u8; 3] {
        let at = |v: i32, len: u32| (v / self.step).clamp(0, len as i32 - 1) as u32;
        let x = at(p.x - self.area.left, self.image.width());
        let y = at(p.y - self.area.top, self.image.height());
        let [r, g, b, _] = self.image.get_pixel(x, y).0;
        [r, g, b]
    }
}
impl Frozen {
    fn screen(&self, p: POINT) -> Option<&Screen> {
        self.screens.iter().find(|s| contains(&s.area, p))
    }
    /// The display under the point, else the main one.
    fn display(&self, p: POINT) -> &Screen {
        self.screen(p).unwrap_or(&self.screens[0])
    }
    /// The part of `r` that is on a display, and the steps per pixel of its picture.
    fn cut(&self, r: RECT) -> Option<(RECT, i32)> {
        let mut parts = self.screens.iter().filter_map(|s| {
            let part = intersect(r, s.area);
            (part.left < part.right && part.top < part.bottom).then_some((part, s.step))
        });
        let first = parts.next()?;
        Some(parts.fold(first, |(all, step), (part, other)| {
            let all = RECT {
                left: all.left.min(part.left),
                top: all.top.min(part.top),
                right: all.right.max(part.right),
                bottom: all.bottom.max(part.bottom),
            };
            (all, step.min(other))
        }))
    }
    fn size(&self, r: RECT) -> (u32, u32) {
        self.cut(r).map_or((0, 0), |(r, step)| {
            let len = |from: i32, to: i32| ((to + step - 1).div_euclid(step) - from.div_euclid(step)) as u32;
            (len(r.left, r.right), len(r.top, r.bottom))
        })
    }
    fn crop(&self, r: RECT) -> Option<image::RgbImage> {
        let (part, step) = self.cut(r)?;
        let (w, h) = self.size(r);
        let (left, top) = (part.left.div_euclid(step) * step, part.top.div_euclid(step) * step);
        Some(image::RgbImage::from_fn(w, h, |x, y| {
            let p = POINT { x: left + x as i32 * step, y: top + y as i32 * step };
            // Displays of different sizes leave corners that belong to none.
            image::Rgb(self.screen(p).map_or([0; 3], |s| s.pixel(p)))
        }))
    }
}

enum Picked {
    Area(RECT),
    Color([u8; 3]),
}
struct Overlay<'a> {
    frozen: &'a Frozen,
    windows: Vec<RECT>,
    from: Option<POINT>,
    at: POINT,
}
impl Overlay<'_> {
    fn target(&self) -> RECT {
        if let Some(from) = self.from {
            let r = between(from, self.at);
            if r.right - r.left > 4 || r.bottom - r.top > 4 {
                return r;
            }
        }
        self.windows
            .iter()
            .copied()
            .find(|r| contains(r, self.at))
            .unwrap_or_else(|| self.frozen.display(self.at).area)
    }
    /// The answer of the user, once there is one. The inner None is a cancel.
    fn event(&mut self, event: Pick, x: f64, y: f64) -> Option<Option<Picked>> {
        let scale = self.frozen.scale;
        if !matches!(event, Pick::Key(_)) {
            self.at = POINT { x: (x * scale).floor() as _, y: (y * scale).floor() as _ };
        }
        match event {
            Pick::Move => {}
            Pick::Press => self.from = Some(self.at),
            Pick::Release if self.from.is_some() => return Some(Some(Picked::Area(self.target()))),
            Pick::Release => {}
            Pick::Cancel => return Some(None),
            Pick::Key(key) => {
                let step = match key {
                    // Escape
                    0x35 => return Some(None),
                    // Return and Enter on the numeric pad
                    0x24 | 0x4c => return Some(Some(Picked::Area(self.frozen.display(self.at).area))),
                    // C
                    0x08 => return Some(Some(Picked::Color(self.frozen.display(self.at).pixel(self.at)))),
                    0x7b => (-1, 0),
                    0x7c => (1, 0),
                    0x7e => (0, -1),
                    0x7d => (0, 1),
                    _ => return None,
                };
                // Arrow keys move by one pixel for exact edges.
                let screen = self.frozen.display(self.at);
                let to = POINT { x: self.at.x + step.0 * screen.step, y: self.at.y + step.1 * screen.step };
                if self.frozen.screen(to).is_some() {
                    self.at = to;
                    // The middle of the step, so rounding cannot leave it.
                    mac::move_to((to.x as f64 + 0.5) / scale, (to.y as f64 + 0.5) / scale);
                }
            }
        }
        None
    }
    fn view(&self) -> PickView {
        const LENS: f64 = 135.;
        const CARD: f64 = LENS + 48.;
        let scale = self.frozen.scale;
        let points = |v: i32| v as f64 / scale;
        let r = self.target();
        // A magnifier next to the cursor, kept on the same display.
        let screen = self.frozen.display(self.at);
        let (x, y) = (points(self.at.x), points(self.at.y));
        let beside = |at: f64, size: f64, end: i32| {
            if at + 22. + size > points(end) - 8. { at - 22. - size } else { at + 22. }
        };
        let mut lens = [255; 900];
        for (i, out) in lens.chunks_exact_mut(4).enumerate() {
            let (dx, dy) = (i as i32 % 15 - 7, i as i32 / 15 - 7);
            let p = POINT { x: self.at.x + dx * screen.step, y: self.at.y + dy * screen.step };
            out[..3].copy_from_slice(&if contains(&screen.area, p) { screen.pixel(p) } else { [0; 3] });
        }
        let [red, green, blue] = screen.pixel(self.at);
        let (w, h) = self.frozen.size(r);
        PickView {
            area: [points(r.left), points(r.top), points(r.right - r.left), points(r.bottom - r.top)],
            card: [beside(x, LENS, screen.area.right), beside(y, CARD, screen.area.bottom)],
            lens,
            size: format!("{w} × {h}"),
            color: format!("#{red:02X}{green:02X}{blue:02X}  ·  C"),
        }
    }
}
/// Ordinary windows from front to back.
fn windows(scale: f64) -> Vec<RECT> {
    mac::windows()
        .into_iter()
        .filter(|w| w.layer == 0 && w.alpha > 0.)
        .map(|w| w.rect)
        .filter(|r| r.right - r.left > 40 && r.bottom - r.top > 24)
        .map(|r| steps(r, scale))
        .collect()
}
/// Blocks its own thread until the user picks something. None is a cancel.
fn pick(frozen: &Frozen, accent: Color32) -> Option<Picked> {
    let mut overlay = Overlay {
        frozen,
        windows: windows(frozen.scale),
        from: None,
        at: Default::default(),
    };
    let mut picked = None;
    let screens: Vec<_> = frozen.screens.iter().map(|s| (s.id, &s.image)).collect();
    let [r, g, b, _] = accent.to_array();
    mac::pick(&screens, u32::from_be_bytes([0, r, g, b]), |event, x, y| {
        if let Some(answer) = overlay.event(event, x, y) {
            picked = answer;
            return None;
        }
        Some(overlay.view())
    });
    picked
}
fn save(img: &image::RgbImage, folder: &Path) -> Result<PathBuf> {
    let dir = folder.join("Images");
    fs::create_dir_all(&dir).map_err(err)?;
    let tmp = tempfile::Builder::new()
        .prefix(".quant-")
        .tempdir_in(&dir)
        .map_err(err)?;
    let target = tmp
        .path()
        .join(format!("QUANT Screenshot {}.png", capture::stamp()));
    img.save(&target).map_err(err)?;
    engine::publish(&target, &dir)
}
fn take(app: &AppHandle, mode: Mode, s: &Settings) -> Result<Option<V>> {
    let frozen = freeze()?;
    let picked = match mode {
        Mode::Pick => pick(&frozen, green()),
        Mode::Screen => {
            let at = mac::cursor();
            let at = steps(RECT { left: at.x, top: at.y, ..Default::default() }, frozen.scale);
            Some(Picked::Area(frozen.display(POINT { x: at.left, y: at.top }).area))
        }
    };
    match picked {
        None => Ok(None),
        Some(Picked::Color(c)) => {
            let hex = format!("#{:02X}{:02X}{:02X}", c[0], c[1], c[2]);
            arboard::Clipboard::new()
                .and_then(|mut b| b.set_text(hex))
                .map_err(|_| "clipboard")?;
            Ok(Some(json!({ "color": c })))
        }
        Some(Picked::Area(r)) => {
            let img = frozen.crop(r).ok_or("timeout")?;
            // Save first: a busy clipboard must not lose the picture.
            let path = if s.save {
                Some(save(&img, &folder(app.clone())?)?)
            } else {
                None
            };
            *THUMB.lock().unwrap() = Some(if img.width().max(img.height()) > 720 {
                image::DynamicImage::ImageRgb8(img.clone())
                    .thumbnail(720, 720)
                    .to_rgb8()
            } else {
                img.clone()
            });
            let mut copied = true;
            if s.copy || !s.save {
                let (width, height) = (img.width() as usize, img.height() as usize);
                let bytes = image::DynamicImage::ImageRgb8(img).into_rgba8().into_raw();
                copied = arboard::Clipboard::new()
                    .and_then(|mut b| {
                        b.set_image(arboard::ImageData {
                            width,
                            height,
                            bytes: bytes.into(),
                        })
                    })
                    .is_ok();
            }
            if path.is_none() && !copied {
                return Err("clipboard".into());
            }
            Ok(Some(json!({ "path": path, "copied": copied })))
        }
    }
}
/// `from_window` hides QUANT first and brings it back afterwards.
pub fn start(app: &AppHandle, mode: Mode, from_window: bool) {
    if app.hwnd == 0 || BUSY.swap(true, SeqCst) {
        return;
    }
    let app = app.clone();
    std::thread::spawn(move || {
        let (s, sounds) = LIVE.lock().unwrap().clone().unwrap_or_default();
        if from_window {
            app.visible(false);
            std::thread::sleep(Duration::from_millis(220) + Duration::from_secs(s.delay as u64));
        }
        let result = take(&app, mode, &s);
        BUSY.store(false, SeqCst);
        if from_window {
            app.visible(true);
        }
        match result {
            Ok(Some(v)) => {
                if sounds {
                    cues::play(cues::Cue::Saved);
                }
                let _ = app.emit("shot", v);
            }
            Ok(None) => {}
            Err(e) => {
                let _ = app.emit("capture-warning", e);
            }
        }
    });
}
impl App {
    pub fn shot_event(&mut self, v: V) {
        self.shot.path = serde_json::from_value(v["path"].clone()).unwrap_or_default();
        self.shot.color = serde_json::from_value(v["color"].clone()).ok();
        let en = self.p.en;
        if let Some([r, g, b]) = self.shot.color {
            self.success(&format!(
                "#{r:02X}{g:02X}{b:02X} · {}",
                tr(en, "Zkopírováno", "Copied")
            ));
            return;
        }
        self.shot.preview = THUMB.lock().unwrap().take().map(|img| {
            self.a.ctx.load_texture(
                "screenshot",
                ColorImage::from_rgb([img.width() as _, img.height() as _], &img),
                TextureOptions::LINEAR,
            )
        });
        self.files.dirty = true;
        self.success(if self.shot.path.is_some() {
            tr(en, "Snímek uložen", "Screenshot saved")
        } else {
            tr(en, "Snímek zkopírován", "Screenshot copied")
        });
        if v["copied"] == false {
            self.notice = tr(
                en,
                "Snímek je uložený, ale do schránky se nezkopíroval. Schránka je obsazená.",
                "Screenshot saved, but not copied. The clipboard is busy.",
            )
            .into();
        }
    }
    pub fn shot_ui(&mut self, ui: &mut Ui) {
        let en = self.p.en;
        let t = |a, b| tr(en, a, b);
        if layout::primary(ui, t("Vybrat oblast", "Select area")) {
            start(&self.a, Mode::Pick, true);
        }
        if layout::action_cell(ui, t("Celá obrazovka", "Whole screen"), false) {
            start(&self.a, Mode::Screen, true);
        }
        controls::hint(
            ui,
            t(
                "Táhni pro oblast, klikni na okno, Enter vezme celou obrazovku. C zkopíruje barvu pod kurzorem, Esc výběr zruší.",
                "Drag an area, click a window, or press Enter for the whole screen. C copies the colour under the cursor. Esc cancels.",
            ),
        );
        let s = &mut self.p.shot;
        controls::switch(
            ui,
            &mut s.copy,
            t("Zkopírovat do schránky", "Copy to clipboard"),
        );
        controls::switch(ui, &mut s.save, t("Uložit do knihovny", "Save to library"));
        controls::number(ui, t("Odpočet (s)", "Delay (s)"), &mut s.delay, 0, 10);
        self.key_row(ui, t("Zkratka", "Shortcut"), 4);
        if let Some([r, g, b]) = self.shot.color {
            let area = ui.allocate_space(vec2(ui.available_width(), 44.)).1;
            let swatch =
                Rect::from_center_size(area.left_center() + vec2(17., 0.), Vec2::splat(30.));
            ui.painter()
                .rect_filled(swatch, 8, Color32::from_rgb(r, g, b));
            ui.painter().text(
                swatch.right_center() + vec2(12., 0.),
                Align2::LEFT_CENTER,
                format!("#{r:02X}{g:02X}{b:02X}   ·   RGB {r}, {g}, {b}"),
                controls::font(14., true),
                layout::TEXT,
            );
        } else if let Some(tex) = &self.shot.preview {
            ui.add_space(6.);
            let size = tex.size_vec2();
            let scale = (ui.available_width() / size.x)
                .min(if controls::compact(ui) { 90. } else { 240. } / size.y)
                .min(1.);
            ui.add(Image::new((tex.id(), size * scale)).corner_radius(8));
            if let Some(path) = self.shot.path.clone() {
                ui.colored_label(
                    MUTED,
                    path.file_name().unwrap_or_default().to_string_lossy(),
                );
                if layout::action_cell(ui, t("Ukázat ve složce", "Show in folder"), false)
                    && let Err(e) = system::explore(&path, true)
                {
                    self.notice = record::message(en, &e);
                }
            }
        }
    }
}

#[test]
fn a_saved_screenshot_survives_a_busy_clipboard() {
    let mut a = headless::mock();
    a.shot_event(json!({"path": "QUANT Screenshot.png", "copied": false}));
    assert_eq!(a.shot.path.as_deref(), Some(Path::new("QUANT Screenshot.png")));
    assert!(a.files.dirty && a.notice.contains("schránk"), "{}", a.notice);
    a.shot_event(json!({"path": "QUANT Screenshot.png", "copied": true}));
    assert!(a.notice.is_empty());
}
#[cfg(test)]
mod tests {
    use super::*;
    fn screen(left: i32, step: i32, (w, h): (u32, u32)) -> Screen {
        Screen {
            id: 0,
            area: RECT { left, top: 4, right: left + w as i32 * step, bottom: 4 + h as i32 * step },
            step,
            // Every pixel tells its place.
            image: image::RgbaImage::from_fn(w, h, |x, y| image::Rgba([x as u8, y as u8, left as u8, 255])),
        }
    }
    fn at(x: i32, y: i32) -> POINT {
        POINT { x, y }
    }
    #[test]
    fn crop_keeps_edges_and_colour_order() {
        // A display left of the main one.
        let f = Frozen { screens: vec![screen(-2, 1, (4, 2))], scale: 1. };
        assert_eq!(f.display(at(1, 5)).pixel(at(1, 5)), [3, 1, 254]);
        let img = f.crop(between(at(1, 5), at(0, 4))).unwrap();
        assert_eq!(img.dimensions(), (2, 2));
        assert_eq!(img.get_pixel(1, 1).0, [3, 1, 254]);
        // Dragging outside the desktop is cut to it. Nothing left is no picture.
        assert_eq!(f.crop(between(at(-50, 0), at(50, 50))).unwrap().dimensions(), (4, 2));
        assert!(f.crop(between(at(10, 10), at(12, 12))).is_none());
    }
    #[test]
    fn displays_with_different_density_keep_their_pixels() {
        // Retina next to an ordinary display: two steps for each of its pixels. Displays start at
        // whole points, so the place of the ordinary one is always even.
        let f = Frozen { screens: vec![screen(0, 1, (40, 40)), screen(40, 2, (10, 10))], scale: 2. };
        assert_eq!(f.crop(f.screens[1].area).unwrap().dimensions(), (10, 10));
        // An area that starts inside a pixel takes all of it.
        let img = f.crop(between(at(43, 5), at(46, 8))).unwrap();
        assert_eq!(img.dimensions(), f.size(between(at(43, 5), at(46, 8))));
        assert_eq!(img.get_pixel(0, 0).0, [1, 0, 40]);
        // Across both displays the finer one decides. The gap below stays black.
        let img = f.crop(between(at(30, 4), at(59, 43))).unwrap();
        assert_eq!(img.dimensions(), (30, 40));
        assert_eq!(img.get_pixel(29, 0).0, [9, 0, 40]);
        assert_eq!(img.get_pixel(29, 39).0, [0; 3]);
    }
    #[test]
    fn picker_answers_mouse_and_keys() {
        let f = Frozen { screens: vec![screen(0, 1, (400, 300))], scale: 2. };
        let mut o = Overlay {
            frozen: &f,
            windows: vec![RECT { left: 100, top: 100, right: 200, bottom: 200 }],
            from: None,
            at: Default::default(),
        };
        // A click takes the window under the cursor.
        assert!(o.event(Pick::Move, 60., 60.).is_none());
        assert_eq!(o.view().area, [50., 50., 50., 50.]);
        o.event(Pick::Press, 60., 60.);
        let Some(Some(Picked::Area(r))) = o.event(Pick::Release, 60.5, 60.) else { panic!() };
        assert_eq!(r, o.windows[0]);
        // A drag takes its own area, both ends included.
        o.event(Pick::Press, 10., 10.);
        o.event(Pick::Move, 30., 20.);
        assert_eq!(o.view().size, "41 × 21");
        let Some(Some(Picked::Area(r))) = o.event(Pick::Release, 30., 20.) else { panic!() };
        assert_eq!((r.left, r.top, r.right, r.bottom), (20, 20, 61, 41));
        let Some(Some(Picked::Area(r))) = o.event(Pick::Key(0x24), 0., 0.) else { panic!() };
        assert_eq!(r, f.screens[0].area);
        let Some(Some(Picked::Color(c))) = o.event(Pick::Key(0x08), 0., 0.) else { panic!() };
        assert_eq!(c, [60, 36, 0]);
        assert!(matches!(o.event(Pick::Key(0x35), 0., 0.), Some(None)));
        // The magnifier turns around at the edges of the display.
        o.event(Pick::Move, 199., 149.);
        assert_eq!(o.view().card, [199. - 22. - 135., 149. - 22. - 183.]);
    }
    #[test]
    #[ignore = "Reads the real screen"]
    fn frozen_desktop_has_all_pixels() {
        let start = Instant::now();
        let f = freeze().unwrap();
        println!("frozen in {:?}", start.elapsed());
        for (s, d) in f.screens.iter().zip(mac::displays()) {
            assert_eq!(s.image.dimensions(), (d.width, d.height));
            assert_eq!(f.crop(s.area).unwrap().dimensions(), (d.width, d.height));
        }
        let tmp = tempfile::tempdir().unwrap();
        let img = f.crop(between(at(10, 10), at(109, 59))).unwrap();
        assert_eq!(image::open(save(&img, tmp.path()).unwrap()).unwrap().to_rgb8(), img);
    }
}
