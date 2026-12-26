use super::*;
use layout::{FIELD, green, MUTED, TEXT, tr};
use std::thread;
#[derive(Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    island: bool,
    pub edge: bool,
    floating: bool,
    shake: bool,
    fullscreen: bool,
    pub pulse: bool,
    remember: bool,
    paths: Vec<PathBuf>,
    pub deck: deck::Config,
}

#[derive(Default)]
pub struct Panel {
    pub files: Vec<PathBuf>,
    pub portal: phone::Panel,
    pub editor: deck::Editor,
    format: String,
    outputs: Vec<PathBuf>,
    task: Option<mpsc::Receiver<Result<Vec<PathBuf>>>>,
}
impl Panel {
    pub fn snapshot(&self) {}
    pub fn working(&self) -> bool {
        self.task.is_some()
    }
    pub fn init(&mut self, settings: &Settings) {
        if settings.remember {
            self.files = settings.paths.clone();
        }
    }
    pub fn persist_paths(&self, c: &mut Settings) {
        if c.remember {
            if c.paths != self.files {
                c.paths.clone_from(&self.files)
            }
        } else {
            c.paths.clear()
        }
    }
    // The suite stays unavailable, so saved preferences are left as they are.
    pub fn sync(
        &mut self,
        _app: &AppHandle,
        _p: &mut Prefs,
        _activity: String,
        _transfer: Option<phone::Progress>,
    ) {
    }
    #[cfg(test)]
    pub fn demo(&mut self, name: &str, _c: &mut Settings) {
        self.files.clear();
        if name == "pocket" {
            self.files = vec!["/Demo/Photo.png".into(), "/Demo/Notes.txt".into()];
        }
    }
    fn add(&mut self, items: Vec<PathBuf>) {
        let mut seen: HashSet<_> = self.files.iter().cloned().collect();
        self.files.extend(
            items
                .into_iter()
                .filter(|p| p.is_absolute() && p.is_file() && seen.insert(p.clone())),
        );
    }
}
pub fn preview(ui: &mut Ui, kind: i32, en: bool, _title: &str, _stats: &str, _count: usize) {
    let height = if kind == 1 { 108. } else { 76. };
    let width = ui.available_width();
    let (r, _) = ui.allocate_exact_size(vec2(width, height), Sense::hover());
    let p = ui.painter();
    p.rect_filled(r, 14, Color32::from_rgb(24, 30, 34));
    for x in 0..(width / 14.) as i32 {
        for y in 0..(r.height() / 14.) as i32 {
            p.circle_filled(
                r.min + vec2(8. + x as f32 * 14., 8. + y as f32 * 14.),
                0.8,
                Color32::from_rgb(50, 63, 67),
            );
        }
    }
    if kind == 1 {
        let x = r.left() + 19.;
        p.text(
            pos2(x, r.center().y - 14.),
            Align2::LEFT_CENTER,
            tr(en, "Přenos u okraje", "Edge transfer"),
            controls::font(16., true),
            TEXT,
        );
        p.text(
            pos2(x, r.center().y + 11.),
            Align2::LEFT_CENTER,
            tr(en, "Soubory, text a odkazy", "Files, text and links"),
            controls::font(13., false),
            MUTED,
        );
    }
}
pub fn toggle(ui: &mut Ui, value: &mut bool, name: &str) {
    let w = ui.available_width();
    let g = ui
        .painter()
        .layout(name.into(), controls::font(13., true), TEXT, w - 65.);
    let (r, res) = ui.allocate_exact_size(vec2(w, (g.size().y + 14.).max(38.)), Sense::click());
    if res.clicked() {
        *value = !*value;
    }
    let t = controls::glide(ui.ctx(), res.id, f32::from(u8::from(*value)));
    let over = controls::hover(ui.ctx(), res.id, res.hovered());
    let p = ui.painter();
    p.rect_filled(r, 10, layout::field_bg().lerp_to_gamma(layout::edge(), over));
    p.galley(r.left_center() + vec2(12., -g.size().y / 2.), g, TEXT);
    let c = r.right_center() - vec2(30., 0.);
    p.rect_filled(
        Rect::from_center_size(c, vec2(36., 20.)),
        10,
        Color32::from_gray(67).lerp_to_gamma(green(), t),
    );
    p.circle_filled(
        c + vec2(-8. + t * 16., 0.),
        7.,
        TEXT.lerp_to_gamma(FIELD, t),
    );
    res.on_hover_cursor(CursorIcon::PointingHand);
}
pub fn button(ui: &mut Ui, name: &str, on: bool) -> bool {
    let (r, res) = ui.allocate_exact_size(vec2(ui.available_width(), 34.), Sense::click());
    let over = controls::hover(ui.ctx(), res.id, res.hovered());
    let p = ui.painter();
    let fill = if on {
        green()
    } else {
        Color32::from_rgb(36, 38, 46).lerp_to_gamma(Color32::from_rgb(53, 56, 66), over)
    };
    p.rect_filled(r, 10, fill);
    let ink = if on { layout::BG } else { TEXT };
    let g = controls::single_line(ui, name, controls::font(13., true), ink, r.width() - 8.);
    if g.elided {
        controls::tooltip(&res, name)
    }
    p.galley(r.center() - g.size() / 2., g, ink);
    res.on_hover_cursor(CursorIcon::PointingHand).clicked()
}
pub fn heading(ui: &mut Ui, name: &str, detail: &str) {
    ui.horizontal(|ui| {
        ui.colored_label(green(), RichText::new("●").size(12.));
        ui.strong(name);
    });
    controls::hint(ui, detail);
    ui.add_space(3.);
}

const MISSING: (&str, &str) = (
    "Tenhle nástroj ve verzi pro macOS není.",
    "This tool is not part of the macOS version.",
);
impl Panel {
    pub fn pulse(&mut self, ui: &mut Ui, en: bool, _c: &mut Settings) {
        heading(ui, "Pulse", tr(en, MISSING.0, MISSING.1));
    }
    pub fn island(&self, ui: &mut Ui, en: bool, _c: &mut Settings) {
        heading(ui, "QUANT Island", tr(en, MISSING.0, MISSING.1));
    }
}
fn archive(files: &[PathBuf], out: &Path) -> Result<PathBuf> {
    fs::create_dir_all(out).map_err(err)?;
    let dir = tempfile::tempdir_in(out).map_err(err)?;
    let stage = dir.path().join("files");
    fs::create_dir(&stage).map_err(err)?;
    for src in files {
        let name = src.file_name().ok_or("file")?;
        if !src.is_file() || src.is_symlink() {
            return Err(format!("{} · unavailable", src.display()));
        }
        let mut target = stage.join(name);
        let mut num = 1;
        while target.exists() {
            num += 1;
            target = stage.join(format!("{num} - {}", name.to_string_lossy()));
        }
        if fs::hard_link(src, &target).is_err() {
            fs::copy(src, &target).map_err(err)?;
        }
    }
    let zip = dir.path().join("Pocket.zip");
    let result = engine::hidden(std::process::Command::new("/usr/bin/ditto"))
        .args(["-c", "-k", "--norsrc", "--noextattr", "--noqtn"])
        .arg(&stage)
        .arg(&zip)
        .output()
        .map_err(err)?;
    if !result.status.success() {
        return Err(String::from_utf8_lossy(&result.stderr).into());
    }
    engine::publish(&zip, out)
}

impl App {
    fn suite_open(&mut self, tool: &str) {
        if let Some(i) = self.items.iter().position(|v| v["id"] == tool) {
            if self.page != "tool" || self.selected != i {
                self.open_tool(i)
            }
            self.a.visible(true);
        }
    }
    pub fn suite_event(&mut self, msg: &str) {
        let (kind, rest) = msg.split_once('\n').unwrap_or((msg, ""));
        match kind {
            "closePocket" => self.p.suite.floating = false,
            "openIsland" => self.suite_open("island"),
            "openPocket" => self.suite_open("pocket"),

            "portal" | "text" => {
                let ready = self.connect.ready() && self.suite.portal.sharing();
                if !ready {
                    self.suite_open("portal")
                }
                if kind == "text" {
                    self.suite.portal.portal_text(rest)
                } else {
                    self.suite
                        .portal
                        .extend(rest.lines().map(PathBuf::from).collect())
                }
            }
            "zip" | "convert" | "pocket" => {
                let paths: Vec<_> = rest
                    .lines()
                    .map(PathBuf::from)
                    .filter(|p| p.is_absolute() && p.is_file())
                    .collect();
                if kind == "zip" && !paths.is_empty() {
                    self.start_batch(paths, "zip".into());
                    self.suite_open("pocket");
                } else {
                    self.suite.add(paths);
                    if kind == "convert" {
                        self.suite_open("pocket")
                    } else {
                        self.p.suite.floating = true;
                    }
                }
            }
            _ => {}
        }
    }
    fn start_batch(&mut self, files: Vec<PathBuf>, format: String) {
        if self.suite.working() || files.is_empty() {
            return;
        }
        let (tx, rx) = mpsc::channel();
        self.suite.task = Some(rx);
        self.suite.outputs.clear();
        let out = self.p.folder.join("Pocket");
        let ctx = self.a.ctx.clone();
        thread::spawn(move || {
            let result = if format == "zip" {
                archive(&files, &out).map(|p| vec![p])
            } else {
                files
                    .iter()
                    .map(|p| {
                        engine::process(
                            engine::Job {
                                kind: "convert".into(),
                                source: p.to_string_lossy().into(),
                                option: format.clone(),
                            },
                            &out,
                            &AtomicBool::new(false),
                        )
                    })
                    .collect()
            };
            let _ = tx.send(result);
            ctx.request_repaint();
        });
    }
    pub fn pocket_ui(&mut self, ui: &mut Ui) {
        let en = self.p.en;
        let t = |a, b| tr(en, a, b);
        let c = &mut self.p.suite;
        toggle(
            ui,
            &mut c.remember,
            t(
                "Uchovat cesty i po restartu",
                "Remember paths after restart",
            ),
        );
        let mut files = ui.input(|i| {
            i.raw
                .dropped_files
                .iter()
                .filter_map(|f| f.path.clone())
                .collect::<Vec<_>>()
        });
        if button(
            ui,
            t("+ Přidat nebo přetáhnout soubory", "+ Add or drop files"),
            true,
        ) {
            files.extend(rfd::FileDialog::new().pick_files().unwrap_or_default())
        }
        if !files.is_empty() {
            self.suite.add(files)
        }
        let s = &mut self.suite;
        if s.working() {
            ui.spinner();
            ui.ctx().request_repaint_after(Duration::from_millis(300));
        }
        if !s.outputs.is_empty()
            && button(
                ui,
                t("Ukázat výsledek ve Finderu", "Show result in Finder"),
                false,
            )
            && let Err(e) = system::explore(&s.outputs[0], true)
        {
            self.notice = e
        }
        if s.files.is_empty() {
            controls::hint(
                ui,
                t(
                    "Pocket drží odkazy na soubory. Přidej je z různých složek a zpracuj najednou. Odebrání nemaže originály.",
                    "Pocket holds file references. Collect from multiple folders and handle them together. Removal keeps originals.",
                ),
            );
            return;
        }
        let mut send = false;
        let mut job = None;
        ui.columns(3, |cols| {
            send = button(&mut cols[0], "Portal", false);
            if button(&mut cols[1], "ZIP", false) {
                job = Some("zip".into());
            }
            if button(&mut cols[2], t("Vyprázdnit", "Clear"), false) {
                s.files.clear();
            }
        });
        if s.format.is_empty() {
            s.format = "png".into();
        }
        ui.columns(2, |cols| {
            let r = cols[0]
                .allocate_space(vec2(cols[0].available_width(), 33.))
                .1;
            controls::combo(
                &mut cols[0],
                r,
                "format",
                "",
                &mut s.format,
                &["png", "jpg", "webp"].map(|v| (v.to_owned(), v.to_uppercase())),
            );
            if button(&mut cols[1], t("Převést obrázky", "Convert images"), false) {
                job = Some(s.format.clone());
            }
        });
        let mut remove = None;
        for (i, p) in s.files.iter().enumerate() {
            let r = ui.allocate_space(vec2(ui.available_width(), 28.)).1;
            if !ui.is_rect_visible(r) {
                continue;
            }
            let name = p.file_name().unwrap_or_default().to_string_lossy();
            let g =
                controls::single_line(ui, &name, controls::font(13., false), TEXT, r.width() - 44.);
            ui.painter().galley(r.min + vec2(2., 6.), g, TEXT);
            ui.interact(
                r.with_max_x(r.right() - 40.),
                ui.id().with(("path", i)),
                Sense::hover(),
            )
            .on_hover_text(p.display().to_string());
            if controls::choice(ui, r.with_min_x(r.right() - 34.), "×", false).clicked() {
                remove = Some(i);
            }
        }
        if let Some(i) = remove {
            s.files.remove(i);
        }
        if let Some(format) = job {
            let files = s.files.clone();
            self.start_batch(files, format);
        }
        if send {
            self.suite_open("portal");
            self.suite.portal.extend(self.suite.files.clone());
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pocket_zip_dedup_and_unchanged_sources() {
        let d = tempfile::tempdir().unwrap();
        let a = d.path().join("žluť.txt");
        let b = d.path().join("sub").join("žluť.txt");
        fs::create_dir(b.parent().unwrap()).unwrap();
        fs::write(&a, b"1").unwrap();
        fs::write(&b, b"2").unwrap();
        let mut panel = Panel::default();
        panel.add(vec![a.clone(), a.clone(), b.clone()]);
        let mut settings = Settings::default();
        panel.persist_paths(&mut settings);
        assert!(settings.paths.is_empty());
        settings.remember = true;
        panel.persist_paths(&mut settings);
        let mut restored = Panel::default();
        restored.init(&settings);
        assert_eq!(restored.files, panel.files);
        settings.remember = false;
        panel.persist_paths(&mut settings);
        assert!(settings.paths.is_empty());
        assert_eq!(panel.files.len(), 2);
        let file = archive(&panel.files, d.path()).unwrap();
        assert!(fs::read(file).unwrap().starts_with(b"PK"));
        assert_eq!(fs::read(a).unwrap(), b"1");
        assert_eq!(fs::read(b).unwrap(), b"2");
    }
}
