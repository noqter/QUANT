use super::*;
use layout::{green, tr};
const VERSION: &str = env!("CARGO_PKG_VERSION");
#[derive(Default)]
pub struct Panel {
    task: Option<(mpsc::Receiver<String>, bool)>,
    last: Option<Instant>,
    message: Option<String>,
    dismissed: String,
    transfer: Option<mpsc::Receiver<std::result::Result<tempfile::TempDir, Failure>>>,
    progress: Arc<std::sync::atomic::AtomicUsize>,
    ready: Option<tempfile::TempDir>,
    failed: bool,
    unsigned: bool,
    pub installing: bool,
    /// Shows once after an update that this version is installed.
    pub updated: bool,
}
/// What changed in this version, shown once after the update.
const NEWS: [(&str, &str); 3] = [
    ("QUANT je zase vidět na screenshotech a při sdílení obrazovky, i když běží klipy.", "Screenshots and screen shares show QUANT again, even while clips are running."),
    ("V nahrávkách zůstává QUANT dál schovaný. V uloženém klipu ale může být vidět.", "Recordings still leave QUANT out. A saved clip can now show it."),
    ("V Nastavení → Obecné najdeš lidi, kteří QUANT tvoří.", "Settings → General lists the people who build QUANT."),
];
fn version(s: &str) -> Option<[u32; 3]> {
    let v = s.strip_prefix('v').unwrap_or(s);
    let mut parts = v.split('.');
    let mut a = [0; 3];
    for x in &mut a {
        let p = parts.next()?;
        if !p.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        *x = p.parse().ok()?;
    }
    parts.next().is_none().then_some(a)
}
/// The feed answers "v1.2.3", or "v1.2.3 nomac" for a release without a macOS package.
fn release(answer: &str) -> (&str, bool) {
    answer
        .strip_suffix(" nomac")
        .map_or((answer, true), |tag| (tag, false))
}
fn feed() -> std::process::Command {
    let mut cmd = engine::hidden(std::process::Command::new(engine::tool("node")));
    cmd.args(["-e", include_str!("../../ui/macos/update.cjs")])
        .env_remove("NODE_OPTIONS")
        .env_remove("NODE_PATH");
    cmd
}
const ASSET: &str = "QUANT-macOS.zip";
const STAGE: &str = ".QUANT-update-";
enum Failure {
    /// This copy has no developer signature, so it cannot tell who made the next one.
    Unsigned,
    Other,
}
/// The .app folder this program runs from.
fn bundle() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?.canonicalize().ok()?;
    let app = exe.parent()?.parent()?.parent()?;
    (app.extension()? == "app").then(|| app.to_owned())
}
fn run(program: &str, args: &[&std::ffi::OsStr]) -> Option<std::process::Output> {
    let out = engine::hidden(std::process::Command::new(program))
        .args(args)
        .output()
        .ok()?;
    out.status.success().then_some(out)
}
/// Team ID and designated requirement. None for unsigned and ad-hoc builds.
fn identity(app: &Path) -> Option<(String, String)> {
    let info = run("/usr/bin/codesign", &["-d".as_ref(), "--verbose=2".as_ref(), app.as_ref()])?;
    let team = String::from_utf8_lossy(&info.stderr)
        .lines()
        .find_map(|l| l.strip_prefix("TeamIdentifier="))
        .filter(|t| *t != "not set")?
        .to_owned();
    let rule = run("/usr/bin/codesign", &["-d".as_ref(), "-r-".as_ref(), app.as_ref()])?;
    let rule = String::from_utf8_lossy(&rule.stdout)
        .lines()
        .find_map(|l| l.strip_prefix("designated => "))?
        .to_owned();
    Some((team, rule))
}
/// The new bundle is intact, meets the running copy's requirement and is the announced version.
fn trusted(new: &Path, (team, rule): &(String, String), tag: &str) -> bool {
    let rule = format!("={rule}");
    let plist = new.join("Contents/Info.plist");
    fs::symlink_metadata(new).is_ok_and(|m| m.is_dir())
        && run(
            "/usr/bin/codesign",
            &[
                "--verify".as_ref(),
                "--deep".as_ref(),
                "--strict".as_ref(),
                "-R".as_ref(),
                rule.as_ref(),
                new.as_ref(),
            ],
        )
        .is_some()
        && identity(new).is_some_and(|(t, _)| t == *team)
        && run(
            "/usr/bin/plutil",
            &[
                "-extract".as_ref(),
                "CFBundleShortVersionString".as_ref(),
                "raw".as_ref(),
                plist.as_ref(),
            ],
        )
        .is_some_and(|o| version(String::from_utf8_lossy(&o.stdout).trim()) == version(tag))
}
/// Exchanges two folders in one step, so the app path is never missing.
fn swap(a: &Path, b: &Path) -> bool {
    use std::os::unix::ffi::OsStrExt;
    let c = |p: &Path| std::ffi::CString::new(p.as_os_str().as_bytes());
    let (Ok(a), Ok(b)) = (c(a), c(b)) else {
        return false;
    };
    unsafe { libc::renamex_np(a.as_ptr(), b.as_ptr(), libc::RENAME_SWAP) == 0 }
}
/// Swaps the new copy in and starts it. The old one stays in the staging folder.
fn install(stage: &Path) -> bool {
    let Some(app) = bundle() else { return false };
    let new = stage.join("QUANT.app");
    if !swap(&new, &app) {
        return false;
    }
    let pid = std::process::id().to_string();
    let started = run(
        "/usr/bin/open",
        &[
            "-n".as_ref(),
            app.as_ref(),
            "--args".as_ref(),
            "--updated".as_ref(),
            pid.as_ref(),
        ],
    )
    .is_some();
    if !started {
        swap(&new, &app);
    }
    started
}
fn remove_stage(parent: &Path, name: &str) -> bool {
    let Some(id) = name.strip_prefix(STAGE) else {
        return false;
    };
    if id.len() != 6 || !id.bytes().all(|c| c.is_ascii_alphanumeric()) {
        return false;
    }
    let path = parent.join(name);
    if !fs::symlink_metadata(&path).is_ok_and(|m| m.is_dir()) {
        return false;
    }
    let _ = fs::remove_dir_all(path.join("QUANT.app"));
    let _ = fs::remove_file(path.join(ASSET));
    fs::remove_dir(path).is_ok()
}
// Runs in the new copy, so the old one is deleted only after the new one started.
pub fn clear_staged() {
    let name: String = read("update-stage");
    if let Some(app) = bundle()
        && let Some(parent) = app.parent()
        && remove_stage(parent, &name)
    {
        let _ = fs::remove_file(dir().join("update-stage.json"));
    }
}
impl Panel {
    pub fn status(&self, en: bool) -> &'static str {
        if self.task.is_some() {
            tr(en, "Kontroluji…", "Checking…")
        } else if version(&self.dismissed) > version(VERSION) {
            tr(en, "Aktualizace", "Update available")
        } else {
            tr(en, "Ověřit verzi", "Check now")
        }
    }
    fn download(&mut self, tag: String, ctx: Context) {
        let (tx, rx) = mpsc::channel();
        self.transfer = Some(rx);
        self.failed = false;
        self.unsigned = false;
        self.progress.store(0, SeqCst);
        let progress = self.progress.clone();
        std::thread::spawn(move || {
            use std::io::BufRead;
            let fetch = || -> std::result::Result<tempfile::TempDir, Failure> {
                let app = bundle().ok_or(Failure::Other)?;
                let running = identity(&app).ok_or(Failure::Unsigned)?;
                let parent = app.parent().ok_or(Failure::Other)?;
                let temp = tempfile::Builder::new()
                    .prefix(STAGE)
                    .tempdir_in(parent)
                    .map_err(|_| Failure::Other)?;
                let mut child = feed()
                    .arg(&tag)
                    .arg(temp.path())
                    .stdout(std::process::Stdio::piped())
                    .spawn()
                    .map_err(|_| Failure::Other)?;
                let out = child.stdout.take().ok_or(Failure::Other)?;
                for value in std::io::BufReader::new(out)
                    .lines()
                    .map_while(|line| line.ok())
                {
                    if let Ok(p) = value.parse::<usize>() {
                        progress.store(p.min(100), SeqCst);
                        ctx.request_repaint();
                    }
                }
                let zip = temp.path().join(ASSET);
                if !child.wait().is_ok_and(|s| s.success())
                    || run(
                        "/usr/bin/ditto",
                        &["-x".as_ref(), "-k".as_ref(), zip.as_ref(), temp.path().as_ref()],
                    )
                    .is_none()
                    || !trusted(&temp.path().join("QUANT.app"), &running, &tag)
                {
                    return Err(Failure::Other);
                }
                Ok(temp)
            };
            let _ = tx.send(fetch());
            ctx.request_repaint();
        });
    }
    pub fn check(&mut self, ctx: Context, manual: bool) {
        if let Some((_, m)) = &mut self.task {
            *m |= manual;
            return;
        }
        self.last = Some(Instant::now());
        let (tx, rx) = mpsc::channel();
        self.task = Some((rx, manual));
        std::thread::spawn(move || {
            let result = feed()
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
                .unwrap_or_default();
            let _ = tx.send(result);
            ctx.request_repaint();
        });
    }
    pub fn tick(&mut self, ctx: &Context, en: bool, auto: bool, busy: bool) {
        if self.installing {
            return;
        }
        if self.updated {
            let t = |a, b| tr(en, a, b);
            let modal = Modal::new(Id::new("quant-updated"))
                .frame(Frame::new().fill(layout::panel()).corner_radius(13).inner_margin(18))
                .show(ctx, |ui| {
                    let screen = ui.ctx().screen_rect().size();
                    ui.set_width(320_f32.min(screen.x - 70.));
                    ui.horizontal(|ui| {
                        ui.label(RichText::new("✔").color(green()).size(20.));
                        ui.heading(format!("{} {VERSION}", t("Aktualizováno na", "Updated to")));
                    });
                    ui.add_space(4.);
                    ui.label(t("QUANT je nainstalovaný a běží. Co je nového:", "QUANT is installed and running. What's new:"));
                    ui.add_space(6.);
                    ScrollArea::vertical().max_height(screen.y - 170.).show(ui, |ui| {
                        for (cs, en_) in NEWS {
                            ui.horizontal_wrapped(|ui| {
                                ui.label(RichText::new("•").color(green()));
                                ui.label(if en { en_ } else { cs });
                            });
                        }
                    });
                    ui.add_space(10.);
                    ui.add(Button::new(RichText::new(t("Super", "Great")).color(Color32::BLACK)).fill(green()))
                        .clicked()
                });
            if modal.inner || modal.should_close() {
                self.updated = false;
            }
            return;
        }
        if let Some(rx) = &self.transfer {
            match rx.try_recv() {
                Err(mpsc::TryRecvError::Empty) => {}
                result => {
                    match result {
                        Ok(Ok(temp)) => self.ready = Some(temp),
                        Ok(Err(Failure::Unsigned)) => (self.failed, self.unsigned) = (true, true),
                        _ => self.failed = true,
                    }
                    self.transfer = None;
                }
            }
        }
        if !busy && let Some(temp) = self.ready.take() {
            if install(temp.path()) {
                // Remember only the randomly named staging folder. Never
                // remove arbitrary folders next to the app.
                let folder = temp.keep();
                if let Some(name) = folder.file_name().and_then(|n| n.to_str()) {
                    let _ = write("update-stage", &name);
                }
                self.installing = true;
                return;
            }
            self.failed = true;
        }
        if auto && self.message.is_none() {
            let period = Duration::from_secs(86400);
            if self.last.is_none_or(|t| t.elapsed() >= period) {
                self.check(ctx.clone(), false)
            }
            if let Some(t) = self.last {
                ctx.request_repaint_after(period.saturating_sub(t.elapsed()));
            }
        }
        if let Some((rx, manual)) = &self.task
            && let Ok(tag) = rx.try_recv()
        {
            let (number, available) = release(&tag);
            if *manual
                || (auto && available && version(number) > version(VERSION) && number != self.dismissed)
            {
                self.message = Some(tag)
            }
            self.task = None;
        }
        let Some(tag) = self.message.clone() else {
            return;
        };
        if ctx.memory(|m| m.any_popup_open()) {
            return;
        }
        let t = |a, b| tr(en, a, b);
        let (tag, available) = release(&tag);
        let tag = tag.to_owned();
        let newer = available && version(&tag) > version(VERSION);
        let error = version(&tag).is_none();
        let mut close = false;
        let modal = Modal::new(Id::new("quant-update"))
            .frame(Frame::new().fill(layout::panel()).corner_radius(13).inner_margin(16))
            .show(ctx, |ui| {
                ui.set_width(290.);
                ui.heading(if newer {
                    format!("QUANT {tag}")
                } else {
                    format!("QUANT {VERSION}")
                });
                ui.add_space(6.);
                if self.transfer.is_some(){
                    ui.label(t("Stahuji a ověřuji aktualizaci…","Downloading and verifying…"));
                    ui.add(ProgressBar::new(self.progress.load(SeqCst) as f32/100.).show_percentage());
                    return;
                }
                ui.label(if self.unsigned{
                    t("Tahle kopie QUANT nemá vývojářský podpis, takže aktualizaci nemůže ověřit. Stáhni novou verzi ručně.","This copy of QUANT has no developer signature, so it cannot verify an update. Download the new version yourself.")
                }else if self.failed{
                    t("Stažení, ověření nebo spuštění selhalo. Zkus to znovu.","Download, verification or launch failed. Try again.")
                }else if newer && busy{
                    t("Nejdřív dokonči nahrávání nebo probíhající úlohu.","Finish recording or the active task first.")
                }else if newer {
                    t(
                        "QUANT stáhne a ověří novou verzi, nahradí se jí a sám se znovu otevře a ukáže, co je nového. Neuložená historie klipů se vymaže.",
                        "QUANT will download and verify the new version, replace itself and reopen on its own to show what's new. Unsaved clip history will be lost.",
                    )
                } else if error {
                    t(
                        "Kontrola selhala. Ověř připojení a přístup k vydáním na GitHubu.",
                        "Check your connection and access to GitHub Releases.",
                    )
                } else if !available {
                    t(
                        "Poslední vydání nemá verzi pro macOS.",
                        "The latest release has no macOS version.",
                    )
                } else {
                    t("Máš aktuální verzi.", "You're up to date.")
                });
                ui.add_space(10.);
                ui.horizontal_wrapped(|ui| {
                    if newer && !busy
                        && ui
                            .add(
                                Button::new(
                                    RichText::new(t("Aktualizovat", "Update now")).color(Color32::BLACK),
                                )
                                .fill(green()),
                            )
                            .clicked()
                    {
                        self.download(tag.clone(),ctx.clone());
                    }
                    if error || self.failed {
                        ui.hyperlink_to(
                            "GitHub Releases",
                            "https://github.com/noqter/QUANT/releases/latest",
                        );
                    }
                    close |= ui
                        .button(if newer { t("Později", "Later") } else { "OK" })
                        .clicked();
                });
            });
        if self.transfer.is_none() && (close || modal.should_close()) {
            self.ready = None;
            self.failed = false;
            self.unsigned = false;
            self.dismissed = tag;
            self.message = None;
        }
    }
}
#[test]
fn stable_versions() {
    assert!(version("v1.10.0") > version("1.9.9"));
    for s in ["1.9.0-beta", "2.1", "v.3.4", "2.0.0.1"] {
        assert_eq!(version(s), None)
    }
}

#[test]
fn update_prompt_is_localized_and_blocks_busy_install() {
    for en in [true, false] {
        let ctx = Context::default();
        let mut p = Panel::default();
        p.message = Some("v99.0.0".into());
        for busy in [true, false] {
            let mut labels = String::new();
            for _ in 0..3 {
                let output = ctx.run(
                    RawInput {
                        screen_rect: Some(Rect::from_min_size(Pos2::ZERO, vec2(476., 300.))),
                        ..Default::default()
                    },
                    |ctx| p.tick(ctx, en, false, busy),
                );
                for s in output.shapes {
                    if let eframe::egui::Shape::Text(x) = s.shape {
                        labels.push_str(x.galley.text());
                        assert!(x.galley.size().x < 300.);
                    }
                }
            }
            assert!(labels.contains("99.0.0"));
            assert_eq!(
                labels.contains(if en { "Update now" } else { "Aktualizovat" }),
                !busy
            );
        }
    }
}

#[test]
fn only_a_signed_copy_is_trusted_and_the_swap_is_exact() {
    let temp = tempfile::tempdir().unwrap();
    let app = |name: &str| {
        let app = temp.path().join(name);
        fs::create_dir_all(app.join("Contents/MacOS")).unwrap();
        fs::copy("/usr/bin/true", app.join("Contents/MacOS/QUANT")).unwrap();
        fs::write(app.join("name"), name).unwrap();
        app
    };
    let (a, b) = (app("QUANT.app"), app("New.app"));
    // Neither unsigned nor ad-hoc copies have an identity to hand on.
    assert!(identity(&a).is_none());
    let anyone = ("TEAM".into(), "anchor apple".into());
    assert!(!trusted(&a, &anyone, "v1.0.0"));
    assert!(swap(&a, &b));
    assert_eq!(fs::read_to_string(a.join("name")).unwrap(), "New.app");
    assert_eq!(fs::read_to_string(b.join("name")).unwrap(), "QUANT.app");
    let stage = format!("{STAGE}abc123");
    fs::create_dir_all(temp.path().join(&stage).join("QUANT.app")).unwrap();
    assert!(!remove_stage(temp.path(), "QUANT.app"));
    assert!(!remove_stage(temp.path(), &format!("{STAGE}../abc")));
    assert!(remove_stage(temp.path(), &stage));
    assert!(a.is_dir() && !temp.path().join(stage).exists());
    assert_eq!(release("v2.0.0 nomac"), ("v2.0.0", false));
}
