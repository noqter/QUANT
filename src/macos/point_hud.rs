//! Click-through feedback on the picker thread. Never takes focus or captures input.
use quant::mac::{Label, LabelLook, POINT, RECT};

pub struct Hud {
    label: Label,
    last: Option<(i32, i32, usize, bool)>,
}
impl Hud {
    pub fn new() -> Self {
        Self { label: Label::new(), last: None }
    }
    pub fn update(&mut self, p: POINT, count: usize, saved: bool, en: bool, stop: &str) {
        let state = (p.x, p.y, count, saved);
        if self.last == Some(state) {
            return;
        }
        self.last = Some(state);
        let label = match (saved, en) {
            (true, true) => "Saved",
            (true, false) => "Uloženo",
            (false, true) => "F7 Add",
            (false, false) => "F7 Přidat",
        };
        let end = format!("{stop} {}", if en { "Done" } else { "Konec" });
        let text = format!(
            "{label}   ·   {count}/100   ·   {}, {}   ·   {end}",
            p.x, p.y
        );
        let screens = crate::app::monitors();
        let Some(r) = screens
            .iter()
            .find(|r| (r.left..r.right).contains(&p.x) && (r.top..r.bottom).contains(&p.y))
            .or(screens.first())
        else {
            return;
        };
        let (w, b) = (366, 38);
        let x = (p.x + 18).clamp(r.left, (r.right - w).max(r.left));
        let y = if p.y + 24 + b > r.bottom {
            p.y - 16 - b
        } else {
            p.y + 24
        };
        let look = LabelLook {
            rect: RECT { left: x, top: y, right: x + w, bottom: y + b },
            back: if saved { 0x215738 } else { 0x181820 },
            color: if saved { 0xffffff } else { 0x60e5a0 },
            size: 16.,
            alpha: 0.97,
            lines: false,
            captured: true,
        };
        self.label.show(&text, &look);
    }
}
