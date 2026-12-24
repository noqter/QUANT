//! Display colour on KDE Plasma's Wayland session. KWin takes an ICC profile
//! per monitor, so curves and vibrance go into one, set with `kscreen-doctor`.
//! KWin saves the choice, so the guard also finishes after a power cut. The
//! file itself is gone after a restart, and then KWin shows normal colours.
use super::{
    colour::{Color, Trouble, ask, ramp},
    guard::{self, Step},
    icc,
    vibrance::saturation,
};
use quant::engine::{Result, err};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    env, fs,
    path::{Path, PathBuf},
    process,
};

const PROGRAM: &str = "kscreen-doctor";

#[derive(Clone, Debug, Default, PartialEq)]
struct Screen {
    name: String,
    /// Follows the monitor when it moves to another connector.
    uuid: String,
    /// `None` when KWin takes no profile for it.
    profile: Option<String>,
    source: String,
    /// HDR or a wide gamut, where KWin ignores this profile.
    hdr: bool,
}
fn plain(text: &str) -> String {
    let mut out = String::new();
    let mut rest = text.chars();
    while let Some(c) = rest.next() {
        if c == '\x1b' {
            rest.by_ref().find(|c| c.is_ascii_alphabetic());
        } else {
            out.push(c);
        }
    }
    out
}
/// Reads the text of `kscreen-doctor -o`. Its JSON lacks the profile source.
fn parse(text: &str) -> Vec<Screen> {
    let mut all: Vec<Screen> = Vec::new();
    for line in plain(text).lines() {
        if let Some(rest) = line.strip_prefix("Output: ") {
            let mut words = rest.split(' ').skip(1);
            let mut word = || words.next().unwrap_or_default().to_owned();
            all.push(Screen {
                name: word(),
                uuid: word(),
                ..Default::default()
            });
            continue;
        }
        let Some((key, value)) = line.trim_start().split_once(": ") else {
            continue;
        };
        let Some(screen) = all.last_mut() else {
            continue;
        };
        match key {
            "HDR" | "Wide Color Gamut" => screen.hdr |= value.starts_with("enabled"),
            "ICC profile" => {
                screen.profile = match value {
                    "incapable" => None,
                    "none" => Some(String::new()),
                    path => Some(path.to_owned()),
                }
            }
            "Color profile source" => screen.source = value.to_owned(),
            _ => {}
        }
    }
    all
}
fn screens() -> Result<Vec<Screen>> {
    ask(&[PROGRAM, "-o"]).map(|t| parse(&t))
}
/// KWin mixes the colours as light, where the same number is stronger than on
/// the pixel values that the other desktops change. This looks the most alike.
fn boost(percent: i32) -> f64 {
    let s = saturation(percent);
    if s > 1. { 1. + (s - 1.) * 0.55 } else { s }
}
fn choose(name: &str, profile: &str, source: &str) -> Result<()> {
    let profile = format!("output.{name}.iccprofile.{profile}");
    let source = format!("output.{name}.colorProfileSource.{source}");
    ask(&[PROGRAM, &profile, &source]).map(|_| ())
}
fn ours(folder: &Path, profile: &str) -> bool {
    Path::new(profile).parent() == Some(folder)
}

/// The step of the guard: brings back the profile that was chosen before.
/// It leaves a profile that somebody chose after QUANT.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Undo {
    name: String,
    uuid: String,
    folder: PathBuf,
    profile: String,
    source: String,
}
impl Undo {
    fn find<'a>(&self, screens: &'a [Screen]) -> Option<&'a Screen> {
        screens
            .iter()
            .find(|s| !self.uuid.is_empty() && s.uuid == self.uuid)
            .or_else(|| {
                let shown = |s: &Screen| ours(&self.folder, s.profile.as_deref().unwrap_or(""));
                screens.iter().find(|s| s.name == self.name && shown(s))
            })
    }
    pub fn run(&self) -> Result<()> {
        let screens = screens()?;
        // KWin remembers the profile of an unplugged monitor, so this waits
        // in the journal for a start with that monitor.
        let screen = self.find(&screens).ok_or("monitor")?;
        let shown = screen.profile.as_deref().unwrap_or_default();
        if !ours(&self.folder, shown) {
            return Ok(());
        }
        choose(&screen.name, &self.profile, &self.source)?;
        let _ = fs::remove_file(shown);
        Ok(())
    }
}

pub struct Kde {
    folder: PathBuf,
    held: BTreeMap<String, Undo>,
    count: u32,
}
impl Kde {
    pub fn new() -> Self {
        Self {
            folder: env::var_os("XDG_RUNTIME_DIR")
                .map_or_else(env::temp_dir, PathBuf::from)
                .join("quant")
                .join("icc"),
            held: BTreeMap::new(),
            count: 0,
        }
    }
    /// Removes the files that this run wrote for a monitor, except one.
    fn clean(&self, name: &str, keep: &Path) {
        let start = format!("{}-{name}-", process::id());
        for file in fs::read_dir(&self.folder).into_iter().flatten().flatten() {
            let named = file.file_name().to_string_lossy().starts_with(&start);
            if named && file.path() != keep {
                let _ = fs::remove_file(file.path());
            }
        }
    }
    fn screen(name: &str) -> std::result::Result<Screen, Trouble> {
        let all = screens().map_err(|e| {
            if e == "missing" {
                Trouble::NoKscreen
            } else {
                e.into()
            }
        })?;
        let screen = all.into_iter().find(|s| s.name == name);
        let screen = screen.ok_or("monitor")?;
        if screen.hdr {
            return Err(Trouble::Hdr);
        }
        match screen.profile {
            Some(_) => Ok(screen),
            None => Err(Trouble::Unsupported),
        }
    }
    pub fn available(name: &str) -> std::result::Result<(), Trouble> {
        Self::screen(name).map(|_| ())
    }
    pub fn set(&mut self, name: &str, color: Option<&Color>) -> std::result::Result<(), Trouble> {
        let key = format!("profile {name}");
        let Some(color) = color else {
            if self.held.contains_key(name) {
                guard::undo(&key)?;
                self.held.remove(name);
                self.clean(name, Path::new(""));
            }
            return Ok(());
        };
        // Read each time, because the user can choose a profile meanwhile.
        let s = Self::screen(name)?;
        let shown = s.profile.unwrap_or_default();
        let (profile, source) = if !ours(&self.folder, &shown) {
            (shown.clone(), s.source)
        } else if let Some(old) = self.held.get(name) {
            (old.profile.clone(), old.source.clone())
        } else {
            // An earlier run left it and could not undo it.
            (String::new(), "sRGB".into())
        };
        let step = Undo {
            name: name.to_owned(),
            uuid: s.uuid,
            folder: self.folder.clone(),
            profile,
            source,
        };
        let curves = [0, 1, 2].map(|ch| ramp(color, ch, 1024));
        // A new name each time, because KWin reads a path only once.
        self.count += 1;
        let file = self
            .folder
            .join(format!("{}-{name}-{}.icc", process::id(), self.count));
        fs::create_dir_all(&self.folder).map_err(err)?;
        fs::write(&file, icc::profile(boost(color.vibrance), &curves)).map_err(err)?;
        let show = || choose(name, &file.to_string_lossy(), "ICC");
        let result = if self.held.get(name) == Some(&step) {
            guard::again(&key, show)
        } else {
            guard::change(&key, vec![Step::Profile(step.clone())], true, show)
        };
        // Also after an error, because KWin may have got it in the end.
        self.held.insert(name.to_owned(), step);
        result.and_then(|r| r)?;
        self.clean(name, &file);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TEXT: &str = "\x1b[01;32mOutput: \x1b[0;0m1 eDP-1 6f2d8f0e-1\n\
        \t\x1b[01;32menabled\x1b[0;0m\n\
        \x1b[01;33m\tHDR: \x1b[0;0mdisabled\n\
        \x1b[01;33m\tWide Color Gamut: \x1b[0;0mincapable\n\
        \x1b[01;33m\tICC profile: \x1b[0;0m/home/me/my screen.v2.icc\n\
        \x1b[01;33m\tColor profile source: \x1b[0;0mICC\n\
        \x1b[01;32mOutput: \x1b[0;0m2 DP-2 77\n\
        \x1b[01;33m\tHDR: \x1b[0;0menabled\n\
        \x1b[01;33m\tICC profile: \x1b[0;0mnone\n\
        \x1b[01;33m\tColor profile source: \x1b[0;0msRGB\n\
        \x1b[01;32mOutput: \x1b[0;0m3 Virtual-1 \n\
        \x1b[01;33m\tICC profile: \x1b[0;0mincapable\n";

    #[test]
    fn reads_kscreen_doctor() {
        let all = parse(TEXT);
        assert_eq!(all.len(), 3);
        assert_eq!(all[0].name, "eDP-1");
        assert_eq!(all[0].uuid, "6f2d8f0e-1");
        assert_eq!(all[0].profile.as_deref(), Some("/home/me/my screen.v2.icc"));
        assert_eq!((all[0].source.as_str(), all[0].hdr), ("ICC", false));
        assert_eq!((all[1].profile.as_deref(), all[1].hdr), (Some(""), true));
        assert_eq!(all[2].profile, None);
    }

    #[test]
    fn the_step_follows_the_monitor() {
        let mut step = Undo {
            name: "eDP-1".into(),
            uuid: "77".into(),
            folder: "/run/user/1/quant/icc".into(),
            profile: String::new(),
            source: "EDID".into(),
        };
        let all = parse(TEXT);
        assert_eq!(step.find(&all).unwrap().name, "DP-2");
        // Another monitor at the same connector is not the one.
        step.uuid = "gone".into();
        assert!(step.find(&all).is_none());
        let mut all = all;
        all[0].profile = Some("/run/user/1/quant/icc/7-eDP-1-1.icc".into());
        assert_eq!(step.find(&all).unwrap().name, "eDP-1");
        assert!(ours(&step.folder, "/run/user/1/quant/icc/7-DP-2-1.icc"));
        assert!(!ours(&step.folder, "/home/me/my.icc") && !ours(&step.folder, ""));
    }
}
