//! Window sizes of both layouts and the edges that change them.
//!
//! QUANT draws its own frame. macOS still resizes the window at its edges, with its
//! own cursors, limits and tiling.
use super::*;

/// An edge is being dragged. Nothing is written to disk until it is released.
pub static ACTIVE: AtomicBool = AtomicBool::new(false);
/// Width of the edge that can be grabbed, in points.
pub const EDGE: i32 = 6;

/// Below this width a free window shows the small layout.
pub const NARROW: f32 = 580.;

/// Smallest and largest window. Compact stays one narrow column that fits beside
/// a game. Expanded always has room for two columns of tools. A free window has
/// any size and picks its layout by width.
pub fn limits(compact: bool, free: bool) -> (Vec2, Vec2) {
    if free {
        (vec2(476., 300.), Vec2::INFINITY)
    } else if compact {
        (vec2(476., 300.), vec2(560., 760.))
    } else {
        (vec2(820., 480.), Vec2::INFINITY)
    }
}
pub fn fit(compact: bool, free: bool, size: impl Into<Vec2>) -> Vec2 {
    let (min, max) = limits(compact, free);
    size.into().max(min).min(max)
}
/// Follows drags at the edges of the window. Call it on the main thread.
pub fn attach(hwnd: isize, ctx: &Context) {
    let ctx = ctx.clone();
    quant::mac::window_attach(hwnd, move |active| {
        ACTIVE.store(active, SeqCst);
        // One more frame saves the final size and position.
        ctx.request_repaint();
    });
}
impl App {
    /// The corner to drag. The page itself fades in when the width changes the layout.
    pub(super) fn free_window(&self, ctx: &Context) {
        let p = ctx.layer_painter(LayerId::new(eframe::egui::Order::Foreground, Id::new("free")));
        let screen = ctx.input(|i| i.screen_rect());
        if ctx.input(|i| i.viewport().maximized.unwrap_or(false)) {
            return;
        }
        let at = screen.max - vec2(4., 4.);
        for d in [4., 8.] {
            p.line_segment(
                [at - vec2(d, 0.), at - vec2(0., d)],
                Stroke::new(1.0_f32, Color32::from_rgb(92, 92, 102)),
            );
        }
    }
    /// Hands the limits to macOS after a mode or scale change.
    pub(super) fn limit_window(&mut self, ctx: &Context) {
        let now = (self.p.compact, self.p.free_size, ctx.pixels_per_point());
        if self.limits == Some(now) {
            return;
        }
        self.limits = Some(now);
        let (min, max) = limits(self.p.compact, self.p.free_size);
        ctx.send_viewport_cmd(ViewportCommand::MinInnerSize(min));
        ctx.send_viewport_cmd(ViewportCommand::MaxInnerSize(max));
        // Maximizing would leave Compact stuck at its limit in a corner.
        ctx.send_viewport_cmd(ViewportCommand::EnableButtons {
            close: true,
            minimized: true,
            maximize: !self.p.compact || self.p.free_size,
        });
    }
}

#[test]
fn both_modes_keep_their_purpose() {
    let (_, compact) = limits(true, false);
    let (expanded, _) = limits(false, false);
    assert!(compact.x < 580. && expanded.x > compact.x);
    // Old or damaged preferences are brought back into range.
    assert_eq!(fit(false, false, [476., 300.]), expanded);
    assert_eq!(fit(false, false, [1300., 900.]), vec2(1300., 900.));
    assert_eq!(fit(true, false, [2000., 2000.]), compact);
    // A free window keeps the sizes between them.
    assert_eq!(fit(false, true, [700., 420.]), vec2(700., 420.));
    assert_eq!(fit(true, true, [100., 100.]), vec2(476., 300.));
}
