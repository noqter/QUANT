use super::*;
use layout::{green, MUTED, RED, tr};
use image::buffer::ConvertBuffer;
use quant::mac;

pub fn screens(en: bool) -> Vec<(String, String)> {
    monitors()
        .into_iter()
        .enumerate()
        .map(|(i, r)| {
            (
                i.to_string(),
                format!(
                    "{} {} · {} × {}",
                    tr(en, "Obrazovka", "Display"),
                    i + 1,
                    r.right - r.left,
                    r.bottom - r.top
                ),
            )
        })
        .collect()
}

// Never persist a frame unless Save is pressed.
pub fn grab(area: RECT, limit: u32) -> Result<image::RgbImage> {
    if area.right - area.left < 1 || area.bottom - area.top < 1 {
        return Err("Invalid region".into());
    }
    // shortcut: every caller asks for an area inside one display, compose several pictures if that changes.
    let display = mac::displays()
        .into_iter()
        .find(|d| {
            area.left >= d.rect.left
                && area.top >= d.rect.top
                && area.right <= d.rect.right
                && area.bottom <= d.rect.bottom
        })
        .ok_or("Display unavailable")?;
    let img = mac::grab(display.id, area, limit, false).ok_or("Display capture failed")?;
    Ok(image::DynamicImage::ImageRgba8(img).into_rgb8())
}
fn recognize(img: &image::RgbImage, lang: &str) -> Result<String> {
    mac::ocr(&img.convert(), lang)
}
fn portion(r: RECT, uv: Rect) -> RECT {
    let x = |u: f32| r.left + ((r.right - r.left) as f32 * u.clamp(0., 1.)).round() as i32;
    let y = |v: f32| r.top + ((r.bottom - r.top) as f32 * v.clamp(0., 1.)).round() as i32;
    RECT {
        left: x(uv.left()),
        right: x(uv.right()),
        top: y(uv.top()),
        bottom: y(uv.bottom()),
    }
}
struct Still {
    img: image::RgbImage,
    tex: TextureHandle,
    screen: RECT,
    uv: Rect,
    view: region::View,
}
impl Still {
    fn crop(&self) -> image::RgbImage {
        let r = portion(
            RECT {
                left: 0,
                top: 0,
                right: self.img.width() as _,
                bottom: self.img.height() as _,
            },
            self.uv,
        );
        image::imageops::crop_imm(
            &self.img,
            r.left as _,
            r.top as _,
            (r.right - r.left) as _,
            (r.bottom - r.top) as _,
        )
        .to_image()
    }
}
include!("vision_ui.rs");
#[test]
fn negative_monitor_coordinates() {
    let r = portion(
        RECT {
            left: -1920,
            top: -600,
            right: 0,
            bottom: 480,
        },
        Rect::from_min_max(pos2(0.25, 0.5), pos2(1., 1.)),
    );
    assert_eq!((r.left, r.right, r.top, r.bottom), (-1440, 0, -60, 480));
}
#[test]
fn synthetic_ocr() {
    let Some(path) = std::env::var_os("QUANT_OCR_FIXTURE") else {
        return;
    };
    let img = image::open(path).unwrap().to_rgb8();
    assert!(recognize(&img, "auto").unwrap().contains("12345"));
}
