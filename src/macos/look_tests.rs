// Included from look.rs. Checks that text stays readable over liquid glass, also
// above a white window.
use super::*;

fn linear(c: u8) -> f32 {
    let c = c as f32 / 255.;
    if c <= 0.03928 {
        c / 12.92
    } else {
        ((c + 0.055) / 1.055).powf(2.4)
    }
}

fn luminance([r, g, b]: [u8; 3]) -> f32 {
    0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
}

fn contrast(a: [u8; 3], b: [u8; 3]) -> f32 {
    let (x, y) = (luminance(a), luminance(b));
    (x.max(y) + 0.05) / (x.min(y) + 0.05)
}

/// The background over a wallpaper, the way the screen shows it.
fn over(bg: Color32, wall: [u8; 3]) -> [u8; 3] {
    let a = bg.a() as f32 / 255.;
    let [r, g, b, _] = bg.to_srgba_unmultiplied();
    let mix = |c: u8, w: u8| (c as f32 * a + w as f32 * (1. - a)).round() as u8;
    [mix(r, wall[0]), mix(g, wall[1]), mix(b, wall[2])]
}

fn rgb(c: Color32) -> [u8; 3] {
    let [r, g, b, _] = c.to_array();
    [r, g, b]
}

#[test]
fn glass_keeps_text_readable() {
    // The glass of macOS over a white and a black window, measured in the real app.
    for glass in [[114; 3], [0; 3]] {
        let page = over(layout::glass_bg(), glass);
        for (name, text, under) in [
            ("page", TEXT, page),
            ("sidebar", layout::MUTED, over(layout::glass_side(), glass)),
            ("card", layout::MUTED, over(layout::PANEL.gamma_multiply(layout::CARD), page)),
        ] {
            let ratio = contrast(rgb(text), under);
            assert!(ratio >= 4.5, "{name} over {glass:?}: {ratio:.2}");
        }
    }
}

#[test]
fn selected_text_is_visible_on_glass() {
    for glass in [[114; 3], [0; 3]] {
        let card = over(layout::PANEL.gamma_multiply(layout::CARD), over(layout::glass_bg(), glass));
        let field = over(Color32::WHITE.gamma_multiply(layout::SHEEN), card);
        for accent in ACCENTS.map(|[r, g, b]| Color32::from_rgb(r, g, b)).into_iter().chain([DEFAULT_ACCENT]) {
            let under = rgb(layout::marked(accent));
            println!("{under:?} on {field:?}: {:.2}, text {:.2}", contrast(under, field), contrast(rgb(TEXT), under));
            assert!(contrast(rgb(TEXT), under) >= 4.5 && contrast(under, field) >= 1.3);
        }
    }
}
