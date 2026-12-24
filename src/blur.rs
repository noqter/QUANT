//! Covers chosen areas of a finished video, shared by both apps. The picture
//! under an area is replaced in every saved frame, not hidden by a layer.
use crate::engine::{Job, Result, err, run, tool};
use std::{
    fmt::Write,
    path::{Path, PathBuf},
    process::Command,
    sync::atomic::AtomicBool,
};

mod picker;
pub use picker::Picker;

/// More areas than this make one long filter graph and a crowded preview.
pub const MOST: usize = 12;

/// Part of the frame, in fractions from 0 to 1 of its width and height.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Area {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

/// The job option: a style (`blur` or `black`) and its areas, for example
/// `blur:0.1,0.2,0.3,0.1;0.5,0.5,0.2,0.2`.
pub fn option(style: &str, areas: &[Area]) -> String {
    let list: Vec<_> = areas
        .iter()
        .map(|a| format!("{:.5},{:.5},{:.5},{:.5}", a.x, a.y, a.w, a.h))
        .collect();
    format!("{style}:{}", list.join(";"))
}

/// `true` for the black box, and the areas. Anything unclear is an error, so a
/// job can never finish with an area silently left out.
fn parse(option: &str) -> Result<(bool, Vec<Area>)> {
    let bad = || "Neplatná volba.".to_string();
    let (style, list) = option.split_once(':').ok_or_else(bad)?;
    let black = match style {
        "blur" => false,
        "black" => true,
        _ => return Err(bad()),
    };
    let mut areas = Vec::new();
    for part in list.split(';') {
        let n = part
            .split(',')
            .map(|v| v.trim().parse::<f64>().ok().filter(|v| (0.0..=1.0).contains(v)))
            .collect::<Option<Vec<_>>>()
            .ok_or_else(bad)?;
        let [x, y, w, h] = n[..] else {
            return Err(bad());
        };
        // `option` rounds each number, so a sum may end just above 1.
        if w <= 0. || h <= 0. || x + w > 1.0001 || y + h > 1.0001 {
            return Err(bad());
        }
        areas.push(Area { x, y, w, h });
    }
    if areas.len() > MOST {
        return Err(bad());
    }
    Ok((black, areas))
}

fn ffmpeg(src: &Path) -> Command {
    let mut c = Command::new(tool("ffmpeg.exe"));
    c.args(["-hide_banner", "-nostdin", "-v", "error", "-n", "-protocol_whitelist", "file,pipe", "-i"])
        .arg(src);
    c
}

/// The size of a decoded frame. Unlike the size in the file header it includes
/// the rotation that players and FFmpeg's own filters apply.
fn frame_size(src: &Path, dir: &Path, cancel: &AtomicBool) -> Result<(u32, u32)> {
    let still = dir.join("size.png");
    let mut c = ffmpeg(src);
    c.args(["-map", "0:V:0", "-frames:v", "1", "-an", "-update", "1"]).arg(&still);
    run(c, dir, cancel)?;
    let size = image::image_dimensions(&still).map_err(err)?;
    let _ = std::fs::remove_file(still);
    Ok(size)
}

/// Left, top, width and height in pixels of a `fw` by `fh` frame. Grows the area
/// to even pixels, because colour is stored for pairs of pixels, and by 2 more.
fn pixels(a: &Area, fw: u32, fh: u32) -> (u32, u32, u32, u32) {
    let span = |from: f64, size: f64, max: u32| {
        let start = (((from * max as f64) as u32) & !1).saturating_sub(2);
        let end = (((from + size) * max as f64).ceil() as u32).div_ceil(2) * 2 + 2;
        // Tiny areas and areas on the edge still get a whole patch.
        let end = end.min(max);
        (start.min(max - 2), end.max(2) - start.min(max - 2))
    };
    let (x, w) = span(a.x, a.w, fw);
    let (y, h) = span(a.y, a.h, fh);
    (x, y, w, h)
}

/// Paints every area black first and only then lays the blurred patches on top.
/// If a patch were ever missing or see-through, black would show, not the picture.
fn graph(black: bool, areas: &[Area], w: u32, h: u32) -> String {
    let (fw, fh) = (w.next_multiple_of(2), h.next_multiple_of(2));
    let areas: Vec<_> = areas.iter().map(|a| pixels(a, fw, fh)).collect();
    // A recording can change its size midway. Areas are fractions, so bring every
    // frame to one size before placing them.
    let mut g = format!("[0:V:0]scale={w}:{h},format=yuv420p");
    if (fw, fh) != (w, h) {
        let _ = write!(g, ",pad={fw}:{fh}");
    }
    if !black {
        let _ = write!(g, ",split={}[base]", areas.len() + 1);
        for i in 0..areas.len() {
            let _ = write!(g, "[in{i}]");
        }
        g += ";[base]null";
    }
    for (x, y, w, h) in &areas {
        let _ = write!(g, ",drawbox=x={x}:y={y}:w={w}:h={h}:color=black:t=fill");
    }
    if !black {
        g += "[v0]";
        for (i, &(x, y, w, h)) in areas.iter().enumerate() {
            // Only a few average colours of the area survive. The rest is smoothing.
            let (cw, ch) = cells(w, h, fh);
            // One step from thousands of pixels to a few is too much for swscale.
            let (mw, mh) = (w.min(cw * 32), h.min(ch * 32));
            let _ = write!(
                g,
                ";[in{i}]crop={w}:{h}:{x}:{y},scale={mw}:{mh}:flags=area,scale={cw}:{ch}:flags=area,\
                 scale={}:{}:flags=neighbor,gblur=sigma=8,scale={w}:{h}:flags=bicubic,format=yuv420p[p{i}];\
                 [v{i}][p{i}]overlay={x}:{y}:format=yuv420[v{}]",
                cw * 16,
                ch * 16,
                i + 1
            );
        }
        let _ = write!(g, ";[v{}]null", areas.len());
    }
    g + "[out]"
}

pub(crate) fn video(job: &Job, dir: &Path, stem: &str, cancel: &AtomicBool) -> Result<PathBuf> {
    let (black, areas) = parse(&job.option)?;
    let src = Path::new(&job.source);
    let (w, h) = frame_size(src, dir, cancel)?;
    if w < 16 || h < 16 {
        return Err("Neplatná volba.".into());
    }
    let file = dir.join(format!("{stem} - blurred.mp4"));
    let mut c = ffmpeg(src);
    c.arg("-filter_complex").arg(graph(black, &areas, w, h)).args([
        "-map", "[out]", "-map", "0:a?",
        // Titles, chapters, captions and cover pictures could show what the areas hide.
        "-map_metadata", "-1", "-map_metadata:s", "-1", "-map_chapters", "-1", "-sn", "-dn",
        "-c:v", "libx264", "-preset", "veryfast", "-crf", "18", "-pix_fmt", "yuv420p",
        "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart",
    ])
    .arg(&file);
    run(c, dir, cancel)?;
    Ok(file)
}

/// Columns and rows left of an area of `w` by `h` pixels in a frame `frame_h` pixels high.
pub(crate) fn cells(w: u32, h: u32, frame_h: u32) -> (u32, u32) {
    let cell = (w.min(h) as f32 / 3.).max(frame_h as f32 / 18.);
    let n = |v: u32| ((v as f32 / cell).round() as u32).max(1);
    (n(w), n(h))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    const LIVE: AtomicBool = AtomicBool::new(false);
    /// Moving black and white squares of 4 pixels, the detail that has to disappear.
    const SQUARES: &str = "geq=lum='16+219*mod(floor(X/4)+floor(Y/4)+N,2)':cb=128:cr=128";

    fn ff(args: &[&str], out: &Path) {
        let mut c = Command::new(tool("ffmpeg.exe"));
        c.args(["-nostdin", "-v", "error", "-y"]).args(args).arg(out);
        let done = crate::engine::hidden(c).output().unwrap();
        assert!(done.status.success(), "{}", String::from_utf8_lossy(&done.stderr));
    }
    fn source(dir: &Path, name: &str, size: &str) -> PathBuf {
        let out = dir.join(name);
        let input = format!("nullsrc=size={size}:rate=10:duration=1,format=yuv444p,{SQUARES}");
        ff(&["-f", "lavfi", "-i", &input, "-c:v", "libx264", "-crf", "8"], &out);
        out
    }
    fn probe(file: &Path, entries: &str) -> String {
        let out = Command::new(tool("ffprobe.exe"))
            .args(["-v", "error", "-show_entries", entries, "-of", "csv=p=0"])
            .arg(file)
            .output()
            .unwrap();
        String::from_utf8_lossy(&out.stdout).trim().into()
    }
    /// Every frame as brightness, scaled to `w` by `h`.
    fn frames(file: &Path, w: usize, h: usize) -> Vec<Vec<u8>> {
        let raw = tempfile::NamedTempFile::new().unwrap();
        ff(
            &[
                "-i", file.to_str().unwrap(), "-map", "0:V:0", "-vf",
                &format!("scale={w}:{h}:flags=neighbor,format=gray"), "-f", "rawvideo",
            ],
            raw.path(),
        );
        fs::read(raw.path()).unwrap().chunks_exact(w * h).map(<[u8]>::to_vec).collect()
    }
    /// Mean difference between neighbouring pixels inside a rectangle.
    fn detail(f: &[u8], w: usize, (x0, y0, x1, y1): (usize, usize, usize, usize)) -> f64 {
        let (mut sum, mut n) = (0u64, 0u64);
        for y in y0..y1 {
            for x in x0 + 1..x1 {
                sum += f[y * w + x].abs_diff(f[y * w + x - 1]) as u64;
                n += 1;
            }
        }
        sum as f64 / n.max(1) as f64
    }
    fn cover(src: &Path, style: &str, areas: &[Area], dir: &Path) -> PathBuf {
        let job = Job { kind: "vblur".into(), source: src.to_str().unwrap().into(), option: option(style, areas) };
        let work = tempfile::tempdir_in(dir).unwrap();
        let out = video(&job, work.path(), "clip", &LIVE).unwrap();
        let kept = dir.join(format!("{style}-{}.mp4", work.path().file_name().unwrap().to_string_lossy()));
        fs::rename(out, &kept).unwrap();
        kept
    }
    /// Looks at every saved frame, never at a sample of them.
    fn assert_hidden(out: &Path, style: &str, areas: &[Area], (w, h): (usize, usize), count: Option<usize>) {
        let list = frames(out, w, h);
        assert!(!list.is_empty());
        if let Some(n) = count {
            assert_eq!(list.len(), n);
        }
        for (n, f) in list.iter().enumerate() {
            for a in areas {
                let at = |v: f64, max: usize| ((v * max as f64) as usize).min(max);
                let r = (at(a.x, w), at(a.y, h), at(a.x + a.w, w).max(at(a.x, w) + 2), at(a.y + a.h, h).max(at(a.y, h) + 1));
                let left = detail(f, w, r);
                // Compression spreads a little of the surroundings into a few pixels.
                let most = if r.2 - r.0 < 8 { 8. } else { 3. };
                assert!(left < most, "{style} frame {n} {a:?} still has detail {left}");
                if style == "black" {
                    let top = (r.1..r.3).flat_map(|y| &f[y * w + r.0..y * w + r.2]).max().unwrap();
                    assert!(*top < 40, "{style} frame {n} {a:?} is not black: {top}");
                }
            }
        }
    }
    fn area(x: f64, y: f64, w: f64, h: f64) -> Area {
        Area { x, y, w, h }
    }

    #[test]
    fn options() {
        let list = [area(0., 0., 1., 1.), area(0.33333, 0.66667, 0.66667, 0.33333)];
        assert_eq!(parse(&option("black", &list)).unwrap(), (true, list.to_vec()));
        assert!(!parse("blur:0.1,0.2,0.3,0.1").unwrap().0);
        let many = |n| option("blur", &vec![area(0.1, 0.1, 0.1, 0.1); n]);
        assert_eq!(parse(&many(MOST)).unwrap().1.len(), MOST);
        for bad in [
            "", "blur", "blur:", "black:;", "soft:0,0,1,1", "blur:0,0,1", "blur:0,0,1,1,1", "blur:0,0,0,1",
            "blur:0,0,1,0", "blur:-0.1,0,1,1", "blur:0.5,0,0.6,1", "blur:0,0.5,1,0.6", "blur:nan,0,1,1",
            "blur:0,0,inf,1", "blur:a,0,1,1", "blur:0,0,1,1;", "blur:0,0,1,1;0,0,2,1", "blur:0,0,1,1[x];null",
            &many(MOST + 1),
        ] {
            assert!(parse(bad).is_err(), "{bad} was accepted");
        }
    }
    #[test]
    fn boxes_only_grow() {
        for (fw, fh) in [(16, 16), (322, 242), (1920, 1080), (3840, 2160)] {
            for a in [
                area(0., 0., 1., 1.), area(0.999, 0.999, 0.001, 0.001), area(0., 0., 0.0001, 0.0001),
                area(0.123, 0.456, 0.321, 0.111), area(0.5, 0., 0.5, 0.01), area(1., 1., 0.00001, 0.00001),
            ] {
                let (x, y, w, h) = pixels(&a, fw, fh);
                assert!([x, y, w, h].iter().all(|v| v % 2 == 0) && w > 0 && h > 0, "{a:?} {x} {y} {w} {h}");
                assert!(x + w <= fw && y + h <= fh);
                let (fw, fh) = (fw as f64, fh as f64);
                assert!(x as f64 <= a.x * fw && y as f64 <= a.y * fh, "{a:?}");
                assert!((x + w) as f64 >= ((a.x + a.w) * fw).min(fw), "{a:?}");
                assert!((y + h) as f64 >= ((a.y + a.h) * fh).min(fh), "{a:?}");
            }
        }
    }
    #[test]
    fn no_detail_left_in_any_frame() {
        let d = tempfile::tempdir().unwrap();
        let src = source(d.path(), "squares.mp4", "320x240");
        let before = fs::read(&src).unwrap();
        assert!(detail(&frames(&src, 320, 240)[3], 320, (20, 20, 100, 100)) > 30.);
        let dozen: Vec<_> = (0..12).map(|i| area((i % 4) as f64 * 0.25, (i / 4) as f64 * 0.33, 0.15, 0.2)).collect();
        for areas in [
            vec![area(0., 0., 1., 1.)],
            vec![area(0., 0., 0.2, 0.2), area(0.8, 0.8, 0.2, 0.2)],
            vec![area(0.5, 0.5, 0.01, 0.01), area(0.1, 0.9, 0.5, 0.02)],
            vec![area(0.2, 0.2, 0.4, 0.4), area(0.4, 0.3, 0.4, 0.4), area(0.45, 0.35, 0.1, 0.1)],
            dozen,
        ] {
            for style in ["blur", "black"] {
                let out = cover(&src, style, &areas, d.path());
                assert_hidden(&out, style, &areas, (320, 240), Some(10));
            }
        }
        assert_eq!(fs::read(&src).unwrap(), before, "the original changed");
    }
    #[test]
    fn the_rest_stays_as_it_was() {
        let d = tempfile::tempdir().unwrap();
        let src = source(d.path(), "squares.mp4", "320x240");
        let plain = frames(&src, 320, 240);
        for style in ["blur", "black"] {
            let out = frames(&cover(&src, style, &[area(0.3, 0.3, 0.3, 0.3)], d.path()), 320, 240);
            for (a, b) in plain.iter().zip(&out) {
                let (mut sum, mut n) = (0u64, 0u64);
                for (i, (p, q)) in a.iter().zip(b).enumerate() {
                    let (x, y) = (i % 320, i / 320);
                    if !(80..208).contains(&x) || !(56..160).contains(&y) {
                        sum += p.abs_diff(*q) as u64;
                        n += 1;
                    }
                }
                assert!((sum as f64 / n as f64) < 6., "{style} {}", sum as f64 / n as f64);
            }
        }
    }
    #[test]
    fn unusual_clips() {
        let d = tempfile::tempdir().unwrap();
        let dir = d.path();
        let areas = [area(0.1, 0.1, 0.3, 0.2), area(0.7, 0.6, 0.3, 0.4)];
        // Sizes that are not even need RGB or 4:4:4.
        let odd = source(dir, "odd.mkv", "321x241");
        assert_eq!(frame_size(&odd, dir, &LIVE).unwrap(), (321, 241));
        // Uneven time between frames.
        let vfr = dir.join("vfr.mkv");
        let input = format!("nullsrc=size=320x240:rate=20:duration=2,{SQUARES},select='not(mod(n,7))+gt(mod(n,5),2)'");
        ff(&["-f", "lavfi", "-i", &input, "-vsync", "0", "-c:v", "libx264", "-crf", "8"], &vfr);
        // A phone video that is stored on its side.
        let flat = source(dir, "flat.mp4", "320x240");
        let turned = dir.join("turned.mp4");
        let flat_name = flat.to_str().unwrap();
        for args in [
            &["-display_rotation", "90", "-i", flat_name, "-c", "copy"][..],
            &["-i", flat_name, "-c", "copy", "-metadata:s:v:0", "rotate=90"][..],
        ] {
            let mut c = Command::new(tool("ffmpeg.exe"));
            c.args(["-nostdin", "-v", "quiet", "-y"]).args(args).arg(&turned);
            if c.status().unwrap().success() && frame_size(&turned, dir, &LIVE) == Ok((240, 320)) {
                break;
            }
        }
        assert_eq!(frame_size(&turned, dir, &LIVE).unwrap(), (240, 320));
        // A window that was resized while it was recorded.
        let mut joined = Vec::new();
        for (i, size) in ["320x240", "480x200"].iter().enumerate() {
            let part = dir.join(format!("{i}.ts"));
            let input = format!("nullsrc=size={size}:rate=10:duration=1,format=yuv420p,{SQUARES}");
            let offset = i.to_string();
            ff(&["-f", "lavfi", "-i", &input, "-c:v", "libx264", "-crf", "8", "-output_ts_offset", &offset], &part);
            joined.extend(fs::read(part).unwrap());
        }
        let resized = dir.join("resized.ts");
        fs::write(&resized, joined).unwrap();
        for (src, w, h) in [(&odd, 322, 242), (&vfr, 320, 240), (&turned, 240, 320), (&resized, 320, 240)] {
            for style in ["blur", "black"] {
                let out = cover(src, style, &areas, dir);
                assert_eq!(probe(&out, "stream=width,height"), format!("{w},{h}"));
                assert_hidden(&out, style, &areas, (w, h), None);
                let shown = detail(&frames(&out, w, h)[0], w, (w / 2, 4, w - 4, h / 3));
                assert!(shown > 10., "{} lost its picture: {shown}", src.display());
            }
        }
        let out = cover(&resized, "blur", &areas, dir);
        assert!(frames(&out, 320, 240).len() >= 19, "frames after the resize are missing");
        let length: f64 = probe(&cover(&vfr, "blur", &areas, dir), "format=duration").parse().unwrap();
        assert!((length - 2.).abs() < 0.2, "{length}");
    }
    #[test]
    fn sound_stays_and_private_extras_go() {
        let d = tempfile::tempdir().unwrap();
        let dir = d.path();
        let flat = source(dir, "flat.mp4", "320x240");
        let captions = dir.join("c.srt");
        fs::write(&captions, "1\n00:00:00,000 --> 00:00:01,000\nsecret caption\n").unwrap();
        let chapters = dir.join("m.txt");
        fs::write(&chapters, ";FFMETADATA1\ntitle=secret title\n[CHAPTER]\nTIMEBASE=1/1\nSTART=0\nEND=1\ntitle=secret chapter\n").unwrap();
        let src = dir.join("full.mkv");
        ff(
            &[
                "-i", flat.to_str().unwrap(), "-f", "lavfi", "-i", "sine=frequency=300:duration=1", "-f", "lavfi", "-i",
                "sine=frequency=900:duration=1", "-i", captions.to_str().unwrap(), "-i", chapters.to_str().unwrap(),
                "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:s", "-map_metadata", "4", "-map_chapters", "4",
                "-metadata:s:a:0", "title=secret track", "-metadata:s:v:0", "title=secret video", "-c:v", "copy",
            ],
            &src,
        );
        assert!(String::from_utf8_lossy(&fs::read(&src).unwrap()).contains("secret track"));
        let areas = [area(0.2, 0.2, 0.2, 0.2)];
        let out = cover(&src, "blur", &areas, dir);
        assert_eq!(probe(&out, "stream=codec_type").lines().collect::<Vec<_>>(), ["video", "audio", "audio"]);
        assert!(!String::from_utf8_lossy(&fs::read(&out).unwrap()).contains("secret"));
        let length: f64 = probe(&out, "format=duration").parse().unwrap();
        assert!((length - 1.).abs() < 0.1, "{length}");
        // A clip without sound works too, and `process` files the copy.
        assert_eq!(probe(&cover(&flat, "black", &areas, dir), "stream=codec_type"), "video");
        let job = Job { kind: "vblur".into(), source: flat.to_str().unwrap().into(), option: option("blur", &areas) };
        let saved = crate::engine::process(job, dir, &LIVE).unwrap();
        assert!(saved.ends_with("Videos/flat - blurred.mp4"), "{}", saved.display());
        let job = Job { kind: "vblur".into(), source: flat.to_str().unwrap().into(), option: "blur".into() };
        assert!(crate::engine::process(job, dir, &LIVE).is_err());
    }
}
