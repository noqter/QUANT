use crate::{
    engine::{Job, Result, err},
    pictures,
};
use image::{DynamicImage, GenericImageView, imageops::FilterType};
use std::{path::Path, process::Command};

pub const VIDEO: &[&str] = &["speed", "fps", "vsize", "turn", "vcrop", "repeat", "mp4"];
pub const AUDIO: &[&str] = &[
    "normalize",
    "denoise",
    "mono",
    "tempo",
    "bass",
    "fade",
    "silence",
];
pub const IMAGE: &[&str] = &[
    "crop", "effects", "blur", "jpeg", "pixel", "sharpen", "avatar", "border",
];

fn preset<'a>(v: &str, list: &[(&str, &'a str)]) -> Result<&'a str> {
    list.iter()
        .find(|p| p.0 == v)
        .map(|p| p.1)
        .ok_or_else(|| "Neplatná volba.".into())
}
fn number(v: &str, values: &[u32]) -> Result<u32> {
    v.parse()
        .ok()
        .filter(|x| values.contains(x))
        .ok_or_else(|| "Neplatná volba.".into())
}
fn ratio(v: &str) -> Result<(u32, u32)> {
    match v {
        "square" => Ok((1, 1)),
        "wide" => Ok((16, 9)),
        "tall" => Ok((9, 16)),
        "post" => Ok((4, 5)),
        _ => Err("Neplatná volba.".into()),
    }
}
fn rate(v: &str) -> Result<&str> {
    preset(
        v,
        &[
            ("half", "0.5"),
            ("slow", "0.75"),
            ("fast", "1.5"),
            ("double", "2"),
        ],
    )
}

/// Compensates the 5 ms delay of alimiter. FFmpeg 4.4, which Ubuntu 22.04
/// ships, does not have the option.
pub const LATENCY: &str = if cfg!(any(windows, target_os = "macos")) { ":latency=true" } else { "" };
/// Some demuxers report the stream time base as fps. Avoid generating an
/// unbounded number of frames when converting a variable-rate source.
pub(crate) const SOURCE_FPS: &str = "fps='if(between(source_fps,1,120),source_fps,30)'";
// Only constant filter expressions and validated numbers reach FFmpeg.
pub fn filters(job: &Job, cmd: &mut Command) -> Result<()> {
    let v = job.option.as_str();
    if AUDIO.contains(&job.kind.as_str()) {
        let af = match job.kind.as_str() {
            "normalize" => format!("loudnorm=I=-{}:TP=-1.5:LRA=11", number(v, &[14, 16, 19])?),
            "denoise" => {
                let nr = number(v, &[6, 12, 20])?;
                if cfg!(target_os = "macos") {
                    // At 48 kHz afftdn has 1200 samples of latency. Flush its
                    // tail before trimming the delay so the final sound survives.
                    format!("aresample=48000,apad=pad_len=1200,afftdn=nr={nr}:nf=-35:tn=1,atrim=start_sample=1200,asetpts=PTS-STARTPTS")
                } else {
                    format!("afftdn=nr={nr}:nf=-35:tn=1")
                }
            }
            "mono" => preset(
                v,
                &[
                    ("mix", "aformat=channel_layouts=mono"),
                    ("left", "pan=mono|c0=c0"),
                    ("right", "pan=mono|c0=c1"),
                ],
            )?
            .into(),
            "tempo" => format!("atempo={}", rate(v)?),
            "bass" => format!(
                "bass=g={}:f=100,alimiter=limit=0.96:level=false{LATENCY}",
                number(v, &[3, 6, 9])?
            ),
            "fade" => format!("afade=t=in:st=0:d={}", number(v, &[1, 2, 5])?),
            "silence" => format!(
                "silenceremove=start_periods=1:start_duration=0.05:start_threshold=-{0}dB:stop_periods=-1:stop_duration=0.7:stop_threshold=-{0}dB:stop_silence=0.18",
                number(v, &[30, 40, 50])?
            ),
            _ => return Err("Neplatná volba.".into()),
        };
        cmd.args([
            "-map",
            "0:a:0",
            "-vn",
            "-af",
            &af,
            "-ar",
            "48000",
            "-c:a",
            "libmp3lame",
            "-q:a",
            "2",
        ]);
    } else {
        let vf = match job.kind.as_str() {
            "speed" => {
                let r = rate(v)?;
                cmd.args(["-af", &format!("atempo={r}")]);
                if cfg!(target_os = "macos") {
                    // Give the last VFR frame its scaled duration.
                    format!("setpts=(PTS-STARTPTS)/{r},{SOURCE_FPS}")
                } else {
                    format!("setpts=(PTS-STARTPTS)/{r}")
                }
            }
            "fps" => format!("fps={}", number(v, &[24, 30, 50, 60])?),
            "vsize" => format!("scale=-2:{}", number(v, &[480, 720, 1080, 1440])?),
            "turn" => preset(
                v,
                &[
                    ("left", "transpose=cclock"),
                    ("right", "transpose=clock"),
                    ("half", "hflip,vflip"),
                    ("mirror", "hflip"),
                ],
            )?
            .into(),
            "vcrop" => {
                let (a, b) = ratio(v)?;
                format!("crop='min(iw,ih*{a}/{b})':'min(ih,iw*{b}/{a})'")
            }
            "repeat" | "mp4" => "null".into(),
            _ => return Err("Neplatná volba.".into()),
        };
        cmd.args([
            "-map",
            "0:V:0",
            "-map",
            "0:a:0?",
            "-vf",
            &format!("{vf},pad=ceil(iw/2)*2:ceil(ih/2)*2"),
            "-c:v",
            "libx264",
            "-preset",
            "veryfast",
            "-threads",
            "4",
            "-crf",
            "19",
            "-pix_fmt",
            "yuv420p",
            "-c:a",
            "aac",
            "-b:a",
            "192k",
            "-movflags",
            "+faststart",
        ]);
    }
    Ok(())
}
pub fn loops(v: &str) -> Result<String> {
    Ok((number(v, &[2, 3, 5])? - 1).to_string())
}
pub fn picture(job: &Job, path: &Path) -> Result<()> {
    let img = pictures::read(Path::new(&job.source), |size, _, _| {
        size * if job.kind == "sharpen" { 10. } else { 3. }
    })?;
    let (w, h) = img.dimensions();
    let v = job.option.as_str();
    let out = match job.kind.as_str() {
        "crop" => {
            let (a, b) = ratio(v)?;
            let x = w.min(h * a / b).max(1);
            let y = h.min(w * b / a).max(1);
            img.crop_imm((w - x) / 2, (h - y) / 2, x, y)
        }
        "effects" => match v {
            "gray" => img.grayscale(),
            "warm" => img.huerotate(-12).adjust_contrast(10.),
            "negative" => {
                let mut p = img;
                p.invert();
                p
            }
            _ => return Err("Neplatná volba.".into()),
        },
        "blur" => img.blur(number(v, &[2, 5, 10])? as f32),
        "jpeg" => {
            let quality = number(v, &[55, 75, 90])? as u8;
            let file = std::fs::File::create(path).map_err(err)?;
            let mut canvas = image::RgbImage::from_pixel(w, h, image::Rgb([255; 3]));
            for (x, y, p) in img.pixels() {
                let a = p[3] as u16;
                canvas.put_pixel(
                    x,
                    y,
                    image::Rgb(std::array::from_fn(|i| {
                        ((p[i] as u16 * a + 255 * (255 - a) + 127) / 255) as u8
                    })),
                );
            }
            return image::codecs::jpeg::JpegEncoder::new_with_quality(file, quality)
                .encode_image(&canvas)
                .map_err(err);
        }
        "pixel" => {
            let k = number(v, &[6, 12, 24])?;
            img.resize_exact((w / k).max(1), (h / k).max(1), FilterType::Triangle)
                .resize_exact(w, h, FilterType::Nearest)
        }
        "sharpen" => img.unsharpen(number(v, &[1, 2, 4])? as f32, 5),
        "avatar" => {
            let n = number(v, &[128, 256, 512])?;
            let edge = w.min(h);
            let mut p = img
                .crop_imm((w - edge) / 2, (h - edge) / 2, edge, edge)
                .resize_exact(n, n, FilterType::Lanczos3)
                .to_rgba8();
            for (x, y, c) in p.enumerate_pixels_mut() {
                let d = (x as f32 + 0.5 - n as f32 / 2.).hypot(y as f32 + 0.5 - n as f32 / 2.);
                c[3] = (c[3] as f32 * (n as f32 / 2. + 0.5 - d).clamp(0., 1.)) as u8;
            }
            DynamicImage::ImageRgba8(p)
        }
        "border" => {
            let k = number(v, &[8, 16, 32])?;
            let mut p = image::RgbaImage::from_pixel(w + 2 * k, h + 2 * k, image::Rgba([255; 4]));
            image::imageops::overlay(&mut p, &img, k.into(), k.into());
            DynamicImage::ImageRgba8(p)
        }
        _ => return Err("Neplatná volba.".into()),
    };
    pictures::save(out, path, "png")
}
