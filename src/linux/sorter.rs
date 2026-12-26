//! Auto Sorter: rule-based file organizer with preview, safe moves and undo.
use super::{ACCENT, MUTED, RED, TEXT, config_dir, tr};
use eframe::egui::{
    self, Button, ComboBox, Context, DragValue, Label, RichText, TextEdit, Ui, vec2,
};
use quant::{engine::err, system};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    fs,
    io::{Read, Write},
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    sync::mpsc,
    time::SystemTime,
};

type R<T> = std::result::Result<T, String>;

#[derive(Clone, PartialEq, Serialize, Deserialize, Default, Debug)]
struct Rule {
    folder: String,
    ext: String,
    words: String,
    exclude: String,
    group: String,
    min_mb: u32,
    days: u32,
    enabled: bool,
    ignore: bool,
}
impl Rule {
    fn new(folder: &str, ext: &str, words: &str) -> Self {
        Self {
            folder: folder.into(),
            ext: ext.into(),
            words: words.into(),
            group: "none".into(),
            enabled: true,
            ..Default::default()
        }
    }
    fn matches(&self, item: &Item) -> bool {
        let words = |s: &str| {
            s.split([',', ';'])
                .map(str::trim)
                .any(|w| !w.is_empty() && item.key.contains(&w.to_lowercase()))
        };
        self.enabled
            && (self.ext.trim().is_empty()
                || self.ext.split([',', ';', ' ']).any(|s| {
                    let ext = s.trim().trim_start_matches("*.").trim_start_matches('.');
                    !ext.is_empty() && (ext == "*" || ext.eq_ignore_ascii_case(&item.ext))
                }))
            && (self.words.trim().is_empty() || words(&self.words))
            && !words(&self.exclude)
            && item.stamp.len >= self.min_mb as u64 * 1048576
            && item.age >= self.days as u64
    }
    fn dest(&self, item: &Item) -> String {
        let mut folder = self.folder.trim().replace('\\', "/");
        let group = match self.group.as_str() {
            "year" => item.month.get(..4).unwrap_or(""),
            "month" => &item.month,
            "type" => &item.ext,
            _ => "",
        };
        if !group.is_empty() {
            folder.push('/');
            folder.push_str(group)
        }
        folder
    }
}
const PHOTOS: &str = "jpg, jpeg, heic, heif, png, webp, avif, raw, cr2, cr3, arw, nef, dng, bmp, tif, tiff, gif, jxl";
const GAMES: &str = "steam://rungameid, steam://run/, steamapps, com.epicgames.launcher://apps, epic games, riot games, battle.net, gog galaxy, ubisoft connect, xboxgames, minecraft, roblox, valorant, tarkov, fortnite, counter-strike, league of legends";
fn defaults(en: bool) -> Vec<Rule> {
    let t = |a, b| tr(en, a, b);
    vec![
        Rule::new(
            t("Hry", "Games"),
            "lnk, url, desktop, exe, appref-ms",
            GAMES,
        ),
        Rule::new(t("Aplikace", "Apps"), "lnk, url, desktop, appref-ms", ""),
        Rule::new(
            t("Fotky/Snímky obrazovky", "Photos/Screenshots"),
            PHOTOS,
            "screenshot, snímek obrazovky, screen shot, výstřižek, snimek obrazovky",
        ),
        Rule::new(t("Fotky", "Photos"), PHOTOS, ""),
        Rule::new(
            t("Videa", "Videos"),
            "mp4, mov, avi, mkv, webm, m4v, wmv, flv, mpg, mpeg",
            "",
        ),
        Rule::new(
            t("Hudba", "Music"),
            "mp3, wav, flac, ogg, aac, opus, m4a, wma",
            "",
        ),
        Rule::new(
            t("Dokumenty", "Documents"),
            "doc, docx, pdf, odt, txt, csv, xls, xlsx, ppt, pptx, rtf, md, ods, epub",
            "",
        ),
        Rule::new(
            t("Archivy", "Archives"),
            "zip, 7z, rar, tar, gz, bz2, xz, iso",
            "",
        ),
        Rule::new(
            t("Instalace", "Installers"),
            "exe, msi, msix, appx, appimage, deb, rpm",
            "install, setup, installer, instalace",
        ),
        Rule::new(
            t("Instalace", "Installers"),
            "msi, msix, appx, appimage, deb, rpm",
            "",
        ),
        Rule::new(
            t("Grafika", "Design"),
            "psd, svg, ai, blend, kra, xcf, fig",
            "",
        ),
    ]
}

#[derive(Clone, PartialEq, Serialize, Deserialize, Default, Debug)]
#[serde(default)]
pub struct Config {
    profile: String,
    profiles: BTreeMap<String, Vec<Rule>>,
}
impl Config {
    fn ensure(&mut self, en: bool) {
        if self.profiles.is_empty() {
            self.profile = tr(en, "Základní", "Default").into();
            self.profiles.insert(self.profile.clone(), defaults(en));
        } else if !self.profiles.contains_key(&self.profile) {
            self.profile = self.profiles.keys().next().unwrap().clone();
        }
    }
    fn copy(&mut self, name: &str) -> bool {
        let name = name.trim();
        if name.is_empty()
            || self
                .profiles
                .keys()
                .any(|key| key.to_lowercase() == name.to_lowercase())
        {
            return false;
        }
        self.profiles
            .insert(name.to_owned(), self.profiles[&self.profile].clone());
        self.profile = name.to_owned();
        true
    }
}

fn component(name: &str) -> bool {
    if name.is_empty()
        || name.len() > 240
        || name.starts_with('.')
        || name.ends_with(['.', ' '])
        || name
            .chars()
            .any(|c| c.is_control() || r#"\/:*?"<>|"#.contains(c))
    {
        return false;
    }
    let base = name
        .split('.')
        .next()
        .unwrap()
        .trim_end()
        .to_ascii_uppercase();
    !matches!(
        base.as_str(),
        "CON" | "AUX" | "PRN" | "NUL" | "CONIN$" | "CONOUT$"
    ) && !((base.starts_with("COM") || base.starts_with("LPT")) && base.chars().count() == 4)
}
fn valid(folder: &str) -> bool {
    folder.split(['\\', '/']).count() <= 8 && folder.split(['\\', '/']).all(component)
}
fn acceptable(m: &fs::Metadata) -> bool {
    !m.file_type().is_symlink()
}
#[derive(Clone, PartialEq, Eq, Debug, Serialize, Deserialize, Default)]
struct Stamp {
    volume: u64,
    index: u64,
    len: u64,
    modified: i64,
    modified_ns: i64,
}
fn stamp(path: &Path) -> R<Stamp> {
    let m = fs::symlink_metadata(path).map_err(err)?;
    if !m.is_file() || !acceptable(&m) {
        return Err("file".into());
    }
    Ok(Stamp {
        volume: m.dev(),
        index: m.ino(),
        len: m.len(),
        modified: m.mtime(),
        modified_ns: m.mtime_nsec(),
    })
}
struct Item {
    name: String,
    ext: String,
    key: String,
    stamp: Stamp,
    month: String,
    age: u64,
    folder: String,
    selected: bool,
}
fn shortcut(path: &Path) -> String {
    // Match launcher markers in the shortcut without resolving, opening or running its target.
    let mut buf = Vec::new();
    if let Ok(f) = fs::File::open(path) {
        let _ = f.take(65536).read_to_end(&mut buf);
    }
    buf.retain(|b| *b != 0);
    let s = String::from_utf8_lossy(&buf).to_lowercase();
    GAMES
        .split(", ")
        .filter(|g| s.contains(g))
        .collect::<Vec<_>>()
        .join(" ")
}
fn protected_root(root: &Path) -> bool {
    let Ok(resolved) = root.canonicalize() else {
        return true;
    };
    if resolved.parent().is_none() {
        return true;
    }
    let exe = std::env::current_exe()
        .ok()
        .and_then(|p| p.canonicalize().ok());
    if exe
        .as_ref()
        .and_then(|p| p.parent())
        .is_some_and(|p| resolved.starts_with(p) && p.join("tools").is_dir())
    {
        return true;
    }
    if resolved.starts_with(config_dir())
        || resolved.starts_with(super::cache_dir())
        || ["/proc", "/sys", "/dev", "/run"]
            .iter()
            .any(|p| resolved.starts_with(p))
    {
        return true;
    }
    false
}
fn scan(root: &Path, rules: &[Rule]) -> R<(Vec<Item>, usize)> {
    let mut files = vec![];
    let mut skipped = 0;
    if protected_root(root) {
        return Err("protected".into());
    }
    for entry in fs::read_dir(root).map_err(err)? {
        skipped += 1;
        let Ok(entry) = entry else { continue };
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        if !component(&name) || name.eq_ignore_ascii_case("desktop.ini") {
            continue;
        }
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if !meta.is_file() || !acceptable(&meta) {
            continue;
        }
        let Ok(stamp) = stamp(&path) else { continue };
        let ext = path
            .extension()
            .unwrap_or_default()
            .to_string_lossy()
            .to_lowercase();
        if matches!(
            ext.as_str(),
            "part" | "crdownload" | "tmp" | "download" | "partial"
        ) {
            continue;
        }
        let mut key = name.to_lowercase();
        if matches!(ext.as_str(), "url" | "lnk" | "desktop") {
            key.push(' ');
            key.push_str(&shortcut(&path));
        }
        let m = meta.modified().unwrap_or(SystemTime::now());
        let month = chrono::DateTime::<chrono::Local>::from(m)
            .format("%Y-%m")
            .to_string();
        let age = m.elapsed().unwrap_or_default().as_secs() / 86400;
        let mut item = Item {
            name,
            ext,
            key,
            stamp,
            month,
            age,
            folder: String::new(),
            selected: false,
        };
        if let Some(rule) = rules.iter().find(|r| r.matches(&item))
            && !rule.ignore
        {
            item.folder = rule.dest(&item);
            item.selected = valid(&item.folder);
        }
        files.push(item);
        skipped -= 1;
    }
    files.sort_by_cached_key(|f| (!f.selected, f.folder.to_lowercase(), f.name.to_lowercase()));
    Ok((files, skipped))
}

#[derive(Clone, Serialize, Deserialize)]
struct Operation {
    name: String,
    folder: String,
    stamp: Stamp,
}
impl Operation {
    fn paths(&self, root: &Path) -> R<(PathBuf, PathBuf)> {
        if !valid(&self.folder) || !component(&self.name) {
            return Err("path".into());
        }
        Ok((
            root.join(&self.name),
            root.join(&self.folder).join(&self.name),
        ))
    }
}
#[derive(Serialize, Deserialize, Clone)]
struct Batch {
    root: PathBuf,
    when: String,
    moves: Vec<Operation>,
    created: Vec<PathBuf>,
}
impl Batch {
    fn from_items(root: &Path, items: &[Item]) -> Self {
        let moves = items
            .iter()
            .filter(|i| i.selected)
            .map(|i| Operation {
                name: i.name.clone(),
                folder: i.folder.clone(),
                stamp: i.stamp.clone(),
            })
            .collect();
        Self {
            root: root.to_path_buf(),
            when: chrono::Local::now().format("%Y-%m-%d  %H:%M").to_string(),
            moves,
            created: vec![],
        }
    }
}

// No component in a destination may route through a symlink.
fn check_dirs(root: &Path, folder: &str, mut create: Option<&mut Vec<PathBuf>>) -> R<()> {
    if !valid(folder) {
        return Err("path".into());
    }
    let mut sub = PathBuf::new();
    for part in folder.split(['\\', '/']) {
        sub.push(part);
        let full = root.join(&sub);
        if !full.try_exists().map_err(err)? {
            if let Some(dirs) = create.as_mut() {
                fs::create_dir(&full).map_err(err)?;
                dirs.push(sub.clone());
            } else {
                return Err("folder".into());
            }
        }
        let m = fs::symlink_metadata(&full).map_err(err)?;
        if !m.is_dir() || !acceptable(&m) {
            return Err("folder".into());
        }
    }
    Ok(())
}
fn move_one(root: &Path, op: &Operation, create: Option<&mut Vec<PathBuf>>) -> R<()> {
    let (a, b) = op.paths(root)?;
    let undo = create.is_none();
    let (from, to) = if undo { (b, a) } else { (a, b) };
    if undo {
        check_dirs(root, &op.folder, None)?;
    }
    if stamp(&from)? != op.stamp {
        return Err("changed".into());
    }
    if !undo {
        check_dirs(root, &op.folder, create)?;
    }
    system::move_without_overwrite(&from, &to)?;
    Ok(())
}

#[derive(Default, Serialize, Deserialize)]
struct History {
    batches: Vec<Batch>,
}
impl History {
    fn load(path: &Path) -> R<Self> {
        if !path.try_exists().map_err(err)? {
            return Ok(Self::default());
        }
        serde_json::from_slice(&fs::read(path).map_err(err)?).map_err(err)
    }
    fn store(&self, path: &Path) -> R<()> {
        fs::create_dir_all(path.parent().ok_or("folder")?).map_err(err)?;
        let mut temp = tempfile::NamedTempFile::new_in(path.parent().unwrap()).map_err(err)?;
        temp.write_all(&serde_json::to_vec(self).map_err(err)?)
            .map_err(err)?;
        temp.as_file().sync_all().map_err(err)?;
        temp.persist(path).map_err(err)?;
        Ok(())
    }
    fn run(path: &Path, batch: Option<Batch>) -> R<Report> {
        let undo = batch.is_none();
        let mut history = Self::load(path)?;
        if let Some(b) = batch {
            if !b.root.is_absolute() || b.root.parent().is_none() || !b.root.is_dir() {
                return Err("folder".into());
            }
            if b.moves.is_empty() {
                return Err("empty".into());
            }
            // Record intent first, so an interruption leaves enough information to undo.
            history.batches.push(b);
            history.store(path)?;
        }
        let mut b = history.batches.pop().ok_or("empty")?;
        if !b.root.is_absolute() || b.root.parent().is_none() || !b.root.is_dir() {
            return Err("folder".into());
        }
        let mut report = Report::default();
        b.moves.retain(|op| {
            if undo
                && let Ok((orig, _)) = op.paths(&b.root)
                && stamp(&orig).ok().as_ref() == Some(&op.stamp)
            {
                return false;
            }
            let result = move_one(&b.root, op, if undo { None } else { Some(&mut b.created) });
            if result.is_ok() {
                report.success += 1;
            } else {
                report.failed.push(op.name.clone());
            }
            result.is_ok() != undo
        });
        if undo || b.moves.is_empty() {
            for sub in b.created.iter().rev() {
                if let Some(s) = sub.to_str()
                    && check_dirs(&b.root, s, None).is_ok()
                {
                    let _ = fs::remove_dir(b.root.join(sub));
                }
            }
        }
        if !b.moves.is_empty() {
            history.batches.push(b);
        }
        history.store(path)?;
        Ok(report)
    }
}

#[derive(Default)]
struct Report {
    success: usize,
    failed: Vec<String>,
}
enum Finished {
    Scan(Vec<Item>, usize),
    Moved(Report, bool),
}

fn history_path() -> PathBuf {
    config_dir().join("sorter-history.json")
}

fn user_dir(key: &str, fallback: &str) -> PathBuf {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."));
    let config = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".config"));
    if let Ok(text) = fs::read_to_string(config.join("user-dirs.dirs")) {
        let prefix = format!("XDG_{key}_DIR=");
        for line in text.lines() {
            if let Some(value) = line.trim().strip_prefix(&prefix) {
                let value = value.trim().trim_matches('"');
                return PathBuf::from(value.replace("$HOME", &home.to_string_lossy()));
            }
        }
    }
    home.join(fallback)
}

#[derive(Default)]
pub struct Panel {
    root: PathBuf,
    tab: usize,
    edit: Option<(Option<usize>, Rule)>,
    confirm: bool,
    pending: Option<mpsc::Receiver<R<Finished>>>,
    items: Vec<Item>,
    scanned: bool,
    skipped: usize,
    report: Option<(Report, bool)>,
    error: String,
    filter: String,
    bulk: String,
    history: Option<History>,
    page: usize,
    profile_name: String,
    remove_profile: bool,
    manage: bool,
}
impl Panel {
    pub fn working(&self) -> bool {
        self.pending.is_some()
    }
    fn invalidate(&mut self) {
        self.items.clear();
        self.scanned = false;
        self.confirm = false;
        self.filter.clear();
        self.bulk.clear();
        self.page = 0;
        self.report = None;
        self.error.clear();
    }
    fn work(&mut self, job: impl FnOnce() -> R<Finished> + Send + 'static) {
        let (tx, rx) = mpsc::channel();
        self.pending = Some(rx);
        self.error.clear();
        self.confirm = false;
        std::thread::spawn(move || {
            let _ = tx.send(job());
        });
    }
    pub fn poll(&mut self, ctx: &Context) {
        let Some(rx) = &self.pending else { return };
        match rx.try_recv() {
            Err(mpsc::TryRecvError::Empty) => {
                ctx.request_repaint_after(std::time::Duration::from_millis(100));
                return;
            }
            Err(_) => self.error = "failed".into(),
            Ok(Err(e)) => self.error = e,
            Ok(Ok(Finished::Scan(items, skipped))) => {
                self.scanned = true;
                self.items = items;
                self.skipped = skipped;
                self.page = 0;
            }
            Ok(Ok(Finished::Moved(result, undo))) => {
                self.invalidate();
                self.history = None;
                self.report = Some((result, undo));
            }
        }
        self.pending = None;
    }

    fn ensure_root(&mut self) {
        if self.root.as_os_str().is_empty() {
            let desktop = user_dir("DESKTOP", "Desktop");
            let downloads = user_dir("DOWNLOAD", "Downloads");
            self.root = [desktop, downloads]
                .into_iter()
                .find(|p| p.is_dir())
                .unwrap_or_else(|| {
                    std::env::var_os("HOME")
                        .map(PathBuf::from)
                        .unwrap_or_else(|| PathBuf::from("."))
                });
        }
    }

    pub fn ui(&mut self, ui: &mut Ui, en: bool, cfg: &mut Config) {
        let t = |a: &'static str, b: &'static str| tr(en, a, b);
        self.ensure_root();
        cfg.ensure(en);
        if self.pending.is_some() {
            ui.horizontal(|ui| {
                ui.spinner();
                ui.label(t("Zpracovávám soubory…", "Processing files…"));
            });
            ui.ctx()
                .request_repaint_after(std::time::Duration::from_millis(100));
            return;
        }
        if self.edit.is_some() {
            let rules = cfg.profiles.get_mut(&cfg.profile).unwrap();
            edit_rule(
                ui,
                en,
                &mut self.edit,
                rules,
                &mut self.confirm,
                &mut self.report,
            );
            return;
        }
        ui.horizontal(|ui| {
            let before = self.tab;
            for (tab, cs, e) in [
                (0, "Náhled", "Preview"),
                (1, "Pravidla", "Rules"),
                (2, "Vrátit", "Undo"),
            ] {
                ui.selectable_value(&mut self.tab, tab, t(cs, e));
            }
            if before != self.tab {
                self.confirm = false;
                self.remove_profile = false;
                self.report = None;
                self.error.clear();
            }
        });
        ui.add_space(6.);
        if !self.error.is_empty() {
            let msg = match self.error.as_str() {
                "protected" => t(
                    "Vyber plochu nebo vlastní složku mimo instalaci programu.",
                    "Choose your desktop or a folder outside the program directory.",
                ),
                "folder" => t(
                    "Původní složka není dostupná.",
                    "Original folder unavailable.",
                ),
                _ => t(
                    "Operace se nezdařila. Zkontroluj přístup ke složce.",
                    "Operation failed. Check folder access.",
                ),
            };
            ui.colored_label(RED, msg).on_hover_text(&self.error);
        }
        if let Some((r, undo)) = &self.report {
            ui.colored_label(
                ACCENT,
                format!(
                    "{}  {}",
                    if *undo {
                        t("Vráceno", "Restored")
                    } else {
                        t("Přesunuto", "Moved")
                    },
                    r.success
                ),
            );
            if !r.failed.is_empty() {
                ui.colored_label(
                    RED,
                    format!(
                        "{} {} · {}",
                        t("Vynecháno", "Skipped"),
                        r.failed.len(),
                        t(
                            "Název už existuje, soubor se změnil nebo není dostupný.",
                            "Name conflict, file changed or unavailable."
                        )
                    ),
                );
                for item in r.failed.iter().take(10) {
                    ui.add(Label::new(item).truncate());
                }
            }
        }
        match self.tab {
            1 => self.rules_tab(ui, en, cfg),
            2 => self.undo_tab(ui, en),
            _ => {
                let profile = cfg.profile.clone();
                let rules = cfg.profiles.get(&profile).cloned().unwrap_or_default();
                self.preview_tab(ui, en, &profile, &rules);
            }
        }
    }

    fn rules_tab(&mut self, ui: &mut Ui, en: bool, cfg: &mut Config) {
        let t = |a: &'static str, b: &'static str| tr(en, a, b);
        let names: Vec<String> = cfg.profiles.keys().cloned().collect();
        let old_profile = cfg.profile.clone();
        ui.horizontal(|ui| {
            let selected = cfg.profile.clone();
            ComboBox::from_id_salt("sorter-profile")
                .width((ui.available_width() - 130.).max(120.))
                .selected_text(selected)
                .show_ui(ui, |ui| {
                    for name in &names {
                        ui.selectable_value(&mut cfg.profile, name.clone(), name);
                    }
                });
            if ui.button(t("Profily…", "Profiles…")).clicked() {
                self.manage = !self.manage;
                self.remove_profile = false;
            }
        });
        if old_profile != cfg.profile {
            self.invalidate();
            self.remove_profile = false;
        }
        if self.manage {
            ui.label(t(
                "Kopírovat pravidla do nového profilu",
                "Copy rules to a new profile",
            ));
            ui.add(
                TextEdit::singleline(&mut self.profile_name).margin(eframe::egui::Margin::symmetric(9, 7))
                    .hint_text(t("Např. Škola", "e.g. School"))
                    .desired_width(f32::INFINITY),
            );
            let can = !self.profile_name.trim().is_empty()
                && !cfg
                    .profiles
                    .keys()
                    .any(|k| k.to_lowercase() == self.profile_name.trim().to_lowercase());
            if ui
                .add_enabled(can, Button::new(t("Vytvořit kopii", "Create copy")))
                .clicked()
                && cfg.copy(&self.profile_name)
            {
                self.profile_name.clear();
                self.invalidate();
                self.remove_profile = false;
                self.manage = false;
            }
            if cfg.profiles.len() > 1
                && ui
                    .button(if self.remove_profile {
                        t("Potvrdit smazání profilu", "Confirm profile removal")
                    } else {
                        t("Smazat aktivní profil…", "Delete current profile…")
                    })
                    .clicked()
            {
                if self.remove_profile {
                    cfg.profiles.remove(&cfg.profile);
                    cfg.ensure(en);
                    self.invalidate();
                    self.remove_profile = false;
                } else {
                    self.remove_profile = true;
                }
            }
            return;
        }
        let rules = cfg.profiles.get_mut(&cfg.profile).unwrap();
        ui.horizontal(|ui| {
            if ui.button(t("+ Nové pravidlo", "+ New rule")).clicked() {
                self.confirm = false;
                self.edit = Some((None, Rule::new("", "", "")));
            }
            if ui.button(t("+ Rodinné fotky", "+ Family photos")).clicked() {
                self.confirm = false;
                self.edit = Some((None, family(en)));
            }
        });
        ui.label(
            RichText::new(t(
                "Vyhrává první shoda shora. Klikni na název pro úpravy.",
                "First match wins. Click a name to edit.",
            ))
            .size(12.)
            .color(MUTED),
        );
        let mut swap = None;
        let mut open_edit = None;
        for i in 0..rules.len() {
            ui.horizontal(|ui| {
                if ui.checkbox(&mut rules[i].enabled, "").changed() {
                    self.invalidate();
                }
                let title = if rules[i].ignore {
                    format!("{} · {}", t("Vynechat", "Skip"), rules[i].folder)
                } else {
                    rules[i].folder.clone()
                };
                if ui.horizontal(|ui| ui
                    .add(Button::new(title).min_size(vec2(ui.available_width() - 74., 28.)))).inner
                    .clicked()
                {
                    self.confirm = false;
                    open_edit = Some((Some(i), rules[i].clone()));
                }
                if ui.add_enabled(i > 0, Button::new("↑")).clicked() {
                    swap = Some((i, i - 1));
                }
                if ui
                    .add_enabled(i + 1 < rules.len(), Button::new("↓"))
                    .clicked()
                {
                    swap = Some((i, i + 1));
                }
            });
        }
        if let Some((a, b)) = swap {
            rules.swap(a, b);
            self.invalidate();
        }
        if let Some(ed) = open_edit {
            self.edit = Some(ed);
        }
        ui.label(
            RichText::new(t(
                "Hry se poznávají podle názvu a značek spouštěče v zástupci. Před přesunem zkontroluj výběr.",
                "Games are matched by name and launcher markers in shortcuts. Review matches before moving.",
            ))
            .size(12.)
            .color(MUTED),
        );
        if self.confirm {
            ui.horizontal(|ui| {
                if ui.button(t("Zrušit", "Cancel")).clicked() {
                    self.confirm = false;
                }
                if ui
                    .button(t("Obnovit výchozí", "Restore defaults"))
                    .clicked()
                {
                    *rules = defaults(en);
                    self.invalidate();
                }
            });
        } else if ui
            .button(t("Obnovit výchozí pravidla…", "Restore default rules…"))
            .clicked()
        {
            self.confirm = true;
        }
    }

    fn undo_tab(&mut self, ui: &mut Ui, en: bool) {
        let t = |a: &'static str, b: &'static str| tr(en, a, b);
        if self.history.is_none() {
            match History::load(&history_path()) {
                Ok(history) => self.history = Some(history),
                Err(e) => {
                    ui.colored_label(RED, e);
                    return;
                }
            }
        }
        let Some(b) = self.history.as_ref().and_then(|x| x.batches.last()) else {
            ui.label(
                RichText::new(t(
                    "Po prvním úklidu tu můžeš vrátit přesuny v opačném pořadí.",
                    "After sorting you can undo batches here, newest first.",
                ))
                .color(MUTED),
            );
            return;
        };
        ui.label(RichText::new(format!("{}  ·  {}", b.when, b.moves.len())).strong());
        ui.add(Label::new(b.root.display().to_string()).truncate())
            .on_hover_text(b.root.display().to_string());
        if ui.horizontal(|ui| ui
            .add(Button::new(
                RichText::new(t("Vrátit poslední úklid", "Undo last sort")).color(super::BG).family(super::bold_family()),
            ).fill(super::ACCENT))).inner
            .clicked()
        {
            self.work(|| History::run(&history_path(), None).map(|r| Finished::Moved(r, true)));
            return;
        }
        ui.label(
            RichText::new(t(
                "Změněné soubory a obsazená jména přeskočím. Potom můžeš vrácení zopakovat.",
                "Changed files and name conflicts are skipped. You can retry later.",
            ))
            .size(12.)
            .color(MUTED),
        );
        for op in b.moves.iter().take(150) {
            ui.add(Label::new(format!("{}  /  {}", op.folder, op.name)).truncate());
        }
    }

    fn preview_tab(&mut self, ui: &mut Ui, en: bool, profile: &str, rules: &[Rule]) {
        let t = |a: &'static str, b: &'static str| tr(en, a, b);
        let width = ui.available_width();
        if self.confirm {
            let batch = Batch::from_items(&self.root, &self.items);
            let mut totals = BTreeMap::new();
            for m in &batch.moves {
                *totals.entry(m.folder.clone()).or_insert(0) += 1;
            }
            ui.label(
                RichText::new(format!(
                    "{}  {}",
                    t("Přesunout soubory", "Move files"),
                    batch.moves.len()
                ))
                .strong(),
            );
            ui.label(self.root.display().to_string());
            ui.colored_label(
                MUTED,
                t(
                    "Přesunou se všechny označené soubory i mimo filtr. Existující soubory zůstanou beze změny.",
                    "All checked files across filters will move. Existing files are never replaced.",
                ),
            );
            ui.horizontal(|ui| {
                if ui.button(t("Zpět", "Back")).clicked() {
                    self.confirm = false;
                }
                if ui.horizontal(|ui| ui
                    .add(Button::new(
                        RichText::new(t("Potvrdit přesun", "Confirm move")).color(super::BG).family(super::bold_family()),
                    ).fill(super::ACCENT))).inner
                    .clicked()
                {
                    self.work(move || {
                        History::run(&history_path(), Some(batch))
                            .map(|r| Finished::Moved(r, false))
                    });
                }
            });
            for (folder, n) in totals {
                ui.add(Label::new(format!("{n}  ·  {folder}")).truncate());
            }
            return;
        }
        ui.horizontal(|ui| {
            let path = self.root.display().to_string();
            ui.add(Label::new(RichText::new(path).strong()).truncate())
                .on_hover_text(self.root.display().to_string());
            if ui.button(t("Změnit", "Change")).clicked()
                && let Some(root) = rfd::FileDialog::new().pick_folder()
            {
                self.root = root;
                self.invalidate();
            }
        });
        if !self.scanned {
            ui.horizontal(|ui| {
                if ui.button(t("Plocha", "Desktop")).clicked() {
                    let dir = user_dir("DESKTOP", "Desktop");
                    if dir.is_dir() {
                        self.root = dir;
                        self.invalidate();
                    }
                }
                if ui.button(t("Stažené", "Downloads")).clicked() {
                    let dir = user_dir("DOWNLOAD", "Downloads");
                    if dir.is_dir() {
                        self.root = dir;
                        self.invalidate();
                    }
                }
            });
            let count = rules.iter().filter(|r| r.enabled).count();
            ui.label(
                RichText::new(format!(
                    "{}  ·  {} {}",
                    profile,
                    count,
                    t("aktivních pravidel", "active rules")
                ))
                .size(12.)
                .color(MUTED),
            );
            if ui.horizontal(|ui| ui
                .add(Button::new(
                    RichText::new(t("Zobrazit náhled", "Preview changes")).color(super::BG).family(super::bold_family()),
                ).fill(super::ACCENT))).inner
                .clicked()
            {
                let root = self.root.clone();
                let rules = rules.to_vec();
                self.invalidate();
                self.work(move || scan(&root, &rules).map(|(items, n)| Finished::Scan(items, n)));
            }
            ui.label(
                RichText::new(t(
                    "Jen soubory a zástupci přímo v této složce. Podsložky zůstanou na místě. Přesun potvrdíš až po kontrole.",
                    "Reviews files and shortcuts in this folder only. Subfolders stay in place. Nothing moves until you confirm.",
                ))
                .size(12.)
                .color(MUTED),
            );
            return;
        }
        let selected = self.items.iter().filter(|i| i.selected).count();
        let mut rescan = false;
        ui.horizontal(|ui| {
            if ui.button(t("Načíst znovu", "Rescan")).clicked() {
                rescan = true;
            }
            if ui
                .add_enabled(
                    selected > 0,
                    Button::new(format!(
                        "{}  ·  {selected}",
                        t("Zkontrolovat", "Review moves")
                    )),
                )
                .clicked()
            {
                self.confirm = true;
            }
        });
        if self.items.is_empty() {
            ui.label(t("Žádné vhodné soubory.", "No eligible files."));
        } else {
            review_items(ui, self, rules, en);
        }
        ui.colored_label(
            MUTED,
            format!(
                "{} {}  ·  {} {}",
                self.items.len(),
                t("souborů", "files"),
                self.skipped,
                t("chráněných nebo složek", "protected or folders")
            ),
        );
        if rescan {
            let root = self.root.clone();
            let rules = rules.to_vec();
            self.invalidate();
            self.work(move || scan(&root, &rules).map(|(items, n)| Finished::Scan(items, n)));
        }
        let _ = width;
    }
}

fn family(en: bool) -> Rule {
    Rule::new(
        tr(en, "Fotky/Rodina", "Photos/Family"),
        PHOTOS,
        "rodina, family, babička, grandma",
    )
}

fn assign_folder(items: &mut [Item], filter: &str, folder: &str) {
    let folder = folder.replace('\\', "/");
    let filter = filter.trim().to_lowercase();
    for item in items
        .iter_mut()
        .filter(|item| item.name.to_lowercase().contains(&filter))
    {
        item.folder = folder.clone();
        item.selected = true;
    }
}

fn review_targets(rules: &[Rule], items: &[Item], en: bool) -> Vec<(String, String)> {
    let mut targets: Vec<(String, String)> =
        vec![(String::new(), tr(en, "Ponechat", "Keep here").to_owned())];
    for r in rules.iter().filter(|r| r.enabled && !r.ignore) {
        let folder = r.folder.replace('\\', "/");
        if !targets.iter().any(|(s, _)| s == &folder) {
            targets.push((folder.clone(), folder));
        }
    }
    for i in items {
        let folder = i.folder.replace('\\', "/");
        if !folder.is_empty() && !targets.iter().any(|(s, _)| s == &folder) {
            targets.push((folder.clone(), folder));
        }
        if targets.len() > 128 {
            break;
        }
    }
    targets
}

fn review_items(ui: &mut Ui, p: &mut Panel, rules: &[Rule], en: bool) {
    let t = |a: &'static str, b: &'static str| tr(en, a, b);
    ui.horizontal(|ui| {
        ui.add(
            TextEdit::singleline(&mut p.filter).margin(eframe::egui::Margin::symmetric(9, 7))
                .hint_text(t("Hledat soubor…", "Find a file…"))
                .desired_width((ui.available_width() - 130.).max(100.)),
        );
        let query = p.filter.trim().to_lowercase();
        let matches = |i: &Item| i.name.to_lowercase().contains(&query);
        let all = p
            .items
            .iter()
            .filter(|i| matches(i) && valid(&i.folder))
            .all(|i| i.selected);
        if ui
            .button(if all {
                t("Zrušit výběr", "Uncheck all")
            } else {
                t("Vybrat vše", "Select all")
            })
            .clicked()
        {
            for i in p.items.iter_mut().filter(|i| matches(i)) {
                i.selected = !all && valid(&i.folder);
            }
        }
    });
    ui.collapsing(
        t("Vlastní cíl pro filtr", "Custom folder for filtered files"),
        |ui| {
            ui.horizontal(|ui| {
                ui.add(
                    TextEdit::singleline(&mut p.bulk).margin(eframe::egui::Margin::symmetric(9, 7))
                        .hint_text(t("Fotky/Rodina", "Photos/Family"))
                        .desired_width((ui.available_width() - 96.).max(100.)),
                );
                if ui
                    .add_enabled(valid(&p.bulk), Button::new(t("Přiřadit", "Assign")))
                    .clicked()
                {
                    assign_folder(&mut p.items, &p.filter, &p.bulk);
                }
            });
            ui.label(
                RichText::new(t(
                    "Přiřadí podsložku všem výsledkům filtru na všech stránkách.",
                    "Assigns a subfolder to every matching file on all pages.",
                ))
                .size(12.)
                .color(MUTED),
            );
        },
    );
    let targets = review_targets(rules, &p.items, en);
    let query = p.filter.trim().to_lowercase();
    let matching: Vec<usize> = p
        .items
        .iter()
        .enumerate()
        .filter(|(_, i)| i.name.to_lowercase().contains(&query))
        .map(|(i, _)| i)
        .collect();
    let pages = matching.len().div_ceil(40).max(1);
    p.page = p.page.min(pages - 1);
    if pages > 1 {
        ui.horizontal(|ui| {
            if ui.button(format!("‹   {} / {pages}", p.page + 1)).clicked() {
                p.page = p.page.saturating_sub(1);
            }
            if ui.button(t("Další ›", "Next ›")).clicked() {
                p.page = (p.page + 1).min(pages - 1);
            }
        });
    }
    if matching.is_empty() {
        ui.label(t("Žádná shoda", "No matches"));
    }
    for &idx in matching.iter().skip(p.page * 40).take(40) {
        let item = &mut p.items[idx];
        let conflict = item.selected && p.root.join(&item.folder).join(&item.name).exists();
        ui.horizontal(|ui| {
            if ui.checkbox(&mut item.selected, "").changed() && !valid(&item.folder) {
                item.selected = false;
            }
            let color = if conflict {
                RED
            } else if item.selected {
                TEXT
            } else {
                MUTED
            };
            ui.add(
                Label::new(RichText::new(&item.name).color(color))
                    .truncate()
                    .halign(egui::Align::LEFT),
            )
            .on_hover_text(&item.name);
            let old = item.folder.clone();
            let selected_name = targets
                .iter()
                .find(|(k, _)| k == &item.folder)
                .map(|(_, v)| v.clone())
                .unwrap_or_else(|| item.folder.clone());
            ComboBox::from_id_salt(("sorter-target", idx))
                .width(150.)
                .selected_text(selected_name)
                .show_ui(ui, |ui| {
                    for (key, label) in &targets {
                        ui.selectable_value(&mut item.folder, key.clone(), label);
                    }
                });
            if item.folder != old {
                item.selected = valid(&item.folder);
            }
        });
        if conflict {
            ui.colored_label(
                RED,
                t(
                    "Cíl existuje, soubor přeskočím.",
                    "Name conflict. This file will be skipped.",
                ),
            );
        }
    }
}

fn edit_rule(
    ui: &mut Ui,
    en: bool,
    edit: &mut Option<(Option<usize>, Rule)>,
    rules: &mut Vec<Rule>,
    confirm: &mut bool,
    report: &mut Option<(Report, bool)>,
) {
    let t = |a: &'static str, b: &'static str| tr(en, a, b);
    let Some((index, rule)) = edit.as_mut() else {
        return;
    };
    let mut close = false;
    ui.horizontal(|ui| {
        if ui.button(t("Zrušit", "Cancel")).clicked() {
            close = true;
        }
        let ok = valid(rule.folder.trim())
            && (!rule.ext.trim().is_empty()
                || !rule.words.trim().is_empty()
                || rule.days > 0
                || rule.min_mb > 0);
        if ui.horizontal(|ui| ui
            .add_enabled(
                ok,
                Button::new(RichText::new(t("Uložit pravidlo", "Save rule")).color(super::BG).family(super::bold_family())).fill(super::ACCENT),
            )).inner
            .clicked()
        {
            rule.folder = rule.folder.trim().replace('\\', "/");
            if let Some(i) = *index {
                rules[i] = rule.clone();
            } else {
                rules.insert(0, rule.clone());
            }
            *report = None;
            close = true;
        }
    });
    if close {
        *edit = None;
        *confirm = false;
        return;
    }
    let ignore = rule.ignore;
    let field = |ui: &mut Ui, label: &str, value: &mut String, hint: &str| {
        ui.label(RichText::new(label).strong());
        ui.add(
            TextEdit::singleline(value).margin(eframe::egui::Margin::symmetric(9, 7))
                .hint_text(hint)
                .desired_width(f32::INFINITY),
        );
    };
    let folder_label = if ignore {
        t("Název pravidla", "Rule name")
    } else {
        t("Cílová podsložka", "Destination subfolder")
    };
    field(
        ui,
        folder_label,
        &mut rule.folder,
        t("Fotky/Rodina", "Photos/Family"),
    );
    if !rule.folder.trim().is_empty() && !valid(rule.folder.trim()) {
        ui.colored_label(
            RED,
            t(
                "Použij platný název podsložky.",
                "Enter a valid relative folder.",
            ),
        );
    }
    field(
        ui,
        t("Přípony · odděl čárkou", "Extensions · comma separated"),
        &mut rule.ext,
        "jpg, jpeg, heic, png",
    );
    field(
        ui,
        t("Název obsahuje alespoň jedno", "Name includes any of"),
        &mut rule.words,
        t("rodina, babička, prázdniny", "family, grandma, vacation"),
    );
    ui.label(
        RichText::new(t(
            "Porovnává názvy souborů. Přípony i název musí souhlasit, pokud vyplníš obojí. Hvězdička * bere všechny typy.",
            "Matches filenames. Both filters must match when filled. Use * for all types.",
        ))
        .size(12.)
        .color(MUTED),
    );
    field(
        ui,
        t("Vynechat názvy obsahující", "Exclude names containing"),
        &mut rule.exclude,
        t("práce, soukromé", "work, private"),
    );
    ui.horizontal(|ui| {
        ui.label(t("Min. velikost (MB)", "Minimum size (MB)"));
        ui.add(DragValue::new(&mut rule.min_mb).range(0..=999999));
    });
    ui.horizontal(|ui| {
        ui.label(t("Min. stáří ve dnech", "Minimum age (days)"));
        ui.add(DragValue::new(&mut rule.days).range(0..=36500));
    });
    ui.checkbox(
        &mut rule.ignore,
        t("Nechat shody na místě", "Keep matches in place"),
    );
    if !rule.ignore {
        ui.label(t(
            "Další členění podle data změny nebo typu",
            "Subfolders by modified date or type",
        ));
        let selected = match rule.group.as_str() {
            "year" => t("Rok", "Year"),
            "month" => t("Rok a měsíc", "Year & month"),
            "type" => t("Přípona", "Extension"),
            _ => t("Žádné", "None"),
        };
        ComboBox::from_id_salt("sorter-group")
            .width(220.)
            .selected_text(selected)
            .show_ui(ui, |ui| {
                for (key, label) in [
                    ("none", t("Žádné", "None")),
                    ("year", t("Rok", "Year")),
                    ("month", t("Rok a měsíc", "Year & month")),
                    ("type", t("Přípona", "Extension")),
                ] {
                    ui.selectable_value(&mut rule.group, key.to_owned(), label);
                }
            });
    }
    ui.checkbox(&mut rule.enabled, t("Pravidlo zapnuté", "Enable rule"));
    let mut duplicate = false;
    let mut delete = false;
    if index.is_some() {
        ui.horizontal(|ui| {
            if ui.button(t("Duplikovat", "Duplicate")).clicked() {
                duplicate = true;
            }
            if ui
                .button(if *confirm {
                    t("Potvrdit smazání", "Confirm removal")
                } else {
                    t("Smazat pravidlo", "Delete rule")
                })
                .clicked()
            {
                delete = true;
            }
        });
    } else {
        ui.label(
            RichText::new(t(
                "Nové pravidlo bude první v pořadí.",
                "New rules go to the top of the list.",
            ))
            .size(12.)
            .color(MUTED),
        );
    }
    if duplicate {
        *index = None;
        *confirm = false;
    } else if delete {
        if *confirm {
            if let Some(i) = *index {
                rules.remove(i);
            }
            *edit = None;
            *confirm = false;
            *report = None;
        } else {
            *confirm = true;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nested_rules_and_undo() {
        let tmp = tempfile::tempdir().unwrap();
        let journal = tmp.path().join("history.json");
        let root = tmp.path().join("Desk");
        fs::create_dir(&root).unwrap();
        let mut rules = defaults(true);
        rules.insert(0, family(true));
        let mut keep = Rule::new("Private", "*", "private");
        keep.ignore = true;
        rules.insert(0, keep);
        for name in [
            "Babička.JPG",
            "private.jpg",
            "photo.png",
            "docs.pdf",
            "Editor.lnk",
            "Game.url",
            "data.unknown",
            "desktop.ini",
            "x.tmp",
        ] {
            fs::write(
                root.join(name),
                if name.ends_with("url") {
                    "[InternetShortcut]\r\nURL=steam://rungameid/100"
                } else {
                    "ok"
                },
            )
            .unwrap();
        }
        fs::create_dir(root.join("Unrelated")).unwrap();
        let (items, skip) = scan(&root, &rules).unwrap();
        assert_eq!(skip, 3);
        assert!(!root.join("Photos").exists());
        let result = History::run(&journal, Some(Batch::from_items(&root, &items))).unwrap();
        assert_eq!(result.success, 5, "{:?}", result.failed);
        for name in [
            "Photos/Family/Babička.JPG",
            "Photos/photo.png",
            "Documents/docs.pdf",
            "Apps/Editor.lnk",
            "Games/Game.url",
            "private.jpg",
            "data.unknown",
        ] {
            assert!(root.join(name).is_file(), "{name}");
        }
        fs::write(root.join("photo.png"), "new").unwrap();
        let result = History::run(&journal, None).unwrap();
        assert_eq!(result.success, 4);
        assert_eq!(result.failed, ["photo.png"]);
        assert_eq!(fs::read(root.join("photo.png")).unwrap(), b"new");
        fs::rename(root.join("photo.png"), root.join("new.png")).unwrap();
        assert_eq!(History::run(&journal, None).unwrap().success, 1);
        assert!(!root.join("Photos").exists());
        assert!(root.join("Unrelated").is_dir());
        assert!(History::load(&journal).unwrap().batches.is_empty());
    }

    #[test]
    fn custom_folder_with_backslashes_moves_and_undoes() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("Desk");
        let journal = tmp.path().join("history.json");
        fs::create_dir(&root).unwrap();
        fs::write(root.join("sample.txt"), "sample").unwrap();
        fs::write(root.join("keep.txt"), "keep").unwrap();
        let (mut files, _) = scan(&root, &[]).unwrap();
        let folder = r"Photos\Family";
        assert!(valid(folder));
        assign_folder(&mut files, "sample", folder);

        let moved = History::run(&journal, Some(Batch::from_items(&root, &files))).unwrap();
        assert_eq!(moved.success, 1, "{:?}", moved.failed);
        assert_eq!(
            fs::read(root.join("Photos/Family/sample.txt")).unwrap(),
            b"sample"
        );
        assert!(root.join("keep.txt").is_file());
        assert_eq!(History::run(&journal, None).unwrap().success, 1);
        assert_eq!(fs::read(root.join("sample.txt")).unwrap(), b"sample");
        assert!(!root.join("Photos").exists());
    }

    #[test]
    fn saved_rule_target_with_backslashes_moves_and_undoes() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("Desk");
        let journal = tmp.path().join("history.json");
        fs::create_dir(&root).unwrap();
        fs::write(root.join("sample.txt"), "sample").unwrap();
        fs::write(root.join("keep.txt"), "keep").unwrap();
        let mut config = Config::default();
        config.profile = "Test".into();
        config.profiles.insert(
            config.profile.clone(),
            vec![
                Rule::new(r"Photos\Family", "jpg", ""),
                Rule::new("Photos/Family", "png", ""),
                Rule::new(r"Photos\..\Other", "png", ""),
            ],
        );
        let saved = serde_json::to_vec(&config).unwrap();
        let restored: Config = serde_json::from_slice(&saved).unwrap();
        let rules = &restored.profiles[&restored.profile];
        let (mut files, _) = scan(&root, rules).unwrap();
        let targets = review_targets(rules, &files, true);

        // As in the target ComboBox, copy the selected key and validate it.
        let item = files.iter_mut().find(|i| i.name == "sample.txt").unwrap();
        item.folder = targets[1].0.clone();
        item.selected = valid(&item.folder);
        let preview = root.join(&item.folder).join(&item.name);
        let batch = Batch::from_items(&root, &files);
        let moved = History::run(&journal, Some(batch)).unwrap();
        assert_eq!(moved.success, 1, "{:?}", moved.failed);
        assert_eq!(preview, root.join("Photos/Family/sample.txt"));
        assert_eq!(fs::read(preview).unwrap(), b"sample");
        assert_eq!(fs::read(root.join("keep.txt")).unwrap(), b"keep");
        assert_eq!(
            History::load(&journal).unwrap().batches[0].moves[0].folder,
            "Photos/Family"
        );
        assert_eq!(History::run(&journal, None).unwrap().success, 1);
        assert_eq!(fs::read(root.join("sample.txt")).unwrap(), b"sample");
        assert!(!root.join("Photos").exists());

        assert_eq!(serde_json::to_vec(&restored).unwrap(), saved);
        assert_eq!(
            targets,
            [
                (String::new(), "Keep here".into()),
                ("Photos/Family".into(), "Photos/Family".into()),
                ("Photos/../Other".into(), "Photos/../Other".into()),
            ]
        );
        let item = files.iter_mut().find(|i| i.name == "sample.txt").unwrap();
        item.folder = targets[2].0.clone();
        item.selected = valid(&item.folder);
        assert!(!item.selected);
        assert!(Batch::from_items(&root, &files).moves.is_empty());
    }

    #[test]
    fn review_targets_preserve_order_guards_and_existing_paths() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("Desk");
        fs::create_dir(&root).unwrap();
        fs::write(root.join("sample.txt"), "sample").unwrap();
        let mut rules = vec![
            Rule::new("First", "jpg", ""),
            Rule::new(r"Second\Nested", "jpg", ""),
            Rule::new("Second/Nested", "jpg", ""),
            Rule::new("Disabled", "jpg", ""),
            Rule::new("Ignored", "jpg", ""),
        ];
        rules[3].enabled = false;
        rules[4].ignore = true;
        let invalid = [
            r"\Absolute",
            r"Bad\\Nested",
            r"Bad\..",
            r"C:\Drive",
            r"Bad\NUL",
        ];
        for folder in invalid {
            rules.push(Rule::new(folder, "jpg", ""));
        }
        let (mut files, _) = scan(&root, &rules).unwrap();
        // Existing plan state is not mutated when building the list of new choices.
        files[0].folder = r"Custom\Nested".into();
        let targets = review_targets(&rules, &files, true);
        let keys: Vec<_> = targets.iter().map(|(key, _)| key.as_str()).collect();
        assert_eq!(
            keys,
            [
                "",
                "First",
                "Second/Nested",
                "/Absolute",
                "Bad//Nested",
                "Bad/..",
                "C:/Drive",
                "Bad/NUL",
                "Custom/Nested",
            ]
        );
        assert_eq!(files[0].folder, r"Custom\Nested");
        assert!(!files[0].selected);
        for (folder, key) in invalid.iter().zip(&keys[3..8]) {
            assert!(!valid(folder));
            assert!(!valid(key));
        }

        // Existing journal entries retain the exact stored destination interpretation.
        let operation = Operation {
            name: "sample.txt".into(),
            folder: r"Custom\Nested".into(),
            stamp: files[0].stamp.clone(),
        };
        let restored: Operation =
            serde_json::from_slice(&serde_json::to_vec(&operation).unwrap()).unwrap();
        assert_eq!(
            restored.paths(&root).unwrap().1,
            root.join(r"Custom\Nested").join("sample.txt")
        );
    }

    #[test]
    fn no_clobber_changed_files_or_unsafe_paths() {
        for f in [
            "",
            ".",
            "..",
            "a/../b",
            "c:\\folder",
            "x:ads",
            "CON",
            "nul.txt",
            "\\\\share",
            "a/",
            "a.b.",
            "COM1",
            "a/b?",
        ] {
            assert!(!valid(f), "{f}")
        }
        assert!(valid("Rodinné fotky/2026"));
        let tmp = tempfile::tempdir().unwrap();
        let journal = tmp.path().join("log");
        let root = tmp.path().join("Desk");
        fs::create_dir_all(root.join("Photos")).unwrap();
        fs::write(root.join("Photos/a.jpg"), "existing").unwrap();
        fs::write(root.join("a.jpg"), "new").unwrap();
        fs::write(root.join("b.jpg"), "new").unwrap();
        let (items, _) = scan(&root, &defaults(true)).unwrap();
        fs::write(root.join("b.jpg"), "changed").unwrap();
        let report = History::run(&journal, Some(Batch::from_items(&root, &items))).unwrap();
        assert_eq!(report.success, 0);
        assert_eq!(report.failed.len(), 2);
        assert_eq!(fs::read(root.join("Photos/a.jpg")).unwrap(), b"existing");
        assert_eq!(fs::read(root.join("b.jpg")).unwrap(), b"changed");
        assert!(History::load(&journal).unwrap().batches.is_empty());
    }

    #[test]
    fn filters_priority_and_dates() {
        let mut r = Rule::new("Photos", "*.png, jpg", "family; car");
        r.exclude = "private".into();
        r.min_mb = 2;
        r.days = 7;
        let mut item = Item {
            name: "family.jpg".into(),
            key: "family.jpg".into(),
            ext: "jpg".into(),
            month: "2025-11".into(),
            age: 8,
            stamp: Stamp {
                len: 2097152,
                ..Default::default()
            },
            folder: String::new(),
            selected: false,
        };
        assert!(r.matches(&item));
        r.group = "month".into();
        assert_eq!(r.dest(&item), "Photos/2025-11");
        r.group = "year".into();
        assert_eq!(r.dest(&item), "Photos/2025");
        r.group = "type".into();
        assert_eq!(r.dest(&item), "Photos/jpg");
        item.age = 1;
        assert!(!r.matches(&item));
        item.age = 9;
        item.key.push_str(" private");
        assert!(!r.matches(&item));
    }

    #[test]
    fn profiles_are_independent_and_persistent() {
        let mut c = Config::default();
        c.ensure(true);
        let initial = c.profile.clone();
        assert!(c.copy("Family"));
        assert!(!c.copy(" family "));
        c.profiles
            .get_mut("Family")
            .unwrap()
            .insert(0, family(true));
        let restored: Config = serde_json::from_slice(&serde_json::to_vec(&c).unwrap()).unwrap();
        assert_eq!(restored.profile, "Family");
        assert_eq!(
            restored.profiles["Family"].len(),
            restored.profiles[&initial].len() + 1
        );
    }
}
