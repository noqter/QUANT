//! Display colours, volumes, installed programs and other system tools.
use super::{c_path, take};
use crate::engine::{Result, err};
use std::{
    collections::HashMap,
    ffi::{CStr, c_char, c_int},
    fs,
    os::unix::ffi::OsStrExt,
    path::{Component, Path, PathBuf},
    process::Command,
    sync::Mutex,
};

#[link(name = "Security", kind = "framework")]
unsafe extern "C" {}

unsafe extern "C" {
    fn qm_filter_available() -> bool;
    fn qm_filter(display: u32, matrix: *const f32) -> bool;
    fn qm_ports(pid: c_int, out: *mut u16, cap: c_int) -> c_int;
    fn qm_is_package(path: *const c_char) -> bool;
    fn qm_bundle(path: *const c_char) -> *mut c_char;
    fn CGDisplayGammaTableCapacity(display: u32) -> u32;
    fn CGGetDisplayTransferByTable(
        display: u32,
        cap: u32,
        r: *mut f32,
        g: *mut f32,
        b: *mut f32,
        count: *mut u32,
    ) -> i32;
    fn CGSetDisplayTransferByTable(
        display: u32,
        size: u32,
        r: *const f32,
        g: *const f32,
        b: *const f32,
    ) -> i32;
}

// ---- Display colour ----

/// Transfer table of a display, one curve per channel with values 0..1.
pub type Gamma = [Vec<f32>; 3];
// What each display showed before QUANT touched it.
static ORIGINAL: Mutex<Option<HashMap<u32, Gamma>>> = Mutex::new(None);

pub fn gamma(display: u32) -> Option<Gamma> {
    let cap = unsafe { CGDisplayGammaTableCapacity(display) };
    if cap == 0 {
        return None;
    }
    let mut t: Gamma = std::array::from_fn(|_| vec![0.; cap as usize]);
    let mut count = 0;
    let [r, g, b] = &mut t;
    let status = unsafe {
        CGGetDisplayTransferByTable(
            display,
            cap,
            r.as_mut_ptr(),
            g.as_mut_ptr(),
            b.as_mut_ptr(),
            &mut count,
        )
    };
    if status != 0 || count == 0 {
        return None;
    }
    t.iter_mut().for_each(|c| c.truncate(count as usize));
    Some(t)
}
fn put_gamma(display: u32, t: &Gamma) -> bool {
    let n = t[0].len().min(t[1].len()).min(t[2].len());
    n > 1
        && unsafe {
            CGSetDisplayTransferByTable(
                display,
                n as u32,
                t[0].as_ptr(),
                t[1].as_ptr(),
                t[2].as_ptr(),
            )
        } == 0
}
/// The table of the display before QUANT changed it, or the current one.
pub fn original_gamma(display: u32) -> Option<Gamma> {
    let saved = ORIGINAL
        .lock()
        .unwrap()
        .as_ref()
        .and_then(|m| m.get(&display).cloned());
    saved.or_else(|| gamma(display))
}
pub fn set_gamma(display: u32, table: &Gamma) -> bool {
    let Some(before) = original_gamma(display) else {
        return false;
    };
    let ok = put_gamma(display, table);
    if ok {
        ORIGINAL
            .lock()
            .unwrap()
            .get_or_insert_default()
            .entry(display)
            .or_insert(before);
    }
    ok
}
/// Puts back the table the display had. True when there is nothing left to restore.
pub fn restore_gamma(display: u32) -> bool {
    let mut saved = ORIGINAL.lock().unwrap();
    let Some(map) = saved.as_mut() else {
        return true;
    };
    let Some(table) = map.get(&display) else {
        return true;
    };
    let ok = put_gamma(display, table);
    if ok {
        map.remove(&display);
    }
    ok
}
pub fn filter_available() -> bool {
    unsafe { qm_filter_available() }
}
/// Colour matrix over one display, 4 rows of 5 (R, G, B, A, bias). None removes it.
/// The window is made on the main thread, so the change shows a moment later.
pub fn filter(display: u32, matrix: Option<&[f32; 20]>) -> bool {
    unsafe { qm_filter(display, matrix.map_or(std::ptr::null(), |m| m.as_ptr())) }
}

// ---- Administrator commands ----

// The arguments reach AppleScript as argv and each is quoted by AppleScript itself,
// so no name can ever become part of the script or of the shell command.
const RUN: &str = "on run argv
set line_ to \"\"
repeat with a in argv
set line_ to line_ & quoted form of (contents of a) & \" \"
end repeat
do shell script line_";

fn script(program: &str, args: &[&str], elevated: bool) -> Command {
    let mut cmd = Command::new("/usr/bin/osascript");
    let tail = if elevated {
        " with administrator privileges"
    } else {
        ""
    };
    cmd.arg("-e")
        .arg(format!("{RUN}{tail}\nend run"))
        .arg("--")
        .arg(program)
        .args(args);
    cmd
}
/// One system password prompt, then `program` runs as root. Only call from a user action.
/// `program` must be an absolute path that QUANT chose itself.
pub fn admin_command(program: &str, args: &[&str]) -> Command {
    script(program, args, true)
}
pub fn admin(program: &str, args: &[&str]) -> Result<String> {
    // Tests never show the password prompt.
    if cfg!(test) {
        return Err("admin".into());
    }
    let out = admin_command(program, args).output().map_err(err)?;
    if out.status.success() {
        Ok(String::from_utf8_lossy(&out.stdout).into_owned())
    } else if String::from_utf8_lossy(&out.stderr).contains("-128") {
        Err("cancelled".into())
    } else {
        Err("admin".into())
    }
}

// ---- Protected places, packages and volumes ----

const PACKAGES: &[&str] = &[
    "app",
    "appex",
    "bundle",
    "framework",
    "plugin",
    "kext",
    "component",
    "vst",
    "vst3",
    "rtfd",
    "pages",
    "numbers",
    "key",
    "photoslibrary",
    "musiclibrary",
    "tvlibrary",
    "imovielibrary",
    "fcpbundle",
    "logicx",
    "band",
    "xcodeproj",
    "xcworkspace",
    "playground",
    "pkg",
    "mpkg",
    "lrdata",
    "sparsebundle",
    "dvdmedia",
    "scptd",
    "prefpane",
    "qlgenerator",
    "saver",
    "mdimporter",
    "wdgt",
    "dsym",
    "xcarchive",
    "theater",
    "aplibrary",
    "migratedphotolibrary",
];
/// A folder that Finder shows as one file.
pub fn package(path: &Path) -> bool {
    if !fs::symlink_metadata(path).is_ok_and(|m| m.is_dir()) {
        return false;
    }
    let known = path
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| PACKAGES.contains(&e.to_ascii_lowercase().as_str()));
    known || c_path(path).is_ok_and(|p| unsafe { qm_is_package(p.as_ptr()) })
}
/// The path with symlinks of its parent folders resolved and without the data volume prefix.
pub fn real(path: &Path) -> PathBuf {
    let resolved = match (path.parent(), path.file_name()) {
        (Some(parent), Some(name)) => fs::canonicalize(parent)
            .map(|p| p.join(name))
            .unwrap_or_else(|_| path.into()),
        _ => path.into(),
    };
    match resolved.strip_prefix("/System/Volumes/Data") {
        Ok(rest) => Path::new("/").join(rest),
        Err(_) => resolved,
    }
}
pub fn home() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_default()
}
/// Places whose content QUANT never moves, renames or trashes.
/// A folder itself can be a place to work in (Desktop) even though it must not be moved.
pub fn protected(path: &Path) -> bool {
    if !path.is_absolute() || path.components().any(|c| matches!(c, Component::ParentDir)) {
        return true;
    }
    let path = real(path);
    // The disk ignores case by default, so the comparison must too.
    let lower = |p: &Path| p.to_string_lossy().to_lowercase();
    let whole = lower(&path);
    let parts: Vec<&str> = whole.split('/').filter(|p| !p.is_empty()).collect();
    let system = match parts.as_slice() {
        [] => true,
        ["private", "var", "folders", _, _, _, ..] => false,
        ["private", "tmp", _, ..] => false,
        [
            "system" | "library" | "usr" | "bin" | "sbin" | "private" | "etc" | "var" | "tmp"
            | "dev" | "cores" | "opt" | "applications" | "network",
            ..,
        ] => true,
        ["users"] | ["users", _] | ["volumes"] | ["volumes", _] => true,
        ["users", _, "library" | "applications", ..] => true,
        ["users", _, first, ..] if first.starts_with('.') => true,
        ["volumes", _, first, ..]
            if first.starts_with('.') || *first == "system" || *first == "library" =>
        {
            true
        }
        _ => false,
    };
    let home = lower(&real(&home()));
    let own = home.len() > 1
        && (whole == home
            || whole.starts_with(&format!("{home}/library"))
            || whole.starts_with(&format!("{home}/.")));
    system || own || path.ancestors().skip(1).any(package)
}

#[derive(Clone, Debug)]
pub struct Volume {
    pub path: PathBuf,
    pub name: String,
    /// The block device, for example /dev/disk4s1.
    pub device: String,
    pub total: u64,
    pub free: u64,
    pub read_only: bool,
}
/// Mounted volumes that Finder shows, the startup disk first.
pub fn volumes() -> Vec<Volume> {
    // getfsstat into an own buffer: getmntinfo shares one buffer between threads.
    let count = unsafe { libc::getfsstat(std::ptr::null_mut(), 0, libc::MNT_NOWAIT) };
    if count <= 0 {
        return vec![];
    }
    let mut raw: Vec<libc::statfs> = Vec::with_capacity(count as usize + 4);
    let size = raw.capacity() * std::mem::size_of::<libc::statfs>();
    let n = unsafe { libc::getfsstat(raw.as_mut_ptr(), size as _, libc::MNT_NOWAIT) };
    unsafe { raw.set_len(n.max(0) as usize) };
    let text = |s: &[c_char]| {
        let bytes = unsafe { CStr::from_ptr(s.as_ptr()) }.to_bytes();
        std::ffi::OsStr::from_bytes(bytes).to_owned()
    };
    let mut out: Vec<Volume> = raw
        .iter()
        .filter(|s| s.f_flags & libc::MNT_DONTBROWSE as u32 == 0 || text(&s.f_mntonname) == "/")
        .map(|s| {
            let path = PathBuf::from(text(&s.f_mntonname));
            let name = if path == Path::new("/") {
                fs::read_dir("/Volumes")
                    .into_iter()
                    .flatten()
                    .flatten()
                    .find(|e| fs::read_link(e.path()).is_ok_and(|to| to == Path::new("/")))
                    .map(|e| e.file_name().to_string_lossy().into_owned())
                    .unwrap_or_else(|| "Macintosh HD".into())
            } else {
                path.file_name()
                    .unwrap_or_default()
                    .to_string_lossy()
                    .into_owned()
            };
            Volume {
                name,
                device: text(&s.f_mntfromname).to_string_lossy().into_owned(),
                total: s.f_blocks * s.f_bsize as u64,
                free: s.f_bavail * s.f_bsize as u64,
                read_only: s.f_flags & libc::MNT_RDONLY as u32 != 0,
                path,
            }
        })
        .collect();
    out.sort_by_key(|v| (v.path != Path::new("/"), v.path.clone()));
    out
}

// ---- Installed programs ----

#[derive(Clone, Debug, Default)]
pub struct Bundle {
    pub path: PathBuf,
    /// Bundle identifier. Empty when the bundle has none.
    pub id: String,
    pub name: String,
    pub version: String,
    /// Signing certificate owner. Empty when unsigned.
    pub developer: String,
    pub team: String,
    /// Application group identifiers from the entitlements.
    pub groups: Vec<String>,
}
pub fn bundle(path: &Path) -> Option<Bundle> {
    let text = take(unsafe { qm_bundle(c_path(path).ok()?.as_ptr()) })?;
    let mut lines = text.split('\n').map(str::to_owned);
    let mut next = || lines.next().unwrap_or_default();
    let (id, name, version, developer, team) = (next(), next(), next(), next(), next());
    Some(Bundle {
        path: path.into(),
        id,
        name,
        version,
        developer,
        team,
        groups: lines.collect(),
    })
}
pub fn app_folders() -> [PathBuf; 2] {
    [PathBuf::from("/Applications"), home().join("Applications")]
}
/// Bundles in the given folders and one level of plain subfolders.
pub fn apps_in(folders: &[PathBuf]) -> Vec<Bundle> {
    let mut out = vec![];
    let mut todo: Vec<(PathBuf, u8)> = folders.iter().map(|f| (f.clone(), 0)).collect();
    while let Some((folder, depth)) = todo.pop() {
        for entry in fs::read_dir(folder).into_iter().flatten().flatten() {
            let path = entry.path();
            if !entry.file_type().is_ok_and(|t| t.is_dir()) {
                continue;
            }
            if path
                .extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("app"))
            {
                out.extend(bundle(&path));
            } else if depth == 0 && !package(&path) {
                todo.push((path, 1));
            }
        }
    }
    out.sort_by_key(|a| (a.name.to_lowercase(), a.path.clone()));
    out
}
pub fn apps() -> Vec<Bundle> {
    apps_in(&app_folders())
}
/// The strict allow-list of the uninstaller: a third party .app in an application folder.
pub fn removable_app_in(app: &Bundle, folders: &[PathBuf]) -> bool {
    use std::os::macos::fs::MetadataExt;
    let Ok(meta) = fs::symlink_metadata(&app.path) else {
        return false;
    };
    // UF/SF immutable and SF_RESTRICTED (system integrity protection).
    const LOCKED: u32 = 0x2 | 0x20000 | 0x80000;
    let own = std::env::current_exe().is_ok_and(|exe| real(&exe).starts_with(real(&app.path)));
    let inside = folders.iter().any(|f| {
        app.path.strip_prefix(f).is_ok_and(|rest| {
            rest.components().count() <= 2
                && rest.components().all(|c| matches!(c, Component::Normal(_)))
        }) && app.path.parent().is_some_and(|p| {
            fs::canonicalize(p).is_ok_and(|p| fs::canonicalize(f).is_ok_and(|f| p.starts_with(f)))
        })
    });
    meta.is_dir()
        && meta.st_flags() & LOCKED == 0
        && app
            .path
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("app"))
        && !app.id.to_ascii_lowercase().starts_with("com.apple.")
        && !own
        && inside
}
pub fn removable_app(app: &Bundle) -> bool {
    removable_app_in(app, &app_folders())
}
// A reverse DNS identifier with nothing that could step out of its folder.
fn plain_id(id: &str) -> bool {
    id.split('.').count() >= 3
        && id.split('.').all(|p| {
            !p.is_empty()
                && p.chars()
                    .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
        })
        && !id.to_ascii_lowercase().starts_with("com.apple.")
}
/// Files a removed app left in `library` (~/Library). Only exact identifier matches.
/// Empty while any installed app has the same identifier.
pub fn leftovers(app: &Bundle, installed: &[Bundle], library: &Path) -> Vec<PathBuf> {
    let id = &app.id;
    let same = |other: &str| other.eq_ignore_ascii_case(id);
    if !plain_id(id)
        || installed.iter().any(|a| same(&a.id))
        || fs::symlink_metadata(&app.path).is_ok()
    {
        return vec![];
    }
    let mut names = vec![
        format!("Application Support/{id}"),
        format!("Caches/{id}"),
        format!("Preferences/{id}.plist"),
        format!("Containers/{id}"),
        format!("Saved Application State/{id}.savedState"),
        format!("LaunchAgents/{id}.plist"),
        format!("Logs/{id}"),
        format!("HTTPStorages/{id}"),
        format!("HTTPStorages/{id}.binarycookies"),
        format!("WebKit/{id}"),
    ];
    // A group container only when it is named exactly after this app and no other app claims it.
    for group in &app.groups {
        let own = same(group.strip_prefix("group.").unwrap_or(group))
            || (!app.team.is_empty()
                && group
                    .strip_prefix(&format!("{}.", app.team))
                    .is_some_and(same));
        if own && !installed.iter().any(|a| a.groups.contains(group)) {
            names.push(format!("Group Containers/{group}"));
        }
    }
    let mut out: Vec<PathBuf> = names
        .iter()
        .map(|n| library.join(n))
        .filter(|p| fs::symlink_metadata(p).is_ok())
        .collect();
    // Per computer preferences: <id>.<hardware UUID>.plist
    let by_host = library.join("Preferences/ByHost");
    for entry in fs::read_dir(by_host).into_iter().flatten().flatten() {
        let name = entry.file_name();
        let uuid = name
            .to_str()
            .and_then(|n| n.strip_prefix(&format!("{id}.")))
            .and_then(|n| n.strip_suffix(".plist"));
        if uuid
            .is_some_and(|u| u.len() >= 12 && u.chars().all(|c| c.is_ascii_hexdigit() || c == '-'))
        {
            out.push(entry.path());
        }
    }
    out
}

// ---- Network counters ----

/// Local ports of the open connections of a process. Empty for processes of other users.
pub fn ports(pid: u32) -> Vec<u16> {
    let mut out = vec![0; 1024];
    let n = unsafe { qm_ports(pid as _, out.as_mut_ptr(), out.len() as _) };
    out.truncate(n as _);
    out
}
/// Start time in microseconds. With the pid it names one process for good.
pub fn started(pid: u32) -> Option<u64> {
    let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = size_of_val(&info) as c_int;
    let n = unsafe { libc::proc_pidinfo(pid as _, libc::PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size) };
    (n == size).then(|| info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
}

/// Received bytes of every hardware network interface since it came up, by index.
pub fn received() -> Option<Vec<(u64, u64)>> {
    let mut mib = [libc::CTL_NET, libc::PF_ROUTE, 0, 0, libc::NET_RT_IFLIST2, 0];
    let mut len = 0;
    if unsafe {
        libc::sysctl(
            mib.as_mut_ptr(),
            6,
            std::ptr::null_mut(),
            &mut len,
            std::ptr::null_mut(),
            0,
        )
    } != 0
    {
        return None;
    }
    let mut buffer = vec![0u8; len + 4096];
    len = buffer.len();
    if unsafe {
        libc::sysctl(
            mib.as_mut_ptr(),
            6,
            buffer.as_mut_ptr().cast(),
            &mut len,
            std::ptr::null_mut(),
            0,
        )
    } != 0
    {
        return None;
    }
    let mut out = vec![];
    let mut at = 0;
    while at + 4 <= len {
        let size = u16::from_ne_bytes([buffer[at], buffer[at + 1]]) as usize;
        if size == 0 || at + size > len {
            break;
        }
        if buffer[at + 3] as i32 == libc::RTM_IFINFO2
            && size >= std::mem::size_of::<libc::if_msghdr2>()
        {
            let m: libc::if_msghdr2 =
                unsafe { std::ptr::read_unaligned(buffer[at..].as_ptr().cast()) };
            let mut name = [0 as c_char; libc::IF_NAMESIZE];
            let named =
                !unsafe { libc::if_indextoname(m.ifm_index as u32, name.as_mut_ptr()) }.is_null();
            // en0, en1, ...: Ethernet, Wi-Fi and USB adapters. Tunnels and bridges would count twice.
            if named
                && unsafe { CStr::from_ptr(name.as_ptr()) }
                    .to_bytes()
                    .starts_with(b"en")
            {
                out.push((m.ifm_index as u64, m.ifm_data.ifi_ibytes));
            }
        }
        at += size;
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn admin_arguments_are_data_not_code() {
        // Harmless on purpose: a quoting mistake would only create a marker in a temp dir.
        let temp = tempfile::tempdir().unwrap();
        let mark = temp.path().join("injected");
        let m = mark.display();
        let odd = [
            "a b".to_string(),
            format!("$(touch {m})"),
            format!("'; touch {m}; '"),
            format!("`touch {m}`"),
            "\"quoted\" \\ *".into(),
            "-n".into(),
            "Šárka".into(),
        ];
        let mut args = vec!["%s|"];
        args.extend(odd.iter().map(String::as_str));
        let out = script("/usr/bin/printf", &args, false).output().unwrap();
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        let got = String::from_utf8(out.stdout).unwrap();
        assert_eq!(got.trim_end(), odd.map(|n| format!("{n}|")).concat());
        assert!(!mark.exists());
        let elevated = admin_command("/usr/bin/true", &["x"]);
        let parts: Vec<_> = elevated
            .get_args()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        assert!(parts[1].ends_with("do shell script line_ with administrator privileges\nend run"));
        assert_eq!(parts[2..], ["--", "/usr/bin/true", "x"]);
        assert_eq!(admin("/usr/bin/true", &[]), Err("admin".into()));
    }
    #[test]
    fn protected_places() {
        let home = home();
        for path in [
            "/",
            "/System",
            "/System/Library",
            "/Library/Fonts",
            "/usr/local/bin/x",
            "/private/etc/hosts",
            "/etc/hosts",
            "/Applications",
            "/Applications/Safari.app",
            "/Users",
            "/Volumes",
            "/Volumes/Disk",
            "/System/Volumes/Data/Library",
            "/USERS/x/LIBRARY/Mail",
            "relative/path",
            "/private/var/folders/a/b/c/../../x",
        ] {
            assert!(protected(Path::new(path)), "{path}");
        }
        for name in [
            "",
            "Library/Preferences/x.plist",
            ".ssh/id",
            ".zshrc",
            "Applications/Foo.app",
        ] {
            assert!(protected(&home.join(name)), "{name}");
        }
        for name in ["Desktop", "Downloads/a.txt", "Documents/x/.hidden-inside"] {
            assert!(!protected(&home.join(name)), "{name}");
        }
        let temp = tempfile::tempdir().unwrap();
        assert!(!protected(&temp.path().join("a.txt")));
        let inside = temp.path().join("Tool.app/Contents");
        fs::create_dir_all(&inside).unwrap();
        assert!(package(&temp.path().join("Tool.app")) && protected(&inside));
        assert!(!protected(&temp.path().join("Tool.app")));
        // A symlink to a protected folder does not open it.
        std::os::unix::fs::symlink("/usr", temp.path().join("link")).unwrap();
        assert!(protected(&temp.path().join("link/bin")));
    }
    fn fake(root: &Path, name: &str, id: &str) -> Bundle {
        let contents = root.join(format!("{name}.app/Contents"));
        fs::create_dir_all(&contents).unwrap();
        fs::write(
            contents.join("Info.plist"),
            format!("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>{id}</string><key>CFBundleShortVersionString</key><string>2.5</string></dict></plist>"),
        )
        .unwrap();
        bundle(&root.join(format!("{name}.app"))).unwrap()
    }
    #[test]
    fn uninstaller_allow_list_and_leftovers() {
        let temp = tempfile::tempdir().unwrap();
        let apps = temp.path().join("Applications");
        let lib = temp.path().join("Library");
        let mut tool = fake(&apps, "Tool", "com.acme.tool");
        let other = fake(&apps, "Other", "com.acme.other");
        let apple = fake(&apps, "Fake", "com.apple.fake");
        assert_eq!((tool.name.as_str(), tool.version.as_str()), ("Tool", "2.5"));
        assert_eq!(apps_in(std::slice::from_ref(&apps)).len(), 3);
        let folders = [apps.clone()];
        assert!(removable_app_in(&tool, &folders));
        assert!(!removable_app_in(&apple, &folders));
        assert!(!removable_app_in(&tool, &[temp.path().join("Elsewhere")]));
        std::os::unix::fs::symlink(&tool.path, apps.join("Link.app")).unwrap();
        assert!(!removable_app_in(
            &Bundle {
                path: apps.join("Link.app"),
                ..tool.clone()
            },
            &folders
        ));

        let mine = [
            "Application Support/com.acme.tool",
            "Preferences/com.acme.tool.plist",
            "Preferences/ByHost/com.acme.tool.0123ABCD-4567.plist",
            "Group Containers/TEAM1.com.acme.tool",
        ];
        let not_mine = [
            "Application Support/Acme",
            "Application Support/Tool",
            "Application Support/com.acme.tool.helper",
            "Preferences/com.acme.plist",
            "Preferences/com.acme.toolbox.plist",
            "Group Containers/TEAM1.com.acme",
            "Group Containers/group.com.acme.tool",
        ];
        for name in mine.iter().chain(&not_mine) {
            fs::create_dir_all(lib.join(name)).unwrap();
        }
        tool.team = "TEAM1".into();
        tool.groups = vec![
            "TEAM1.com.acme.tool".into(),
            "TEAM1.com.acme".into(),
            "group.com.acme.tool".into(),
        ];
        let mut other_app = other.clone();
        other_app.groups = vec!["group.com.acme.tool".into()];
        let installed = [other_app];
        // Still installed: nothing is offered.
        assert!(leftovers(&tool, &installed, &lib).is_empty());
        fs::rename(&tool.path, temp.path().join("trashed.app")).unwrap();
        let mut found = leftovers(&tool, &installed, &lib);
        found.sort();
        let mut expected: Vec<_> = mine.iter().map(|n| lib.join(n)).collect();
        expected.sort();
        assert_eq!(found, expected);
        assert!(
            leftovers(
                &tool,
                &[Bundle {
                    id: "COM.ACME.TOOL".into(),
                    ..other
                }],
                &lib
            )
            .is_empty()
        );
        for id in [
            "",
            "Tool",
            "com.acme",
            "com.acme/..",
            "com..tool",
            "com.apple.finder",
        ] {
            assert!(
                leftovers(
                    &Bundle {
                        id: id.into(),
                        ..tool.clone()
                    },
                    &[],
                    &lib
                )
                .is_empty(),
                "{id}"
            );
        }
    }
    #[test]
    fn volumes_and_counters() {
        let v = volumes();
        assert_eq!(v[0].path, Path::new("/"));
        assert!(v[0].total > v[0].free && v[0].device.starts_with("/dev/"));
        assert!(!v[0].name.is_empty());
        assert!(!received().unwrap().is_empty());
    }
    #[test]
    #[ignore = "Briefly changes and restores the real display gamma"]
    fn live_gamma() {
        let id = super::super::displays()[0].id;
        let before = gamma(id).unwrap();
        let mut dim = before.clone();
        dim.iter_mut().flatten().for_each(|v| *v *= 0.9);
        assert!(set_gamma(id, &dim));
        let shown = gamma(id).unwrap();
        assert!(restore_gamma(id));
        let after = gamma(id).unwrap();
        let near = |a: &Gamma, b: &Gamma| {
            a.iter()
                .flatten()
                .zip(b.iter().flatten())
                .all(|(x, y)| (x - y).abs() < 0.01)
        };
        assert!(near(&shown, &dim), "the display ignored the table");
        assert!(near(&after, &before));
    }
}
