use crate::{
    engine::{Result, err},
    mac,
};
use std::{
    fs,
    os::unix::ffi::OsStrExt,
    path::{Path, PathBuf},
    process::Command,
};

/// Login items live in `~/Library/LaunchAgents`, one property list per name.
fn agent(name: &str) -> PathBuf {
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
    home.join("Library/LaunchAgents").join(format!("cz.breakthepattern.{}.plist", name.to_lowercase()))
}
const ESCAPES: [(&str, &str); 3] = [("&", "&amp;"), ("<", "&lt;"), (">", "&gt;")];

/// The command line that starts at login, if any: a quoted program and its arguments.
pub fn autostart(name: &str) -> Option<String> {
    let text = fs::read_to_string(agent(name)).ok()?;
    let list = text.split_once("<array>")?.1.split_once("</array>")?.0;
    let mut parts = list.split("<string>").skip(1).filter_map(|p| {
        let raw = p.split_once("</string>")?.0;
        Some(ESCAPES.iter().rev().fold(raw.to_owned(), |s, (c, e)| s.replace(e, c)))
    });
    let program = format!("\"{}\"", parts.next()?);
    Some(parts.fold(program, |all, p| all + " " + &p))
}
pub fn set_autostart(name: &str, command: Option<&str>) -> Result<()> {
    let file = agent(name);
    let Some(command) = command else {
        return match fs::remove_file(&file) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(err(e)),
            _ => Ok(()),
        };
    };
    let (program, rest) = command
        .strip_prefix('"')
        .and_then(|c| c.split_once('"'))
        .unwrap_or_else(|| command.split_once(' ').unwrap_or((command, "")));
    let arguments: String = std::iter::once(program)
        .chain(rest.split_whitespace())
        .map(|p| ESCAPES.iter().fold(p.to_owned(), |s, (c, e)| s.replace(c, e)))
        .map(|p| format!("<string>{p}</string>"))
        .collect();
    fs::create_dir_all(file.parent().ok_or("folder")?).map_err(err)?;
    let label = file.file_stem().unwrap_or_default().to_string_lossy().into_owned();
    let body = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\"><dict><key>Label</key><string>{label}</string><key>ProgramArguments</key><array>{arguments}</array><key>RunAtLoad</key><true/><key>LimitLoadToSessionType</key><string>Aqua</string></dict></plist>\n"
    );
    fs::write(file, body).map_err(err)
}

/// Moves a file or folder to the Trash. Finder can put it back.
pub fn trash(path: &Path) -> Result<()> {
    if mac::trash(path) && fs::symlink_metadata(path).is_err() {
        Ok(())
    } else {
        Err("Soubor se nepodařilo přesunout do koše.".into())
    }
}

/// Opens a file or folder. With `select`, Finder shows the file in its folder.
pub fn explore(p: &Path, select: bool) -> Result<()> {
    if !p.is_absolute() {
        return Err("folder".into());
    }
    if select && !p.is_file() {
        return explore(p.parent().ok_or("folder")?, false);
    }
    if !select && !p.is_file() {
        fs::create_dir_all(p).map_err(err)?;
    }
    let mut cmd = Command::new("/usr/bin/open");
    if select {
        cmd.arg("-R");
    }
    let mut child = cmd.arg(p).spawn().map_err(|_| "folder")?;
    std::thread::spawn(move || child.wait());
    Ok(())
}

pub fn move_without_overwrite(from: &Path, to: &Path) -> Result<()> {
    rename_new(from, to).map_err(|e| match e.kind() {
        std::io::ErrorKind::AlreadyExists => "exists".into(),
        _ => "renameFailed".into(),
    })
}
/// Renames on the same volume. An existing name is never replaced.
pub fn rename_new(from: &Path, to: &Path) -> std::io::Result<()> {
    let name = |p: &Path| std::ffi::CString::new(p.as_os_str().as_bytes());
    let (from, to) = (name(from)?, name(to)?);
    if unsafe { libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_EXCL) } == 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

/// Finder and file-aware chat apps can paste the files directly.
pub fn copy_files(_hwnd: isize, paths: &[PathBuf]) -> Result<()> {
    if paths.is_empty() || paths.iter().any(|p| !p.is_absolute() || !p.is_file()) {
        return Err("missing".into());
    }
    mac::copy_files(paths).then_some(()).ok_or_else(|| "clipboard".into())
}

/// Executables of installed games, lowercase.
pub fn known_games() -> Vec<String> {
    mac::games()
}
