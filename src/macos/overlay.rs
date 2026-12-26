//! Independent, non-interactive windows for recording time and translated captions.
use super::*;
use quant::mac::{Label, LabelLook};

pub fn elapsed(n: u64) -> String {
    format!("{:02}:{:02}:{:02}", n / 3600, n / 60 % 60, n % 60)
}
/// Space for the menu bar. A display with a notch has the highest one.
const TOP: i32 = 44;
pub struct Banner {
    label: Label,
    last: String,
    left: bool,
    alpha: u8,
}
impl Banner {
    pub fn new() -> Self {
        Self {
            label: Label::new(),
            last: String::new(),
            left: false,
            alpha: 232,
        }
    }
    /// `corner`: 0 top right, 1 top left, 2 bottom right, 3 bottom left.
    pub fn badge(&mut self, label: &str, style: isize, monitor: RECT, corner: usize, alpha: u8) {
        self.left = corner % 2 == 1;
        self.alpha = alpha;
        self.show(label, style, monitor, corner < 2)
    }
    /// `style`: 0 caption, 1 recording, 2 clips, 3 notice.
    pub fn show(&mut self, label: &str, style: isize, monitor: RECT, at_top: bool) {
        let signature = format!(
            "{style}:{at_top}:{}:{}:{}:{}:{label}",
            self.left, self.alpha, monitor.left, monitor.top
        );
        if self.last == signature {
            return;
        }
        self.last = signature;
        if label.is_empty() {
            self.label.hide();
            return;
        }
        let look = LabelLook {
            rect: place(style, monitor, at_top, self.left),
            back: if style == 1 { 0x5a2024 } else { 0x101519 },
            color: if style == 2 { 0x62ebac } else { 0xffffff },
            size: if style == 0 { 21. } else { 16. },
            alpha: self.alpha as f32 / 255.,
            lines: style == 0,
            captured: false,
        };
        self.label.show(label, &look);
    }
}
fn place(style: isize, monitor: RECT, at_top: bool, left: bool) -> RECT {
    let w = (monitor.right - monitor.left - 32).clamp(
        120,
        match style {
            0 => 800,
            3 => 400,
            _ => 186,
        },
    );
    let h = if style == 0 { 92 } else { 36 };
    let x = if matches!(style, 0 | 3) {
        (monitor.left + monitor.right - w) / 2
    } else if left {
        monitor.left + 18
    } else {
        monitor.right - w - 18
    };
    let y = if at_top {
        monitor.top + TOP + if style == 0 { 18 } else { 0 }
    } else {
        monitor.bottom - h - 56
    };
    RECT { left: x, top: y, right: x + w, bottom: y + h }
}
/// Recording badge, clip badge, English, monitor, corner and opacity.
pub type Badge = (bool, bool, bool, u32, usize, u8);
pub fn watch(app: AppHandle, settings: Arc<Mutex<Badge>>) {
    std::thread::spawn(move || {
        let mut badge = None;
        while !app.quit.load(SeqCst) {
            let v = app.hub.view();
            let (rec, clips, en, monitor, corner, alpha) = *settings.lock().unwrap();
            let label = if rec && v.recording {
                format!("REC   {}", elapsed(v.elapsed))
            } else if clips && v.replay {
                format!("{}   {} s", layout::tr(en, "KLIPY", "CLIPS"), v.buffered)
            } else {
                String::new()
            };
            if label.is_empty() {
                badge = None
            } else {
                let screens = monitors();
                if let Some(&screen) = screens.get(monitor as usize).or_else(|| screens.first()) {
                    badge.get_or_insert_with(Banner::new).badge(
                        &label,
                        if v.recording && rec { 1 } else { 2 },
                        screen,
                        corner,
                        alpha,
                    );
                }
            }
            std::thread::sleep(Duration::from_millis(if badge.is_some() {
                160
            } else {
                650
            }));
        }
    });
}
#[test]
fn timer_keeps_hours() {
    assert_eq!(elapsed(7324), "02:02:04");
}
#[test]
fn badges_stay_on_their_display() {
    let screen = RECT { left: -1920, top: 100, right: 0, bottom: 1180 };
    for style in 0..4 {
        for (top, left) in [(true, true), (true, false), (false, true), (false, false)] {
            let r = place(style, screen, top, left);
            assert!(r.left >= screen.left && r.right <= screen.right, "{r:?}");
            assert!(r.top >= screen.top + TOP && r.bottom <= screen.bottom, "{r:?}");
        }
    }
}
