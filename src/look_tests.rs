// Included from look.rs. Checks that the glass background keeps the text
// readable, also over a light wallpaper.
use super::*;
use layout::MUTED;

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
    let [r, g, b, _] = bg.to_array();
    let mix = |c: u8, w: u8| (c as f32 * a + w as f32 * (1. - a)).round() as u8;
    [mix(r, wall[0]), mix(g, wall[1]), mix(b, wall[2])]
}

fn rgb(c: Color32) -> [u8; 3] {
    let [r, g, b, _] = c.to_array();
    [r, g, b]
}

#[test]
fn glass_background_keeps_text_readable() {
    let bg = layout::glass_bg();
    for wall in [[255, 255, 255], [240, 240, 240], [0, 0, 0]] {
        let under = over(bg, wall);
        assert!(
            contrast(rgb(TEXT), under) >= 7.0,
            "main text {wall:?}: {:.2}",
            contrast(rgb(TEXT), under)
        );
        assert!(
            contrast(rgb(MUTED), under) >= 4.5,
            "muted text {wall:?}: {:.2}",
            contrast(rgb(MUTED), under)
        );
    }
}
