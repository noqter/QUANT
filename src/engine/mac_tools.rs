//! Tool selection for both a signed .app and a standalone Cargo build.
use super::tool_file_name;
use std::{env, os::unix::fs::PermissionsExt, path::{Path, PathBuf}, process::Command, sync::OnceLock};

fn executable_dir() -> &'static Path {
    static DIR: OnceLock<PathBuf> = OnceLock::new();
    DIR.get_or_init(|| {
        env::current_exe().ok().and_then(|p| p.parent().map(Path::to_owned))
            .unwrap_or_else(|| PathBuf::from("/usr/bin"))
    })
}

fn contents() -> Option<&'static Path> {
    executable_dir().ancestors().find(|p| p.ends_with("Contents"))
}

pub fn tools() -> PathBuf {
    if let Some(app) = contents() {
        return app.join("Resources/tools");
    }
    let dir = executable_dir();
    if let Some(root) = dir.ancestors().find(|p| p.ends_with("target")).and_then(Path::parent)
        && root.join("Cargo.toml").is_file()
    {
        return root.join("tools");
    }
    if dir.ends_with("tools") { dir.to_owned() } else { dir.join("tools") }
}

/// Keep optional data separate from the signed app. Never load executables
/// or native libraries from the writable model directory.
pub(crate) fn model_root(name: &str) -> PathBuf {
    let bundled = tools();
    if bundled.join(name).exists() {
        return bundled;
    }
    env::var_os("HOME").map(PathBuf::from).filter(|p| p.is_absolute())
        .map(|p| p.join("Library/Application Support/QUANT/tools"))
        .unwrap_or(bundled)
}

fn macos_major() -> u32 {
    static MAJOR: OnceLock<u32> = OnceLock::new();
    *MAJOR.get_or_init(|| {
        Command::new("/usr/bin/sw_vers").arg("-productVersion").output().ok()
            .and_then(|v| String::from_utf8(v.stdout).ok())
            .and_then(|v| v.trim().split('.').next()?.parse().ok())
            .unwrap_or(0)
    })
}

fn compatible(dir: &Path, name: &str, major: impl FnOnce() -> u32) -> bool {
    let marker = if name == "ffprobe" { "ffmpeg" } else { name };
    !dir.join(format!("{marker}.macos27")).is_file() || major() >= 27
}

pub fn tool(name: &str) -> PathBuf {
    let name = tool_file_name(name);
    let library = name.ends_with(".dylib");
    let mut dirs = vec![tools(), executable_dir().to_owned()];
    if let Some(app) = contents() {
        dirs.extend(["Helpers", "MacOS", "Frameworks"].map(|p| app.join(p)));
    }
    if library {
        dirs.extend(["/opt/homebrew/lib", "/opt/homebrew/opt/onnxruntime/lib", "/usr/local/lib"].map(PathBuf::from));
    } else {
        if name == "soffice" {
            dirs.push("/Applications/LibreOffice.app/Contents/MacOS".into());
        }
        dirs.extend(["/opt/homebrew/bin", "/usr/local/bin", "/opt/homebrew/opt/ffmpeg-full/bin", "/usr/bin"].map(PathBuf::from));
        if let Some(path) = env::var_os("PATH") {
            dirs.extend(env::split_paths(&path).filter(|p| p.is_absolute()));
        }
    }
    for dir in dirs {
        let path = dir.join(&name);
        if path.metadata().is_ok_and(|m| m.is_file() && (library || m.permissions().mode() & 0o111 != 0))
            && compatible(&dir, &name, macos_major)
        {
            return path;
        }
    }
    if library {
        // The ONNX loader explicitly rejects relative paths on macOS.
        PathBuf::from(name)
    } else {
        // Do not let execvp search PATH again: the app may have appended
        // a bundled FFmpeg that is incompatible with this macOS release.
        Path::new("/opt/homebrew/bin").join(name)
    }
}

#[test]
fn platform_names_and_bundle_minimum() {
    assert_eq!(tool_file_name("ffmpeg.exe"), "ffmpeg");
    assert_eq!(tool_file_name("onnxruntime.dll"), "libonnxruntime.dylib");
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    assert!(compatible(dir, "ffmpeg", || 15));
    std::fs::write(dir.join("ffmpeg.macos27"), []).unwrap();
    for tool in ["ffmpeg", "ffprobe"] {
        assert!(!compatible(dir, tool, || 26));
        assert!(compatible(dir, tool, || 27));
    }
    assert!(compatible(dir, "node", || 15));
}
