//! The strip under a video while trimming: pictures of the whole file, a handle at each
//! end of the part to keep and the playhead.
use super::*;
use eframe::egui::CornerRadius;
use layout::{BG, field_bg, green, tr};

const PICTURES: usize = 24;
const HANDLE: f32 = 13.;
/// The shortest part `engine::trim` accepts, in seconds.
const SHORTEST: f64 = 0.5;

#[derive(Default)]
pub struct Cut {
    pub start: f64,
    pub end: f64,
    /// Distance from the edge to the point where the mouse holds a handle.
    hold: f32,
    pictures: Vec<Option<TextureHandle>>,
    loading: Option<mpsc::Receiver<(usize, ColorImage)>>,
}
impl Cut {
    #[cfg(test)]
    pub fn demo() -> Self {
        Self { start: 4., end: 21., ..Default::default() }
    }
    /// Reads the pictures in the background, once. Closing the preview stops it.
    pub fn load(&mut self, file: &Path, ctx: &Context) {
        if !self.pictures.is_empty() {
            return;
        }
        self.pictures = vec![None; PICTURES];
        let (tx, rx) = mpsc::channel();
        let (file, ctx) = (file.to_owned(), ctx.clone());
        std::thread::spawn(move || {
            quant::mac::player::strip(&file, PICTURES, 120, |i, size, rgba| {
                let sent = tx.send((i, ColorImage::from_rgba_unmultiplied(size, rgba))).is_ok();
                ctx.request_repaint();
                sent
            })
        });
        self.loading = Some(rx);
    }
    /// Draws the strip and moves the handles. Returns the time the video should show.
    pub fn timeline(&mut self, ui: &mut Ui, en: bool, area: Rect, duration: f64, pos: f64) -> Option<f64> {
        if let Some(rx) = &self.loading {
            for (i, picture) in rx.try_iter() {
                self.pictures[i] = Some(ui.ctx().load_texture("timeline", picture, TextureOptions::LINEAR));
            }
        }
        let rail = area.shrink2(vec2(HANDLE, 0.));
        let x = |t: f64| rail.left() + rail.width() * (t / duration.max(0.01)).clamp(0., 1.) as f32;
        let at = |x: f32| ((x - rail.left()) / rail.width()).clamp(0., 1.) as f64 * duration;
        let mut show = None;
        let seek = ui
            .interact(rail, ui.id().with("timeline"), Sense::click_and_drag())
            .on_hover_cursor(CursorIcon::PointingHand);
        if (seek.clicked() || seek.dragged())
            && let Some(p) = seek.interact_pointer_pos()
        {
            show = Some(at(p.x));
        }
        let mut glow = [0.; 2];
        for last in [false, true] {
            let edge = x(if last { self.end } else { self.start });
            let r = Rect::from_x_y_ranges(if last { edge..=edge + HANDLE } else { edge - HANDLE..=edge }, area.y_range());
            // Easier to hit from the outside. Inside it would cover a short part.
            let grab = ui
                .interact(r.expand2(vec2(4., 3.)), ui.id().with(("handle", last)), Sense::drag())
                .on_hover_cursor(CursorIcon::ResizeHorizontal);
            if let Some(p) = grab.interact_pointer_pos() {
                if grab.drag_started() {
                    self.hold = p.x - edge;
                }
                if grab.dragged() {
                    let t = at(p.x - self.hold);
                    if last {
                        self.end = t.max(self.start + SHORTEST).min(duration);
                        // The end itself is one frame after the last picture.
                        show = Some((self.end - 0.04).max(self.start));
                    } else {
                        self.start = t.min(self.end - SHORTEST).max(0.);
                        show = Some(self.start);
                    }
                }
            }
            glow[last as usize] = controls::hover(ui.ctx(), grab.id, grab.hovered() || grab.dragged());
            let value = if last { self.end } else { self.start };
            grab.widget_info(|| {
                WidgetInfo::slider(true, value, if last { tr(en, "Konec výřezu", "End of the trim") } else { tr(en, "Začátek výřezu", "Start of the trim") })
            });
        }
        let p = ui.painter().with_clip_rect(area.expand(4.));
        p.rect_filled(area, 8, field_bg());
        // Pictures keep their shape, so a wider window shows more of them.
        let ratio = self.pictures.iter().flatten().next().map_or(16. / 9., |t| t.aspect_ratio());
        let wide = (area.height() * ratio).max(8.);
        for k in 0..(rail.width() / wide).ceil() as usize {
            let tile = Rect::from_min_size(rail.min + vec2(k as f32 * wide, 0.), vec2(wide, area.height()));
            let near = ((tile.center().x - rail.left()) / rail.width() * PICTURES as f32) as usize;
            let known = &self.pictures[..self.pictures.len().min(near + 1)];
            let Some(picture) = known.iter().rev().flatten().next() else { continue };
            let seen = tile.intersect(rail);
            let uv = Rect::from_min_max(Pos2::ZERO, pos2(seen.width() / wide, 1.));
            p.image(picture.id(), seen, uv, Color32::WHITE);
        }
        let keep = Rect::from_x_y_ranges(x(self.start)..=x(self.end), area.y_range());
        for out in [rail.with_max_x(keep.left()), rail.with_min_x(keep.right())] {
            p.rect_filled(out, 0, Color32::from_black_alpha(165));
        }
        let color = |last: usize| green().lerp_to_gamma(Color32::WHITE, 0.35 * glow[last]);
        for y in [area.top() + 1.5, area.bottom() - 1.5] {
            p.hline(keep.x_range(), y, Stroke::new(3_f32, green()));
        }
        let (left, right) = (keep.left() - HANDLE, keep.right() + HANDLE);
        for (i, r, corners) in [
            (0, keep.with_max_x(keep.left()).with_min_x(left), CornerRadius { nw: 8, sw: 8, ne: 0, se: 0 }),
            (1, keep.with_min_x(keep.right()).with_max_x(right), CornerRadius { nw: 0, sw: 0, ne: 8, se: 8 }),
        ] {
            p.rect_filled(r, corners, color(i));
            p.vline(r.center().x, r.center().y - 8.0..=r.center().y + 8., Stroke::new(2_f32, BG.gamma_multiply(0.75)));
        }
        let head = x(show.unwrap_or(pos));
        p.vline(head, area.top() - 3.0..=area.bottom() + 3., Stroke::new(4_f32, Color32::from_black_alpha(130)));
        p.vline(head, area.top() - 3.0..=area.bottom() + 3., Stroke::new(2_f32, Color32::WHITE));
        show
    }
}

#[test]
fn handles_follow_the_mouse_and_never_cross() {
    let ctx = Context::default();
    let area = Rect::from_min_size(pos2(0., 0.), vec2(300. + 2. * HANDLE, 50.));
    let mut cut = Cut { end: 30., ..Default::default() };
    let frame = |cut: &mut Cut, x: f32, press: Option<bool>| {
        let at = pos2(x, 25.);
        let mut events = vec![eframe::egui::Event::PointerMoved(at)];
        if let Some(pressed) = press {
            events.push(eframe::egui::Event::PointerButton { pos: at, button: PointerButton::Primary, pressed, modifiers: Default::default() });
        }
        let input = RawInput { screen_rect: Some(area.expand(50.)), events, ..Default::default() };
        let mut show = None;
        let _ = ctx.run(input, |ctx| {
            CentralPanel::default().show(ctx, |ui| show = cut.timeline(ui, true, area, 30., 9.));
        });
        show
    };
    // Ten points are one second. The handle does not jump to the mouse.
    let left = HANDLE - 4.;
    frame(&mut cut, left, None);
    frame(&mut cut, left, Some(true));
    assert_eq!(cut.start, 0.);
    let shown = frame(&mut cut, left + 100., None).unwrap();
    assert!((cut.start - 10.).abs() < 0.01 && shown == cut.start, "{}", cut.start);
    frame(&mut cut, 900., None);
    assert_eq!((cut.start, cut.end), (29.5, 30.));
    frame(&mut cut, left + 50., None);
    frame(&mut cut, left + 50., Some(false));
    let right = HANDLE + 300. + 4.;
    frame(&mut cut, right, None);
    frame(&mut cut, right, Some(true));
    frame(&mut cut, right - 100., None);
    frame(&mut cut, right - 100., Some(false));
    assert!((cut.start - 5.).abs() < 0.01 && (cut.end - 20.).abs() < 0.01, "{} {}", cut.start, cut.end);
    // A click between them only moves the video.
    frame(&mut cut, HANDLE + 120., None);
    frame(&mut cut, HANDLE + 120., Some(true));
    let shown = frame(&mut cut, HANDLE + 120., Some(false)).unwrap();
    assert!((shown - 12.).abs() < 0.01 && (cut.end - 20.).abs() < 0.01);
}
