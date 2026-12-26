//! CLI tests use synthetic local files and temporary app layouts only.
//! The media tests require FFmpeg and FFprobe. Run the cli_ tests on
//! a minimal macOS runner without any third-party tools.
#![cfg(target_os = "macos")]

use quant::engine::tool;
use std::{
    collections::HashSet,
    fs,
    os::unix::{ffi::OsStrExt, fs::{PermissionsExt, symlink}},
    path::{Path, PathBuf},
    process::{Command, Output, Stdio},
    thread,
    time::{Duration, Instant},
};

const ENGINE: &str = env!("CARGO_BIN_EXE_quant-mac-engine");

fn checked(output: Output) -> Vec<u8> {
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    output.stdout
}

fn job(kind: &str, src: &Path, option: &str, folder: &Path) -> Command {
    let mut cmd = Command::new(ENGINE);
    cmd.args(["--json", kind]).arg(src).arg(option).arg(folder);
    cmd
}

fn result(output: Output) -> PathBuf {
    let [path]: [PathBuf; 1] = serde_json::from_slice(&checked(output)).unwrap();
    assert!(path.is_absolute() && path.is_file(), "{path:?}");
    path
}

fn failed(output: Output) -> String {
    assert!(!output.status.success());
    assert!(output.stdout.is_empty());
    let message = String::from_utf8(output.stderr).unwrap();
    assert!(!message.trim().is_empty() && !message.contains("panicked"), "{message}");
    message
}

#[test]
fn cli_concurrent_lossless_exports_preserve_names_pixels_and_existing_files() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let folder = root.join("Ü & # [folder]");
    let images = folder.join("Images");
    fs::create_dir_all(&images).unwrap();
    let name = "α '$(touch injected)' 100%\nend";
    let source = root.join(format!("{name}.png"));
    let pixels = image::RgbaImage::from_fn(29, 13, |x, y| {
        image::Rgba([x as u8 * 8, y as u8 * 20, 193, (x + 4 * y) as u8 + 1])
    });
    pixels.save(&source).unwrap();
    let old = images.join(format!("{name} - convert.webp"));
    let dangling = images.join(format!("{name} - convert (2).webp"));
    let target = root.join("missing");
    fs::write(&old, b"existing output").unwrap();
    symlink(&target, &dangling).unwrap();
    let children: Vec<_> = (0..8).map(|_| {
        job("convert", Path::new(source.file_name().unwrap()), "webp", Path::new(folder.file_name().unwrap()))
            .current_dir(&root)
            .stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap()
    }).collect();
    let mut distinct = HashSet::new();
    for child in children {
        let output = result(child.wait_with_output().unwrap());
        assert_eq!(output.parent(), Some(images.as_path()));
        assert_eq!(image::open(&output).unwrap().to_rgba8(), pixels);
        assert!(distinct.insert(output));
    }
    assert_eq!(fs::read(old).unwrap(), b"existing output");
    assert_eq!(fs::read_link(dangling).unwrap(), target);
    assert!(!target.exists() && !root.join("injected").exists());
    assert_eq!(image::open(source).unwrap().to_rgba8(), pixels);
    assert_eq!(fs::read_dir(folder).unwrap().count(), 1);
    assert_eq!(fs::read_dir(images).unwrap().count(), 10);
}

#[test]
fn cli_routes_both_mac_entry_points_and_rejects_bad_requests_without_output() {
    let temp = tempfile::tempdir().unwrap();
    let folder = temp.path().join("exports");
    let source = temp.path().join("bad.png");
    fs::write(&source, b"not a PNG").unwrap();
    for binary in [ENGINE, env!("CARGO_BIN_EXE_QUANT")] {
        let version = checked(Command::new(binary).arg("--version").output().unwrap());
        assert_eq!(version, concat!("quant-mac-engine ", env!("CARGO_PKG_VERSION"), "\n").as_bytes());
    }
    failed(Command::new(ENGINE).arg(std::ffi::OsStr::from_bytes(b"\xff")).output().unwrap());
    failed(job("convert", &source, "webp", &folder).output().unwrap());
    failed(job("qr", Path::new("   "), "", &folder).output().unwrap());
    failed(job("voicesplit", &source, "4", &folder).output().unwrap());
    failed(job("frame", &source, "NaN", &folder).output().unwrap());
    failed(job("qr", Path::new("ok"), "", &source).output().unwrap());
    assert_eq!(fs::read(source).unwrap(), b"not a PNG");
    assert_eq!(fs::read_dir(folder).unwrap().count(), 0);
}

fn eventually(mut ready: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(4);
    while !ready() {
        assert!(Instant::now() < deadline, "Timed out waiting for the engine or its process group");
        thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn cli_cancellation_reaps_the_bundled_tool_and_its_child() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let tools = root.join("App with spaces.app/Contents/Resources/tools");
    fs::create_dir_all(&tools).unwrap();
    let engine = tools.join("quant-mac-engine");
    fs::copy(ENGINE, &engine).unwrap();
    let wrapper = tools.join("ffmpeg");
    // A slow encoder stand-in lets us interrupt a known in-progress write
    // and check the whole process group even on CI without FFmpeg.
    fs::write(&wrapper, r#"#!/bin/sh
for arg in "$@"; do output="$arg"; done
printf partial > "$output"
/bin/sleep 8 &
child=$!
echo "$$ $child" > "$TEST_PIDS"
wait "$child"
"#).unwrap();
    fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o755)).unwrap();
    let source = root.join("recording.wav");
    fs::write(&source, b"source").unwrap();
    let folder = root.join("exports");
    for signal in [libc::SIGTERM, libc::SIGINT] {
        let pids = root.join(format!("pids-{signal}"));
        let mut engine = Command::new(&engine).arg("volume").arg(&source).arg("150").arg(&folder)
            .env("TEST_PIDS", &pids).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
        eventually(|| fs::read_to_string(&pids).is_ok_and(|s| s.ends_with('\n')));
        let workers: Vec<libc::pid_t> = fs::read_to_string(&pids).unwrap()
            .split_whitespace().map(|p| p.parse().unwrap()).collect();
        assert_eq!(workers.len(), 2);
        // SAFETY: this is our own live and unreaped engine child.
        assert_eq!(unsafe { libc::kill(engine.id() as _, signal) }, 0);
        eventually(|| engine.try_wait().unwrap().is_some());
        assert!(failed(engine.wait_with_output().unwrap()).contains("Cancelled"));
        for pid in workers {
            // SAFETY: signal zero only checks whether this worker exists.
            eventually(|| unsafe { libc::kill(pid, 0) } == -1
                && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH));
        }
        assert_eq!(fs::read_dir(&folder).unwrap().count(), 0);
        assert_eq!(fs::read(&source).unwrap(), b"source");
    }
}

fn ffmpeg() -> Command {
    let mut cmd = Command::new(tool("ffmpeg.exe"));
    cmd.args(["-v", "error", "-nostdin"]);
    cmd
}

fn generate(dir: &Path, filter: &str, args: &[&str]) {
    checked(ffmpeg().current_dir(dir).args(["-f", "lavfi", "-i", filter]).args(args).output().unwrap());
}

#[test]
fn media_tiny_avif_from_an_ffmpeg_only_format_keeps_its_visible_size() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let source = root.join("single pixel.ppm");
    fs::write(&source, b"P6\n1 1\n255\n\x00\x18\xfa").unwrap();
    let avif = result(job("mega", &source, "avif:normal", root).output().unwrap());
    // ImageIO understands the clean aperture of a padded AVIF frame.
    let png = root.join("decoded.png");
    checked(Command::new("/usr/bin/sips").args(["-s", "format", "png"])
        .arg(avif).arg("--out").arg(&png).output().unwrap());
    let decoded = image::open(png).unwrap().to_rgb8();
    assert_eq!(decoded.dimensions(), (1, 1));
    assert!(decoded[(0, 0)][2] > 200);
}

#[test]
fn media_damaged_input_and_removed_silence_never_publish_header_only_files() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let folder = root.join("exports");
    let source = root.join("silent.wav");
    generate(root, "anullsrc=r=48000:cl=mono:d=2", &["silent.wav"]);
    let error = failed(job("silence", &source, "50", &folder).output().unwrap());
    assert!(error.contains("No audio remains"), "{error}");
    fs::write(&source, b"RIFF").unwrap();
    failed(job("extract", &source, "mp3", &folder).output().unwrap());
    assert_eq!(fs::read_dir(folder).unwrap().count(), 0);
}

fn decode_audio(path: &Path) -> Vec<f64> {
    let bytes = checked(ffmpeg().arg("-i").arg(path)
        .args(["-ac", "1", "-ar", "48000", "-f", "f32le", "pipe:1"]).output().unwrap());
    bytes.chunks_exact(4).map(|b| f32::from_le_bytes(b.try_into().unwrap()) as f64).collect()
}

#[test]
fn media_filters_keep_the_start_and_tail_in_sync() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    // A frequency sweep exposes even short delays that a periodic test tone can hide.
    generate(root, "aevalsrc=0.25*sin(2*PI*(500*t+1400*t*t)):s=48000:d=1", &["sweep.wav"]);
    check_audio(&root.join("sweep.wav"), &[("volume", "100"), ("bass", "9"), ("denoise", "20")]);
    generate(root, "aevalsrc=0.25*sin(2*PI*(500*t+1400*t*t)):s=8000:d=1", &["voice.wav"]);
    check_audio(&root.join("voice.wav"), &[("volume", "100"), ("extract", "mp3")]);
}

fn check_audio(source: &Path, cases: &[(&str, &str)]) {
    let reference = decode_audio(source);
    assert_eq!(reference.len(), 48000);
    for &(kind, option) in cases {
        let path = result(job(kind, source, option, source.parent().unwrap()).output().unwrap());
        let actual = decode_audio(&path);
        assert_eq!(actual.len(), reference.len(), "{kind}");
        for range in [0..4800, 4800..45600, 45600..48000] {
            let a = &reference[range.clone()];
            let b = &actual[range.clone()];
            let dot = |x: &[f64], y: &[f64]| x.iter().zip(y).map(|(x, y)| x * y).sum::<f64>();
            let correlation = dot(a, b) / (dot(a, a) * dot(b, b)).sqrt();
            assert!(correlation > 0.9, "{kind} {range:?} correlation {correlation}");
        }
    }
}

#[test]
fn media_variable_rate_seek_and_transcodes_retain_the_last_frame_duration() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    for (filter, name) in [("color=red:s=64x48:r=30:d=1", "a.mp4"), ("color=blue:s=64x48:r=2:d=2", "b.mp4")] {
        generate(root, filter, &["-c:v", "libx264", "-bf", "0", "-video_track_timescale", "90000", name]);
    }
    fs::write(root.join("parts.txt"), "file a.mp4\nfile b.mp4\n").unwrap();
    checked(ffmpeg().current_dir(root).args(["-f", "concat", "-i", "parts.txt", "-c", "copy", "input.mp4"]).output().unwrap());
    let source = root.join("input.mp4");
    for (time, color) in [("0.999", 0), ("1", 2), ("2.999", 2)] {
        let path = result(job("frame", &source, time, root).output().unwrap());
        let frame = image::open(path).unwrap().to_rgb8();
        assert!(frame[(10, 10)][color] > 240, "{time}");
    }
    assert!(failed(job("frame", &source, "3", root).output().unwrap()).contains("past the end"));
    for (kind, option, duration, count) in [
        ("mute", "", "3.000000", "34"),
        ("mega", "mp4:normal", "3.000000", "34"),
        ("speed", "double", "1.500000", "45"),
        ("speed", "half", "6.000000", "180"),
    ] {
        let path = result(job(kind, &source, option, root).output().unwrap());
        let bytes = checked(Command::new(tool("ffprobe.exe")).args([
            "-v", "error", "-select_streams", "V:0", "-show_entries", "stream=duration,nb_frames",
            "-of", "json",
        ]).arg(path).output().unwrap());
        let data: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(data["streams"][0]["duration"], duration, "{kind} {option}");
        assert_eq!(data["streams"][0]["nb_frames"], count, "{kind} {option}");
    }
    for option in ["ts:normal", "flv:normal"] {
        let path = result(job("mega", &source, option, root).output().unwrap());
        let bytes = checked(Command::new(tool("ffprobe.exe")).args([
            "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0",
        ]).arg(&path).output().unwrap());
        assert_eq!(String::from_utf8(bytes).unwrap().trim(), "3.000000", "{option}");
        for (time, color) in [("0", 0), ("0.5", 0), ("1.5", 2)] {
            let frame = result(job("frame", &path, time, root).output().unwrap());
            assert!(image::open(frame).unwrap().to_rgb8()[(10, 10)][color] > 240, "{option} {time}");
        }
    }
}
