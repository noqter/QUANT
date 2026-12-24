//! Preview of the chosen video where areas are drawn, moved and resized.
use super::{Area, MOST, cells, option};
use crate::engine;
use eframe::egui::{
    Align2, Button, Color32, ColorImage, CursorIcon, FontId, Key, PointerButton, Pos2, Rect,
    Sense, Spinner, Stroke, StrokeKind, TextureHandle, TextureOptions, Ui, UiBuilder, Vec2,
    pos2, vec2,
};
use std::{
    path::{Path, PathBuf},
    process::Command,
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

const FIELD: Color32 = Color32::from_rgb(25, 25, 29);
const LINE: Color32 = Color32::from_rgb(55, 55, 62);
const TEXT: Color32 = Color32::from_rgb(247, 247, 250);
const MUTED: Color32 = Color32::from_rgb(182, 182, 191);
const WHOLE: Rect = Rect {
    min: Pos2::ZERO,
    max: Pos2 { x: 1., y: 1. },
};
/// Shorter drags, in points, are taken for a click that slipped.
const TINY: f32 = 4.;
const HANDLE: f32 = 9.;

#[derive(Clone, Copy)]
enum Drag {
    /// Draws or resizes: the corner that stays, in fractions of the frame.
    Corner(Pos2),
    /// Moves: the pointer's distance from the corner of the area.
    Move(Vec2),
}
struct Patch {
    key: (Area, u64),
    texture: TextureHandle,
}
type Shot = (u64, Option<f64>, Option<image::RgbaImage>);

#[derive(Default)]
pub struct Picker {
    path: PathBuf,
    areas: Vec<Area>,
    selected: Option<usize>,
    drag: Option<Drag>,
    patches: Vec<Option<Patch>>,
    length: Option<f64>,
    time: f64,
    /// Hundredths of a second of the picture that was asked for last.
    at: Option<u64>,
    updated: Option<Instant>,
    pending: Option<mpsc::Receiver<Shot>>,
    picture: Option<(image::RgbaImage, TextureHandle)>,
    serial: u64,
}

fn ffmpeg_frame(path: &Path, seconds: f64) -> Option<image::RgbaImage> {
    let out = engine::hidden(Command::new(engine::tool("ffmpeg.exe")))
        .args(["-nostdin", "-protocol_whitelist", "file,pipe", "-v", "error", "-ss"])
        .arg(format!("{seconds:.2}"))
        .arg("-i")
        .arg(path)
        .args([
            "-map",
            "0:V:0",
            "-frames:v",
            "1",
            "-vf",
            "scale=960:960:force_original_aspect_ratio=decrease",
            "-f",
            "image2pipe",
            "-c:v",
            "png",
            "pipe:1",
        ])
        .output()
        .ok()?;
    Some(image::load_from_memory(&out.stdout).ok()?.into_rgba8())
}
fn duration(path: &Path) -> Option<f64> {
    let out = engine::hidden(Command::new(engine::tool("ffprobe.exe")))
        .args([
            "-v",
            "error",
            "-protocol_whitelist",
            "file,pipe",
            "-show_entries",
            "format=duration",
            "-of",
            "csv=p=0",
        ])
        .arg(path)
        .output()
        .ok()?;
    let text = String::from_utf8_lossy(&out.stdout);
    let n = text.trim().parse::<f64>().ok()?;
    (n.is_finite() && n > 0.).then_some(n)
}
fn clock(seconds: f64) -> String {
    let s = seconds.max(0.) as u64;
    if s >= 3600 {
        format!("{}:{:02}:{:02}", s / 3600, s / 60 % 60, s % 60)
    } else {
        format!("{}:{:02}", s / 60, s % 60)
    }
}
fn between(a: Pos2, b: Pos2) -> Area {
    let r = Rect::from_two_pos(a, b).intersect(WHOLE);
    Area {
        x: r.left().into(),
        y: r.top().into(),
        w: r.width().into(),
        h: r.height().into(),
    }
}
fn on_screen(a: &Area, picture: Rect) -> Rect {
    let at = |x: f64, y: f64| picture.min + vec2(x as f32, y as f32) * picture.size();
    Rect::from_min_max(at(a.x, a.y), at(a.x + a.w, a.y + a.h))
}
/// The few averaged colours that will be left of an area.
fn averaged(picture: &image::RgbaImage, a: &Area) -> ColorImage {
    let (w, h) = picture.dimensions();
    let edge = |from: f64, size: f64, all: u32| {
        let start = ((from * all as f64).floor() as u32).min(all - 1);
        let end = ((from + size) * all as f64).ceil() as u32;
        (start, end.clamp(start + 1, all) - start)
    };
    let (x, pw) = edge(a.x, a.w, w);
    let (y, ph) = edge(a.y, a.h, h);
    let (cw, ch) = cells(pw, ph, h);
    let part = image::imageops::crop_imm(picture, x, y, pw, ph).to_image();
    let small = image::imageops::resize(&part, cw, ch, image::imageops::FilterType::Triangle);
    ColorImage::from_rgba_unmultiplied([cw as usize, ch as usize], &small)
}

impl Picker {
    /// The job option for these areas, or nothing while none is drawn.
    pub fn option(&self, style: &str) -> Option<String> {
        // An area that is still being drawn can be empty.
        let areas: Vec<_> = self.areas.iter().filter(|a| a.w > 0. && a.h > 0.).copied().collect();
        (!areas.is_empty()).then(|| option(style, &areas))
    }

    /// Returns true when the areas changed.
    pub fn ui(&mut self, ui: &mut Ui, path: &Path, style: &str, en: bool, accent: Color32) -> bool {
        if self.path != path {
            // Areas of one clip must never end up on another.
            *self = Self {
                path: path.to_owned(),
                ..Default::default()
            };
        }
        self.receive(ui);
        let before = self.areas.clone();
        let small = ui.ctx().screen_rect().width() < 580.;
        let (row, below) = if small { (28., 142.) } else { (34., 232.) };
        let width = ui.available_width();
        let ratio = self.picture.as_ref().map_or(16. / 9., |(p, _)| p.width() as f32 / p.height() as f32);
        let height = (ui.available_height() - below)
            .clamp(if small { 124. } else { 170. }, 460.)
            .min((width / ratio).max(110.));
        let (area, _) = ui.allocate_exact_size(vec2(width, height), Sense::hover());
        ui.painter().rect_filled(area, 9, Color32::BLACK);
        self.canvas(ui, area, style, en, accent);
        self.timeline(ui, row, accent);
        self.summary(ui, row, en);
        self.request(ui);
        self.areas != before
    }

    fn receive(&mut self, ui: &Ui) {
        let Some(rx) = &self.pending else { return };
        match rx.try_recv() {
            Ok((at, length, picture)) => {
                self.pending = None;
                self.length = length;
                if self.at == Some(at) {
                    self.serial += 1;
                    self.picture = picture.map(|p| {
                        let size = [p.width() as usize, p.height() as usize];
                        let image = ColorImage::from_rgba_unmultiplied(size, &p);
                        let texture = ui.ctx().load_texture("blur-frame", image, TextureOptions::LINEAR);
                        (p, texture)
                    });
                }
            }
            Err(mpsc::TryRecvError::Disconnected) => self.pending = None,
            Err(mpsc::TryRecvError::Empty) => {}
        }
    }

    fn request(&mut self, ui: &Ui) {
        let at = (self.time * 100.).round() as u64;
        if self.at != Some(at) {
            self.updated = Some(Instant::now());
            self.at = Some(at);
        }
        let Some(changed) = self.updated.filter(|_| self.pending.is_none()) else {
            return;
        };
        let wait = Duration::from_millis(if self.picture.is_some() { 120 } else { 0 })
            .saturating_sub(changed.elapsed());
        if !wait.is_zero() {
            ui.ctx().request_repaint_after(wait);
            return;
        }
        self.updated = None;
        let (tx, rx) = mpsc::channel();
        self.pending = Some(rx);
        let (file, length, ctx) = (self.path.clone(), self.length, ui.ctx().clone());
        thread::spawn(move || {
            let length = length.or_else(|| duration(&file));
            let seconds = at as f64 / 100.;
            // The last picture of a clip with few frames can start much earlier.
            let picture = ffmpeg_frame(&file, seconds)
                .or_else(|| (seconds > 0.).then(|| ffmpeg_frame(&file, (seconds - 1.).max(0.)))?);
            let _ = tx.send((at, length, picture));
            ctx.request_repaint();
        });
    }

    fn remove(&mut self, i: usize) {
        self.areas.remove(i);
        self.patches.clear();
        self.selected = None;
        self.drag = None;
    }

    fn canvas(&mut self, ui: &mut Ui, area: Rect, style: &str, en: bool, accent: Color32) {
        let Some((pixels, texture)) = &self.picture else {
            if self.at.is_none() || self.updated.is_some() || self.pending.is_some() {
                let spot = Rect::from_center_size(area.center(), Vec2::splat(20.));
                ui.put(spot, Spinner::new());
            } else {
                ui.painter().text(
                    area.center(),
                    Align2::CENTER_CENTER,
                    if en { "Preview unavailable" } else { "Náhled není dostupný" },
                    FontId::proportional(13.),
                    MUTED,
                );
            }
            return;
        };
        let size = vec2(pixels.width() as f32, pixels.height() as f32);
        let size = size * (area.width() / size.x).min(area.height() / size.y);
        let picture = Rect::from_center_size(area.center(), size);
        ui.painter().image(texture.id(), picture, WHOLE, Color32::WHITE);

        let response = ui.interact(area, ui.id().with("blur-canvas"), Sense::click_and_drag());
        let fraction = |p: Pos2| ((p - picture.min) / size).to_pos2().clamp(Pos2::ZERO, pos2(1., 1.));
        let (origin, pointer) = ui.input(|i| (i.pointer.press_origin(), i.pointer.latest_pos()));
        if response.drag_started_by(PointerButton::Primary)
            && let Some(from) = origin
        {
            self.drag = None;
            if let Some((i, anchor)) = self.corner(from, picture) {
                self.selected = Some(i);
                self.drag = Some(Drag::Corner(anchor));
            } else if let Some(i) = self.hit(from, picture) {
                let a = &self.areas[i];
                let inside = fraction(from) - pos2(a.x as f32, a.y as f32);
                self.selected = Some(i);
                self.drag = Some(Drag::Move(inside));
            } else if picture.expand(2.).contains(from) && self.areas.len() < MOST {
                let anchor = fraction(from);
                self.areas.push(between(anchor, anchor));
                self.selected = Some(self.areas.len() - 1);
                self.drag = Some(Drag::Corner(anchor));
            }
        }
        if let (Some(drag), Some(i), Some(p)) = (self.drag, self.selected, pointer)
            && response.dragged_by(PointerButton::Primary)
        {
            match drag {
                Drag::Corner(anchor) => self.areas[i] = between(anchor, fraction(p)),
                Drag::Move(inside) => {
                    let to = (p - picture.min) / size - inside;
                    let a = &mut self.areas[i];
                    a.x = (to.x as f64).clamp(0., (1. - a.w).max(0.));
                    a.y = (to.y as f64).clamp(0., (1. - a.h).max(0.));
                }
            }
        }
        if self.drag.is_some() && !ui.input(|i| i.pointer.primary_down()) {
            self.drag = None;
            if let Some(i) = self.selected {
                let r = on_screen(&self.areas[i], picture);
                if r.width() < TINY || r.height() < TINY {
                    self.remove(i);
                }
            }
        }
        if response.clicked()
            && let Some(p) = response.interact_pointer_pos()
        {
            self.selected = self.hit(p, picture);
        }
        if let Some(i) = self.selected
            && self.drag.is_none()
            && !ui.ctx().wants_keyboard_input()
            && ui.input(|i| i.key_pressed(Key::Delete) || i.key_pressed(Key::Backspace))
        {
            self.remove(i);
        }
        if let Some(p) = response.hover_pos() {
            let icon = match self.corner(p, picture) {
                Some((i, anchor)) => {
                    let c = on_screen(&self.areas[i], picture).center();
                    let a = picture.min + anchor.to_vec2() * size;
                    if (a.x < c.x) == (a.y < c.y) { CursorIcon::ResizeNwSe } else { CursorIcon::ResizeNeSw }
                }
                None if self.hit(p, picture).is_some() => CursorIcon::Move,
                None if picture.contains(p) => CursorIcon::Crosshair,
                None => CursorIcon::Default,
            };
            ui.ctx().set_cursor_icon(icon);
        }

        self.cover(ui, picture, style);
        let painter = ui.painter().with_clip_rect(area.expand(5.));
        for (i, a) in self.areas.iter().enumerate() {
            let r = on_screen(a, picture);
            let picked = self.selected == Some(i);
            let line = Stroke::new(if picked { 2.0_f32 } else { 1.0_f32 }, if picked { accent } else { TEXT });
            painter.rect_stroke(r.expand(1.), 0, Stroke::new(3.0_f32, Color32::from_black_alpha(120)), StrokeKind::Middle);
            painter.rect_stroke(r, 0, line, StrokeKind::Outside);
            if picked {
                for c in [r.left_top(), r.right_top(), r.left_bottom(), r.right_bottom()] {
                    painter.circle(c, 4.5, accent, Stroke::new(1.0_f32, Color32::BLACK));
                }
            }
        }
        if self.areas.is_empty() {
            let galley = painter.layout_no_wrap(
                if en { "Drag over anything you want to hide" } else { "Tažením označ, co chceš skrýt" }.into(),
                FontId::proportional(14.),
                TEXT,
            );
            let pill = Rect::from_center_size(area.center_bottom() - vec2(0., 24.), galley.size() + vec2(24., 12.));
            painter.rect_filled(pill, 14, Color32::from_black_alpha(200));
            painter.galley(pill.min + vec2(12., 6.), galley, TEXT);
        }
        if let Some(i) = self.selected.filter(|_| self.drag.is_none()) {
            let r = on_screen(&self.areas[i], picture);
            let side = 22.;
            let y = (r.top() + side / 2.).clamp(area.top() + side / 2., area.bottom() - side / 2.);
            // Beside the area when there is room, so that small ones stay visible.
            let x = [r.right() + 9. + side / 2., r.left() - 9. - side / 2.]
                .into_iter()
                .find(|x| area.x_range().shrink(side / 2.).contains(*x))
                .unwrap_or(r.center().x);
            let spot = Rect::from_center_size(pos2(x, y), Vec2::splat(side));
            let close = ui
                .interact(spot, ui.id().with("blur-remove"), Sense::click())
                .on_hover_cursor(CursorIcon::PointingHand)
                .on_hover_text(if en { "Remove area" } else { "Odebrat oblast" });
            let fill = if close.hovered() { accent } else { Color32::from_rgb(35, 35, 40) };
            let ink = if close.hovered() { Color32::BLACK } else { TEXT };
            ui.painter().rect(spot, 6, fill, Stroke::new(1.0_f32, Color32::BLACK), StrokeKind::Outside);
            let c = spot.center();
            for d in [vec2(4., 4.), vec2(4., -4.)] {
                ui.painter().line_segment([c - d, c + d], Stroke::new(1.6_f32, ink));
            }
            if close.clicked() {
                self.remove(i);
            }
        }
    }

    /// The topmost area under a point, the selected one first.
    fn hit(&self, p: Pos2, picture: Rect) -> Option<usize> {
        self.selected
            .into_iter()
            .chain((0..self.areas.len()).rev())
            .find(|&i| on_screen(&self.areas[i], picture).contains(p))
    }
    /// The selected area when a point is on its corner, with the opposite corner.
    fn corner(&self, p: Pos2, picture: Rect) -> Option<(usize, Pos2)> {
        let i = self.selected?;
        let r = on_screen(&self.areas[i], picture);
        let pairs = [
            (r.left_top(), r.right_bottom()),
            (r.right_top(), r.left_bottom()),
            (r.left_bottom(), r.right_top()),
            (r.right_bottom(), r.left_top()),
        ];
        let (near, far) = pairs.into_iter().min_by(|a, b| a.0.distance(p).total_cmp(&b.0.distance(p)))?;
        // On a small area the corners leave the middle free for moving.
        let reach = if r.contains(p) { HANDLE.min(r.size().min_elem() / 3.) } else { HANDLE };
        (near.distance(p) <= reach).then(|| (i, ((far - picture.min) / picture.size()).to_pos2()))
    }

    /// Paints what the saved file will show, so the original never stays visible.
    fn cover(&mut self, ui: &Ui, picture: Rect, style: &str) {
        let Some((pixels, _)) = &self.picture else { return };
        self.patches.resize_with(self.areas.len(), || None);
        for (a, patch) in self.areas.iter().zip(&mut self.patches) {
            let r = on_screen(a, picture);
            if style == "black" {
                ui.painter().rect_filled(r, 0, Color32::BLACK);
                continue;
            }
            let key = (*a, self.serial);
            if patch.as_ref().is_none_or(|p| p.key != key) {
                let image = averaged(pixels, a);
                match patch {
                    Some(p) => {
                        p.texture.set(image, TextureOptions::LINEAR);
                        p.key = key;
                    }
                    None => {
                        let texture = ui.ctx().load_texture("blur-area", image, TextureOptions::LINEAR);
                        *patch = Some(Patch { key, texture });
                    }
                }
            }
            if let Some(p) = patch {
                ui.painter().image(p.texture.id(), r, WHOLE, Color32::WHITE);
            }
        }
    }

    fn timeline(&mut self, ui: &mut Ui, height: f32, accent: Color32) {
        let (row, _) = ui.allocate_exact_size(vec2(ui.available_width(), height), Sense::hover());
        let max = self.length.map_or(0., |n| (n - 0.05).max(0.));
        let text = format!("{} / {}", clock(self.time), self.length.map_or("–".into(), clock));
        let label = ui.painter().layout_no_wrap(text, FontId::proportional(13.), MUTED);
        let at = pos2(row.right() - label.size().x, row.center().y - label.size().y / 2.);
        let rail = row.with_max_x(at.x - 14.).shrink2(vec2(7., 0.));
        ui.painter().galley(at, label, MUTED);
        let response = ui
            .interact(rail.expand2(vec2(7., 0.)), ui.id().with("blur-time"), Sense::click_and_drag())
            .on_hover_cursor(CursorIcon::PointingHand);
        if max > 0.
            && let Some(p) = response.interact_pointer_pos()
        {
            self.time = max * ((p.x - rail.left()) / rail.width()).clamp(0., 1.) as f64;
        }
        self.time = self.time.min(if self.length.is_some() { max } else { self.time });
        let line = Rect::from_center_size(rail.center(), vec2(rail.width(), 4.));
        let x = line.left() + line.width() * (self.time / max.max(0.01)) as f32;
        ui.painter().rect_filled(line, 2, LINE);
        ui.painter().rect_filled(line.with_max_x(x), 2, accent);
        ui.painter().circle_filled(pos2(x, line.center().y), 6., TEXT);
    }

    fn summary(&mut self, ui: &mut Ui, height: f32, en: bool) {
        let (row, _) = ui.allocate_exact_size(vec2(ui.available_width(), height), Sense::hover());
        let n = self.areas.len();
        let text = match (en, n) {
            (true, 0) => "No area yet".into(),
            (true, 1) => "1 area".into(),
            (true, MOST) => format!("{n} areas, that is the most"),
            (true, _) => format!("{n} areas"),
            (false, 0) => "Zatím žádná oblast".into(),
            (false, 1) => "1 oblast".into(),
            (false, 2..=4) => format!("{n} oblasti"),
            (false, MOST) => format!("{n} oblastí, víc nejde přidat"),
            (false, _) => format!("{n} oblastí"),
        };
        ui.painter().text(
            row.left_center(),
            Align2::LEFT_CENTER,
            text,
            FontId::proportional(13.),
            if n == 0 { MUTED } else { TEXT },
        );
        let spot = row.with_min_x(row.right() - 104.);
        let clear = ui
            .scope_builder(UiBuilder::new().max_rect(spot), |ui| {
                ui.add_enabled_ui(n > 0, |ui| {
                    ui.add_sized(spot.size(), Button::new(if en { "Clear all" } else { "Smazat vše" }).fill(FIELD))
                })
                .inner
            })
            .inner;
        if clear.clicked() {
            self.areas.clear();
            self.patches.clear();
            self.selected = None;
            self.drag = None;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use eframe::egui::{Context, Event, Modifiers, RawInput};

    struct Bench {
        ctx: Context,
        picker: Picker,
        path: PathBuf,
        style: &'static str,
        size: Vec2,
        changed: bool,
        time: f64,
    }
    impl Bench {
        fn new() -> Self {
            let mut b = Self {
                ctx: Context::default(),
                picker: Picker::default(),
                path: "clip.mp4".into(),
                style: "blur",
                size: vec2(800., 600.),
                changed: false,
                time: 0.,
            };
            b.show(vec![]);
            // Left half black, right half white, 16:9.
            let p = image::RgbaImage::from_fn(320, 180, |x, _| {
                image::Rgba(if x < 160 { [0, 0, 0, 255] } else { [255; 4] })
            });
            let texture = b.ctx.load_texture(
                "test",
                ColorImage::from_rgba_unmultiplied([320, 180], &p),
                TextureOptions::LINEAR,
            );
            b.picker.picture = Some((p, texture));
            b.picker.length = Some(10.);
            b.quiet();
            b
        }
        /// Keeps the background thread, which has no real file, out of the test.
        fn quiet(&mut self) {
            self.picker.pending = None;
            self.picker.updated = None;
            self.picker.at = Some((self.picker.time * 100.).round() as u64);
        }
        fn show(&mut self, events: Vec<Event>) {
            self.time += 0.5;
            let input = RawInput {
                screen_rect: Some(Rect::from_min_size(Pos2::ZERO, self.size)),
                time: Some(self.time),
                events,
                ..Default::default()
            };
            let (picker, path, style) = (&mut self.picker, &self.path, self.style);
            let changed = &mut self.changed;
            let _ = self.ctx.run(input, |ctx| {
                eframe::egui::CentralPanel::default().show(ctx, |ui| {
                    *changed |= picker.ui(ui, path, style, true, Color32::GREEN);
                });
            });
        }
        /// Picture in the default panel: 8 points of margin, then the largest 16:9.
        fn picture(&self) -> Rect {
            let w = self.size.x - 16.;
            let small = self.size.x < 580.;
            let below = if small { 142. } else { 232. };
            let h = (self.size.y - 16. - below).clamp(if small { 124. } else { 170. }, 460.).min(w * 9. / 16.);
            let size = vec2(16. / 9., 1.) * h.min(w * 9. / 16.);
            Rect::from_center_size(pos2(8. + w / 2., 8. + h / 2.), size)
        }
        fn at(&self, x: f32, y: f32) -> Pos2 {
            self.picture().min + vec2(x, y) * self.picture().size()
        }
        fn button(&mut self, pos: Pos2, pressed: bool) {
            self.show(vec![Event::PointerButton {
                pos,
                button: PointerButton::Primary,
                pressed,
                modifiers: Modifiers::default(),
            }]);
        }
        fn drag(&mut self, from: Pos2, to: Pos2) {
            self.changed = false;
            self.show(vec![Event::PointerMoved(from)]);
            self.button(from, true);
            self.show(vec![Event::PointerMoved(from.lerp(to, 0.5))]);
            self.show(vec![Event::PointerMoved(to)]);
            self.button(to, false);
            self.show(vec![]);
        }
        fn click(&mut self, p: Pos2) {
            self.show(vec![Event::PointerMoved(p)]);
            self.button(p, true);
            self.button(p, false);
            self.show(vec![]);
        }
        fn key(&mut self, key: Key) {
            for pressed in [true, false] {
                self.show(vec![Event::Key {
                    key,
                    physical_key: None,
                    pressed,
                    repeat: false,
                    modifiers: Modifiers::default(),
                }]);
            }
        }
        fn near(&self, i: usize, want: [f64; 4]) {
            let a = self.picker.areas[i];
            for (got, want) in [a.x, a.y, a.w, a.h].into_iter().zip(want) {
                assert!((got - want).abs() < 0.004, "{a:?} is not {want:?}");
            }
        }
    }

    #[test]
    fn areas_are_drawn_moved_and_resized() {
        for size in [vec2(800., 600.), vec2(476., 300.), vec2(1440., 900.)] {
            let mut b = Bench::new();
            b.size = size;
            b.show(vec![]);
            assert_eq!(b.picker.option("blur"), None);
            // Backwards, from the bottom right.
            b.drag(b.at(0.5, 0.6), b.at(0.2, 0.2));
            assert!(b.changed);
            b.near(0, [0.2, 0.2, 0.3, 0.4]);
            b.drag(b.at(0.35, 0.4), b.at(0.55, 0.5));
            b.near(0, [0.4, 0.3, 0.3, 0.4]);
            b.drag(b.at(0.7, 0.7), b.at(0.9, 0.9));
            b.near(0, [0.4, 0.3, 0.5, 0.6]);
            // Over the opposite corner and out of the picture.
            b.drag(b.at(0.9, 0.9), b.at(-0.2, -0.3));
            b.near(0, [0., 0., 0.4, 0.3]);
            // Moving stops at the edge and keeps the size.
            b.drag(b.at(0.2, 0.15), b.at(1.4, 1.4));
            b.near(0, [0.6, 0.7, 0.4, 0.3]);
            assert_eq!(b.picker.areas.len(), 1);
            let text = b.picker.option("black").unwrap();
            assert!(text.starts_with("black:0.6") && !text.contains(';'), "{text}");
        }
    }

    #[test]
    fn areas_are_removed_limited_and_cleared() {
        let mut b = Bench::new();
        b.drag(b.at(0.3, 0.3), b.at(0.3, 0.3) + vec2(30., 2.));
        assert!(b.picker.areas.is_empty(), "a slip is not an area");
        b.click(b.at(0.3, 0.3));
        assert!(b.picker.areas.is_empty());
        b.drag(b.at(0.1, 0.1), b.at(0.3, 0.3));
        b.drag(b.at(0.5, 0.5), b.at(0.7, 0.7));
        assert_eq!(b.picker.selected, Some(1));
        b.click(b.at(0.9, 0.2));
        assert_eq!(b.picker.selected, None);
        b.key(Key::Delete);
        assert_eq!(b.picker.areas.len(), 2, "nothing is selected");
        b.click(b.at(0.2, 0.2));
        b.key(Key::Backspace);
        assert_eq!(b.picker.areas.len(), 1);
        b.near(0, [0.5, 0.5, 0.2, 0.2]);
        // The small button beside the selected area.
        b.click(b.at(0.6, 0.6));
        b.changed = false;
        b.click(b.at(0.7, 0.5) + vec2(20., 11.));
        assert!(b.picker.areas.is_empty() && b.changed);
        for i in 0..MOST + 3 {
            let x = 0.02 + 0.06 * i as f32;
            b.drag(b.at(x, 0.1), b.at(x + 0.04, 0.3));
        }
        assert_eq!(b.picker.areas.len(), MOST);
        assert_eq!(b.picker.option("blur").unwrap().matches(';').count(), MOST - 1);
        let picture = b.picture();
        b.click(pos2(b.size.x - 40., picture.bottom() + 34. + 17. + 9.));
        assert!(b.picker.areas.is_empty(), "clear all");
    }

    #[test]
    fn keys_belong_to_a_focused_text_field() {
        let mut b = Bench::new();
        b.drag(b.at(0.1, 0.1), b.at(0.3, 0.3));
        let ctx = b.ctx.clone();
        let mut text = String::from("name");
        for _ in 0..2 {
            let _ = ctx.run(RawInput::default(), |ctx| {
                eframe::egui::Window::new("t").show(ctx, |ui| ui.text_edit_singleline(&mut text).request_focus());
            });
        }
        assert!(ctx.wants_keyboard_input());
        b.show(vec![Event::Key {
            key: Key::Delete,
            physical_key: None,
            pressed: true,
            repeat: false,
            modifiers: Modifiers::default(),
        }]);
        assert_eq!(b.picker.areas.len(), 1);
    }

    #[test]
    fn scrubbing_keeps_areas_and_another_file_drops_them() {
        let mut b = Bench::new();
        b.drag(b.at(0.1, 0.1), b.at(0.3, 0.3));
        b.changed = false;
        b.click(pos2(200., b.picture().bottom() + 3. + 17.));
        assert!(b.picker.time > 1. && b.picker.time < 5., "{}", b.picker.time);
        assert!(!b.changed);
        b.near(0, [0.1, 0.1, 0.2, 0.2]);
        b.path = "other.mp4".into();
        b.show(vec![]);
        assert_eq!(b.picker.option("blur"), None);
        assert_eq!(b.picker.time, 0.);
    }

    #[test]
    fn preview_covers_the_original() {
        let checks = image::RgbaImage::from_fn(960, 540, |x, y| {
            image::Rgba(if (x / 4 + y / 4) % 2 == 0 { [0, 0, 0, 255] } else { [255; 4] })
        });
        let a = Area { x: 0.1, y: 0.1, w: 0.4, h: 0.3 };
        let patch = averaged(&checks, &a);
        assert!(patch.pixels.len() < 60);
        assert!(patch.pixels.iter().all(|c| c.r().abs_diff(127) < 12), "{:?}", patch.pixels);
        for a in [
            Area { x: 0., y: 0., w: 1., h: 1. },
            Area { x: 0.9999, y: 0.9999, w: 0.0001, h: 0.0001 },
            Area { x: 1., y: 1., w: 0., h: 0. },
        ] {
            assert!(!averaged(&checks, &a).pixels.is_empty());
        }
    }

    #[test]
    fn preview_pictures_come_from_the_clip() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("náhled 1.mp4");
        let made = engine::hidden(Command::new(engine::tool("ffmpeg.exe")))
            .args(["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=360x640:rate=1:duration=3", "-c:v", "libx264"])
            .arg(&path)
            .status()
            .unwrap();
        assert!(made.success());
        let ctx = Context::default();
        let mut picker = Picker::default();
        let start = Instant::now();
        while picker.picture.is_none() {
            assert!(start.elapsed() < Duration::from_secs(20));
            let _ = ctx.run(Default::default(), |ctx| {
                eframe::egui::CentralPanel::default()
                    .show(ctx, |ui| picker.ui(ui, &path, "blur", true, Color32::GREEN));
            });
            thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(picker.picture.as_ref().unwrap().0.dimensions(), (540, 960));
        assert!((picker.length.unwrap() - 3.).abs() < 0.1);
        // Nothing starts after the last frame, so the one before it is used.
        assert!(ffmpeg_frame(&path, 2.95).is_none());
        picker.time = 2.95;
        picker.picture = None;
        while picker.picture.is_none() {
            assert!(start.elapsed() < Duration::from_secs(40));
            let _ = ctx.run(Default::default(), |ctx| {
                eframe::egui::CentralPanel::default()
                    .show(ctx, |ui| picker.ui(ui, &path, "blur", true, Color32::GREEN));
            });
            thread::sleep(Duration::from_millis(20));
        }
        assert_eq!((clock(75.4), clock(3661.)), ("1:15".into(), "1:01:01".into()));
    }
}
