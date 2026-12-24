//! A downloader for trusted open-source Windows apps from GitHub.
//!
//! The list holds only repository names. Every file comes from GitHub Releases,
//! so the app never serves a file itself. A click on Download gets the latest
//! release. A click on the name shows the README and every release with its tag.
use super::*;
use eframe::egui::text::LayoutJob;
use layout::{FIELD, MUTED, TEXT, green, tr};
use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};

pub struct Entry {
    pub repo: &'static str,
    pub name: &'static str,
    pub cs: &'static str,
    pub en: &'static str,
}

/// Free apps with a Windows file in GitHub Releases. All are open source.
pub const APPS: &[Entry] = &[
    Entry {
        repo: "microsoft/PowerToys",
        name: "PowerToys",
        cs: "Sada malých nástrojů od Microsoftu",
        en: "Small tools from Microsoft",
    },
    Entry {
        repo: "obsproject/obs-studio",
        name: "OBS Studio",
        cs: "Nahrávání obrazovky a stream",
        en: "Screen recording and streaming",
    },
    Entry {
        repo: "ShareX/ShareX",
        name: "ShareX",
        cs: "Screenshoty, nahrávání a sdílení",
        en: "Screenshots, captures and sharing",
    },
    Entry {
        repo: "HandBrake/HandBrake",
        name: "HandBrake",
        cs: "Převod videa do menší velikosti",
        en: "Video converter",
    },
    Entry {
        repo: "VSCodium/vscodium",
        name: "VSCodium",
        cs: "Editor kódu bez telemetrie",
        en: "Code editor without telemetry",
    },
    Entry {
        repo: "keepassxreboot/keepassxc",
        name: "KeePassXC",
        cs: "Hesla v jednom zašifrovaném souboru",
        en: "Passwords in one encrypted file",
    },
    Entry {
        repo: "localsend/localsend",
        name: "LocalSend",
        cs: "Soubory mezi zařízeními po síti",
        en: "Files between devices on your network",
    },
    Entry {
        repo: "jgraph/drawio-desktop",
        name: "draw.io",
        cs: "Diagramy a vývojové diagramy",
        en: "Diagrams and flow charts",
    },
    Entry {
        repo: "alacritty/alacritty",
        name: "Alacritty",
        cs: "Rychlý terminál",
        en: "Fast terminal",
    },
    Entry {
        repo: "pbatard/rufus",
        name: "Rufus",
        cs: "Spouštěcí USB disk",
        en: "Bootable USB drive",
    },
    Entry {
        repo: "ventoy/Ventoy",
        name: "Ventoy",
        cs: "Víc systémů na jednom USB",
        en: "Several systems on one USB drive",
    },
    Entry {
        repo: "WinMerge/winmerge",
        name: "WinMerge",
        cs: "Porovnání dvou souborů nebo složek",
        en: "Compare two files or folders",
    },
    Entry {
        repo: "audacity/audacity",
        name: "Audacity",
        cs: "Střih a úprava zvuku",
        en: "Audio editor",
    },
    Entry {
        repo: "ActivityWatch/activitywatch",
        name: "ActivityWatch",
        cs: "Kolik času trávíš v které aplikaci",
        en: "Time spent in each app",
    },
    Entry {
        repo: "syncthing/syncthing",
        name: "Syncthing",
        cs: "Sdílení složek mezi počítači",
        en: "Share folders between computers",
    },
    Entry {
        repo: "bleachbit/bleachbit",
        name: "BleachBit",
        cs: "Čištění dočasných souborů",
        en: "Clean temporary files",
    },
];

#[derive(Clone, Deserialize)]
pub struct Asset {
    pub name: String,
    pub size: u64,
}
#[derive(Clone, Deserialize)]
pub struct Release {
    pub tag: String,
    pub date: String,
    pub pre: bool,
    pub assets: Vec<Asset>,
}
#[derive(Default, Deserialize)]
struct Reply {
    ok: bool,
    #[serde(default)]
    text: String,
    #[serde(default)]
    path: String,
    #[serde(default)]
    error: String,
    #[serde(default)]
    releases: Vec<Release>,
}

enum Msg {
    Releases(usize, Vec<Release>, String),
    Readme(usize, Vec<Block>, String),
    Saved(Option<PathBuf>, String),
}
enum Note {
    Saved(PathBuf),
    Failed(String),
}

#[derive(Default)]
pub struct Panel {
    open: Option<usize>,
    releases: HashMap<usize, Vec<Release>>,
    readme: HashMap<usize, Vec<Block>>,
    tasks: Vec<mpsc::Receiver<Msg>>,
    progress: Arc<AtomicUsize>,
    downloading: Option<usize>,
    /// The last result, with the app it belongs to.
    note: Option<(usize, Note)>,
}

/// The bundled Node.js, or the one on PATH during development.
fn node() -> PathBuf {
    let bundled = engine::tools().join("node.exe");
    if bundled.is_file() {
        bundled
    } else {
        PathBuf::from("node")
    }
}

fn run(args: &[&str], ctx: &Context, progress: &Arc<AtomicUsize>) -> Reply {
    let mut cmd = engine::hidden(std::process::Command::new(node()));
    cmd.args(["-e", include_str!("../ui/apps.cjs")])
        .args(args)
        .env_remove("NODE_OPTIONS")
        .env_remove("NODE_PATH")
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null());
    let mut line = String::new();
    if let Ok(mut child) = cmd.spawn() {
        if let Some(out) = child.stdout.take() {
            use std::io::BufRead;
            for text in std::io::BufReader::new(out).lines().map_while(|l| l.ok()) {
                if let Some(p) = text.strip_prefix("p:") {
                    if let Ok(p) = p.trim().parse::<usize>() {
                        progress.store(p.min(99), SeqCst);
                        ctx.request_repaint();
                    }
                } else if text.starts_with('{') {
                    line = text;
                }
            }
        }
        let _ = child.wait();
    }
    let mut reply: Reply = serde_json::from_str(&line).unwrap_or_default();
    if reply.error.is_empty() && !reply.ok {
        reply.error = "network".into();
    }
    reply
}

fn mb(size: u64) -> String {
    if size >= 1_048_576 {
        format!("{:.1} MB", size as f64 / 1_048_576.)
    } else {
        format!("{} kB", (size / 1024).max(1))
    }
}

/// One line of a README, already reduced to what a label can show.
#[derive(Debug, PartialEq)]
enum Block {
    Space,
    Head(String, u8),
    Bullet(String),
    Quote(String),
    Code(String),
    Row(Vec<String>),
    Text(String),
}

/// `[text](link)` becomes `text`.
fn links(text: &str) -> String {
    let mut out = String::new();
    let mut rest = text;
    while let Some(open) = rest.find('[') {
        let Some(close) = rest[open..].find("](") else {
            break;
        };
        let tail = &rest[open + close + 2..];
        let Some(end) = tail.find(')') else {
            break;
        };
        out.push_str(&rest[..open]);
        out.push_str(&rest[open + 1..open + close]);
        rest = &tail[end + 1..];
    }
    out.push_str(rest);
    out
}

/// Turns a README into lines that the page can draw. Images and HTML go away.
fn blocks(md: &str) -> Vec<Block> {
    let mut out = Vec::new();
    let mut fence = false;
    let mut used = 0_usize;
    for raw in md.lines() {
        if used > 20_000 || out.len() > 400 {
            out.push(Block::Text("…".into()));
            break;
        }
        used += raw.len();
        let line = raw.trim_end();
        let t = line.trim_start();
        if t.starts_with("```") {
            fence = !fence;
            continue;
        }
        if fence {
            if !t.is_empty() {
                out.push(Block::Code(line.to_owned()))
            }
            continue;
        }
        if t.is_empty() {
            if !matches!(out.last(), Some(Block::Space | Block::Code(_))) {
                out.push(Block::Space)
            }
            continue;
        }
        if t.starts_with("![") || t.starts_with("[![") || t.starts_with('<') {
            continue;
        }
        if t.len() > 2 && t.chars().all(|c| matches!(c, '-' | '=' | '*' | '_' | ' ')) {
            continue;
        }
        if t.starts_with('|') {
            let cells: Vec<String> = t
                .trim_matches('|')
                .split('|')
                .map(|c| links(c.trim()))
                .filter(|c| !c.is_empty())
                .collect();
            if cells
                .iter()
                .any(|c| c.chars().all(|ch| matches!(ch, '-' | ':' | ' ')))
            {
                continue;
            }
            if !cells.is_empty() {
                out.push(Block::Row(cells))
            }
            continue;
        }
        let hashes = t.chars().take_while(|c| *c == '#').count();
        if (1..=6).contains(&hashes) {
            let rest = t[hashes..].trim();
            if !rest.is_empty() {
                out.push(Block::Head(links(rest), hashes as u8));
                continue;
            }
        }
        if let Some(rest) = t.strip_prefix('>') {
            let rest = rest.trim();
            if !rest.is_empty() {
                out.push(Block::Quote(links(rest)));
            }
            continue;
        }
        let bullet = ["- ", "* ", "+ "].iter().find_map(|p| t.strip_prefix(p));
        let numbered = t
            .split_once(". ")
            .filter(|(n, _)| !n.is_empty() && n.len() <= 3 && n.chars().all(|c| c.is_ascii_digit()))
            .map(|(_, r)| r);
        if let Some(rest) = bullet.or(numbered) {
            out.push(Block::Bullet(links(rest)));
            continue;
        }
        out.push(Block::Text(links(t)));
    }
    out
}

/// A line of text with `**bold**` and `` `code` `` parts.
fn job(text: &str, size: f32, color: Color32, bold: bool, width: f32) -> LayoutJob {
    let mut job = LayoutJob::default();
    job.wrap.max_width = width.max(20.);
    let mut buf = String::new();
    let (mut strong, mut code) = (false, false);
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '*' && chars.peek() == Some(&'*') {
            chars.next();
            segment(&mut job, &mut buf, size, color, strong || bold, code);
            strong = !strong;
            continue;
        }
        if c == '`' {
            segment(&mut job, &mut buf, size, color, strong || bold, code);
            code = !code;
            continue;
        }
        buf.push(c);
    }
    segment(&mut job, &mut buf, size, color, strong || bold, code);
    job
}

fn segment(job: &mut LayoutJob, buf: &mut String, size: f32, color: Color32, bold: bool, code: bool) {
    if buf.is_empty() {
        return;
    }
    let (font_id, color) = if code {
        (FontId::monospace(size * 0.92), MUTED)
    } else {
        (controls::font(size, bold), color)
    };
    job.append(
        buf,
        0.,
        TextFormat {
            font_id,
            color,
            ..Default::default()
        },
    );
    buf.clear();
}

fn readme_ui(ui: &mut Ui, lines: &[Block]) {
    let width = ui.available_width();
    for block in lines {
        match block {
            Block::Space => ui.add_space(6.),
            Block::Head(text, level) => {
                let size = match level {
                    1 => 15.5,
                    2 => 14.,
                    3 => 13.,
                    _ => 12.5,
                };
                ui.add_space(4.);
                ui.label(job(text, size, TEXT, true, width));
                ui.add_space(1.);
            }
            Block::Text(text) => {
                ui.label(job(text, 12., TEXT, false, width));
            }
            Block::Bullet(text) => {
                ui.label(job(&format!("•  {text}"), 12., TEXT, false, width));
            }
            Block::Quote(text) => {
                ui.label(job(text, 12., MUTED, false, width));
            }
            Block::Row(cells) => {
                ui.label(job(&cells.join("   ·   "), 11.5, MUTED, false, width));
            }
            Block::Code(text) => {
                let mut block = LayoutJob::default();
                block.wrap.max_width = (width - 14.).max(20.);
                block.append(
                    text,
                    0.,
                    TextFormat {
                        font_id: FontId::monospace(11.),
                        color: MUTED,
                        ..Default::default()
                    },
                );
                Frame::new()
                    .fill(FIELD)
                    .corner_radius(6)
                    .inner_margin(6)
                    .show(ui, |ui| ui.label(block));
            }
        }
    }
}

impl Panel {
    /// A finished detail page for the preview test.
    #[cfg(test)]
    pub fn demo(&mut self) {
        self.open = Some(0);
        self.releases.insert(
            0,
            vec![Release {
                tag: "v0.103.3551".into(),
                date: "2026-12-22".into(),
                pre: false,
                assets: vec![Asset {
                    name: "PowerToysSetup-0.103.3551.0-x64.exe".into(),
                    size: 302_000_000,
                }],
            }],
        );
        self.readme.insert(
            0,
            blocks(
                "# Microsoft PowerToys\n\nA set of **utilities for power users** to tune and \
                 streamline their Windows experience. See the [docs](https://example.com).\n\n\
                 ## Included\n\n- Always on Top\n- FancyZones\n- Keyboard Manager\n\n\
                 ## Install\n\n1. Download the installer\n2. Run it and pick your tools\n\n\
                 > Needs Windows 10 or newer.\n\n```\nwinget install Microsoft.PowerToys\n```",
            ),
        );
    }
    /// The detail page with a download in progress.
    #[cfg(test)]
    pub fn demo_progress(&mut self) {
        self.demo();
        self.downloading = Some(0);
        self.progress.store(42, SeqCst);
    }
    fn spawn<F>(&mut self, f: F)
    where
        F: FnOnce() -> Msg + Send + 'static,
    {
        let (tx, rx) = mpsc::channel();
        self.tasks.push(rx);
        std::thread::spawn(move || {
            let _ = tx.send(f());
        });
    }
    fn load_readme(&mut self, ctx: &Context, i: usize) {
        if self.readme.contains_key(&i) {
            return;
        }
        let repo = APPS[i].repo.to_owned();
        let (ctx, progress) = (ctx.clone(), self.progress.clone());
        self.spawn(move || {
            let r = run(&["readme", &repo], &ctx, &progress);
            let lines = if r.ok { blocks(&r.text) } else { Vec::new() };
            Msg::Readme(i, lines, r.error)
        });
    }
    fn load_releases(&mut self, ctx: &Context, i: usize) {
        if self.releases.contains_key(&i) {
            return;
        }
        let repo = APPS[i].repo.to_owned();
        let (ctx, progress) = (ctx.clone(), self.progress.clone());
        self.spawn(move || {
            let r = run(&["list", &repo], &ctx, &progress);
            Msg::Releases(i, r.releases, r.error)
        });
    }
    fn start(&mut self, ctx: &Context, i: usize, tag: &str, asset: &str) {
        if self.downloading.is_some() {
            return;
        }
        self.downloading = Some(i);
        self.note = None;
        self.progress.store(0, SeqCst);
        let repo = APPS[i].repo.to_owned();
        let (tag, asset) = (tag.to_owned(), asset.to_owned());
        let folder = user_folder(false).to_string_lossy().to_string();
        let copy = ctx.clone();
        let progress = self.progress.clone();
        self.spawn(move || {
            let r = run(&["get", &repo, &tag, &asset, &folder], &copy, &progress);
            // Take only a file that sits right in the chosen folder.
            let path = PathBuf::from(&r.path);
            let path = (r.ok && path.parent() == Some(Path::new(&folder))).then_some(path);
            Msg::Saved(path, r.error)
        });
        ctx.request_repaint();
    }
    fn poll(&mut self) {
        let mut keep = Vec::new();
        for rx in std::mem::take(&mut self.tasks) {
            match rx.try_recv() {
                Ok(m) => self.accept(m),
                Err(mpsc::TryRecvError::Empty) => keep.push(rx),
                Err(mpsc::TryRecvError::Disconnected) => {}
            }
        }
        self.tasks = keep;
    }
    fn accept(&mut self, m: Msg) {
        match m {
            Msg::Releases(i, list, error) => {
                self.releases.insert(i, list);
                if !error.is_empty() {
                    self.note = Some((i, Note::Failed(error)))
                }
            }
            Msg::Readme(i, lines, error) => {
                self.readme.insert(i, lines);
                if !error.is_empty() {
                    self.note = Some((i, Note::Failed(error)))
                }
            }
            Msg::Saved(path, error) => {
                let i = self.downloading.take().unwrap_or_default();
                self.progress.store(0, SeqCst);
                self.note = Some((
                    i,
                    match path {
                        Some(p) => Note::Saved(p),
                        None => Note::Failed(error),
                    },
                ));
            }
        }
    }
    fn progress_ui(&self, ui: &mut Ui, en: bool, i: usize) {
        let pct = self.progress.load(SeqCst);
        ui.add(ProgressBar::new(pct as f32 / 100.).text(format!(
            "{} {} · {} %",
            tr(en, "Stahuji", "Downloading"),
            APPS[i].name,
            pct
        )));
        ui.ctx().request_repaint_after(Duration::from_millis(150));
    }
    fn note_ui(&self, ui: &mut Ui, en: bool, i: usize) {
        let Some((_, note)) = self.note.as_ref().filter(|(k, _)| *k == i) else {
            return;
        };
        let (text, warn) = match note {
            Note::Saved(p) => (
                format!(
                    "{} {}",
                    tr(en, "Uloženo do složky Stažené:", "Saved to Downloads:"),
                    p.file_name().unwrap_or_default().to_string_lossy()
                ),
                false,
            ),
            Note::Failed(e) => (
                format!(
                    "{} {}",
                    tr(en, "Nepovedlo se:", "Failed:"),
                    match e.as_str() {
                        "network" => tr(en, "zkontroluj připojení", "check your connection"),
                        "HTTP 403" | "HTTP 429" => {
                            tr(en, "zkus to za chvíli", "try again in a moment")
                        }
                        "No Windows file" => tr(
                            en,
                            "tohle vydání nemá soubor pro Windows",
                            "this release has no Windows file",
                        ),
                        "Bad host" | "Bad name" | "Bad repo" | "Name in use" => tr(
                            en,
                            "soubor z GitHubu neprošel kontrolou",
                            "the file from GitHub did not pass the check",
                        ),
                        _ => e.as_str(),
                    }
                ),
                true,
            ),
        };
        ui.label(
            RichText::new(text)
                .size(12.)
                .color(if warn { layout::RED } else { green() }),
        );
        if matches!(note, Note::Saved(_))
            && ui.button(tr(en, "Otevřít složku", "Open folder")).clicked()
        {
            let _ = system::explore(&user_folder(false), false);
        }
    }
    pub fn ui(&mut self, ui: &mut Ui, en: bool) {
        self.poll();
        let i = match self.open {
            Some(i) => i,
            None => return self.list_ui(ui, en),
        };
        self.detail_ui(ui, en, i);
    }
    fn list_ui(&mut self, ui: &mut Ui, en: bool) {
        let t = |a, b| tr(en, a, b);
        ui.label(
            RichText::new(t(
                "Aplikace zdarma z GitHubu. Stahuje se jen soubor pro Windows z jejich vydání.",
                "Free apps from GitHub. Only a Windows file from their releases is downloaded.",
            ))
            .size(12.)
            .color(MUTED),
        );
        ui.add_space(8.);
        let mut start = None;
        let mut open = None;
        for (n, a) in APPS.iter().enumerate() {
            ui.label(RichText::new(a.name).size(15.));
            ui.label(RichText::new(if en { a.en } else { a.cs }).size(12.).color(MUTED));
            if self.downloading == Some(n) {
                self.progress_ui(ui, en, n);
            } else {
                ui.horizontal_wrapped(|ui| {
                    if ui
                        .add(
                            Button::new(
                                RichText::new(t("Stáhnout", "Download")).color(Color32::BLACK),
                            )
                            .fill(green()),
                        )
                        .clicked()
                    {
                        start = Some(n);
                    }
                    if ui.button(t("Vydání a README", "Releases and README")).clicked() {
                        open = Some(n);
                    }
                    ui.hyperlink_to("GitHub", format!("https://github.com/{}", a.repo));
                });
                self.note_ui(ui, en, n);
            }
            ui.add_space(10.);
        }
        if let Some(n) = open {
            self.open = Some(n);
            self.load_readme(ui.ctx(), n);
            self.load_releases(ui.ctx(), n);
        }
        if let Some(n) = start {
            self.start(ui.ctx(), n, "", "");
        }
    }
    fn detail_ui(&mut self, ui: &mut Ui, en: bool, i: usize) {
        let t = |a, b| tr(en, a, b);
        let a = &APPS[i];
        if ui
            .button(format!("← {}", t("Zpět na seznam", "Back to the list")))
            .clicked()
        {
            self.open = None;
            return;
        }
        ui.add_space(4.);
        ui.label(RichText::new(a.name).size(18.));
        ui.label(
            RichText::new(format!(
                "{} · https://github.com/{}",
                if en { a.en } else { a.cs },
                a.repo
            ))
            .size(12.)
            .color(MUTED),
        );
        if self.downloading == Some(i) {
            self.progress_ui(ui, en, i);
        } else {
            let mut latest = false;
            ui.horizontal_wrapped(|ui| {
                latest = ui
                    .add(
                        Button::new(
                            RichText::new(t("Stáhnout nejnovější", "Download latest"))
                                .color(Color32::BLACK),
                        )
                        .fill(green()),
                    )
                    .clicked();
                if ui.button(t("Otevřít složku", "Open folder")).clicked() {
                    let _ = system::explore(&user_folder(false), false);
                }
            });
            self.note_ui(ui, en, i);
            if latest {
                self.start(ui.ctx(), i, "", "");
            }
        }
        ui.add_space(6.);
        ui.separator();
        let text = self.readme.get(&i);
        ui.label(RichText::new("README").strong().size(13.));
        ScrollArea::vertical()
            .id_salt(("readme", i))
            .max_height(240.)
            .auto_shrink([false, true])
            .show(ui, |ui| match text {
                Some(lines) if !lines.is_empty() => readme_ui(ui, lines),
                Some(_) => {
                    ui.label(t("README nejde načíst.", "The README cannot be loaded."));
                }
                None => {
                    ui.label(t("Načítám README…", "Loading README…"));
                }
            });
        ui.separator();
        ui.label(RichText::new(t("Vydání", "Releases")).strong().size(13.));
        let Some(list) = self.releases.get(&i).cloned() else {
            ui.label(t("Načítám vydání…", "Loading releases…"));
            return;
        };
        if list.is_empty() {
            ui.label(t(
                "Tenhle repozitář nemá vydání se souborem pro Windows.",
                "This repository has no release with a Windows file.",
            ));
            return;
        }
        let mut pick_release = None;
        for (n, r) in list.iter().enumerate() {
            ui.horizontal_wrapped(|ui| {
                ui.label(RichText::new(&r.tag).size(13.).strong());
                if r.pre {
                    ui.label(
                        RichText::new(t("zkoušecí", "pre-release"))
                            .size(11.)
                            .color(layout::RED),
                    );
                }
                ui.label(RichText::new(&r.date).size(11.).color(MUTED));
                if ui
                    .add(
                        Button::new(RichText::new(t("Stáhnout", "Download")).color(Color32::BLACK))
                            .fill(green()),
                    )
                    .clicked()
                {
                    pick_release = Some(n);
                }
            });
            for asset in r.assets.iter().take(3) {
                ui.label(
                    RichText::new(format!("{} · {}", asset.name, mb(asset.size)))
                        .size(11.)
                        .color(MUTED),
                );
            }
            ui.add_space(7.);
        }
        if let Some(n) = pick_release {
            let r = &list[n];
            let asset = r.assets.first().map(|a| a.name.clone()).unwrap_or_default();
            self.start(ui.ctx(), i, &r.tag, &asset);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn list_has_unique_repositories() {
        let mut seen = std::collections::HashSet::new();
        for a in APPS {
            assert!(
                a.repo
                    .split_once('/')
                    .is_some_and(|(o, r)| !o.is_empty() && !r.is_empty())
            );
            assert!(!a.name.is_empty() && !a.cs.is_empty() && !a.en.is_empty());
            assert!(seen.insert(a.repo), "{} twice", a.repo);
        }
        assert!(APPS.len() >= 15);
    }

    #[test]
    fn readme_lines_keep_their_shape() {
        let md = "# Title\n\n![logo](x.png)\n\nA **bold** word and a [link](https://a.b).\n\n\
                  - one\n1. two\n\n> note\n\n---\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n\
                  ```\ncode line\n```\n";
        let got = blocks(md);
        assert_eq!(got[0], Block::Head("Title".into(), 1));
        assert!(got.contains(&Block::Text(
            "A **bold** word and a link.".into()
        )));
        assert!(got.contains(&Block::Bullet("one".into())));
        assert!(got.contains(&Block::Bullet("two".into())));
        assert!(got.contains(&Block::Quote("note".into())));
        assert!(got.contains(&Block::Code("code line".into())));
        assert!(got.contains(&Block::Row(vec!["1".into(), "2".into()])));
        assert!(!format!("{got:?}").contains("---"));
    }

    #[test]
    fn sizes_are_short() {
        assert_eq!(mb(3 * 1_048_576), "3.0 MB");
        assert_eq!(mb(2048), "2 kB");
    }
}
