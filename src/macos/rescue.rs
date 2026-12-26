use super::*;
use eframe::egui;
use layout::{action_cell, choose, primary, tr};
use quant::workshop::{Scan, duplicates};
use quant::{engine, mac::tools};
use std::{os::unix::fs::MetadataExt as _, process::Command};
#[derive(Default)]
pub struct Files {
    root: Option<PathBuf>,
    mode: String,
    scan: Arc<Mutex<Option<Scan>>>,
    source: String,
    destination: String,
    filter: String,
}
// PhotoRec looks for file families, so one choice can bring related formats too.
fn search(filter: &str) -> Option<String> {
    let families: &[&str] = match filter {
        "images" => &["jpg", "png", "tif", "riff", "mov"],
        "video" => &["mov", "mkv", "riff"],
        "documents" => &["pdf", "doc", "zip", "txt"],
        "audio" => &["mp3", "riff", "flac", "mov"],
        "all" => return Some("partition_none,fileopt,everything,enable,search".into()),
        _ => return None,
    };
    let enabled: String = families.iter().map(|f| format!(",{f},enable")).collect();
    Some(format!(
        "partition_none,fileopt,everything,disable{enabled},search"
    ))
}
// "/dev/disk4s1" is on disk 4. APFS volumes of one container share it and its free space.
fn disk(device: &str) -> Option<u32> {
    let rest = device.strip_prefix("/dev/disk")?;
    let end = rest
        .find(|c: char| !c.is_ascii_digit())
        .unwrap_or(rest.len());
    rest[..end].parse().ok()
}
fn quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\\''"))
}
/// The Terminal script. `None` unless the source is a whole volume and the results go elsewhere.
fn script(tool: &str, source: &str, target: &str, folder: &str, filter: &str) -> Option<String> {
    if disk(source)? == disk(target)? {
        return None;
    }
    let search = search(filter)?;
    let raw = source.replacen("/dev/disk", "/dev/rdisk", 1);
    Some(format!(
        "#!/bin/sh\nrm -f -- \"$0\"\ncd {} || exit 1\n/usr/bin/sudo {} /log /d ./recup /cmd {} {}\n/usr/bin/sudo /usr/sbin/chown -R \"$(/usr/bin/id -u)\" .\n",
        quote(folder),
        quote(tool),
        quote(&raw),
        quote(&search),
    ))
}
fn start(script: &str) -> std::io::Result<bool> {
    use std::{io::Write, os::unix::fs::PermissionsExt};
    let mut file = tempfile::Builder::new()
        .prefix("QUANT-PhotoRec-")
        .suffix(".command")
        .tempfile()?;
    file.write_all(script.as_bytes())?;
    file.as_file()
        .set_permissions(fs::Permissions::from_mode(0o700))?;
    let (_, path) = file.keep().map_err(|e| e.error)?;
    Ok(Command::new("/usr/bin/open")
        .args(["-a", "Terminal"])
        .arg(path)
        .status()?
        .success())
}
// Creates the results folder and proves it is not on the volume being rescued.
fn results(target: &Path, source: &Path) -> Option<PathBuf> {
    let folder = target.join("QUANT Recovered");
    let _ = fs::create_dir(&folder);
    let meta = fs::symlink_metadata(&folder).ok()?;
    (meta.is_dir() && meta.dev() != fs::metadata(source).ok()?.dev()).then_some(folder)
}
impl App {
    pub fn restore_ui(&mut self, ui: &mut Ui) {
        let en = self.p.en;
        let s = &mut self.rescue;
        let volumes = tools::volumes();
        let startup = volumes.first().map(|v| v.path.clone()).unwrap_or_default();
        let item = |v: &tools::Volume| (v.path.to_string_lossy().into_owned(), v.name.clone());
        // Only attached volumes can be searched, never the running system.
        let sources: Vec<_> = volumes
            .iter()
            .filter(|v| v.path != startup)
            .map(item)
            .collect();
        ui.label(tr(
            en,
            "Na zdrojový disk nic neukládej. Přepsaná data už nelze obnovit.",
            "Stop writing to the source drive. Overwritten data cannot be recovered.",
        ));
        if !sources.iter().any(|(v, _)| v == &s.source) {
            s.source = sources.first().map(|d| d.0.clone()).unwrap_or_default()
        }
        let source = volumes
            .iter()
            .find(|v| v.path.to_string_lossy() == s.source.as_str());
        let targets: Vec<_> = volumes
            .iter()
            .filter(|v| {
                !v.read_only && source.is_some_and(|from| disk(&from.device) != disk(&v.device))
            })
            .map(item)
            .collect();
        if sources.is_empty() {
            ui.label(tr(
                en,
                "Připoj disk, ze kterého chceš obnovovat (flash disk, kartu, externí disk). Systémový disk Macu prohledat nelze.",
                "Connect the drive you want to recover from (stick, card, external disk). The Mac's startup disk cannot be searched.",
            ));
        } else {
            choose(
                ui,
                "from",
                tr(en, "Hledat na", "Search on"),
                &mut s.source,
                &sources,
            );
        }
        if !targets.iter().any(|(v, _)| v == &s.destination) {
            s.destination = targets.first().map(|d| d.0.clone()).unwrap_or_default()
        }
        if !targets.is_empty() {
            choose(
                ui,
                "to",
                tr(en, "Obnovit na", "Recover to"),
                &mut s.destination,
                &targets,
            );
        }
        if s.filter.is_empty() {
            s.filter = "images".into()
        }
        let filters = [
            ("images", tr(en, "Fotky", "Photos")),
            ("video", "Video"),
            ("documents", tr(en, "Dokumenty", "Documents")),
            ("audio", "Audio"),
            ("all", tr(en, "Vše", "All")),
        ]
        .map(|(a, b)| (a.to_owned(), b.to_owned()));
        choose(
            ui,
            "filter",
            tr(en, "Typ souborů", "File types"),
            &mut s.filter,
            &filters,
        );
        let tool = engine::tool("photorec");
        if !tool.is_file() {
            ui.label(tr(en,"Je potřeba PhotoRec (balík testdisk). Nainstaluj ho v Terminálu. Instalace na zdrojový disk může přepsat data.","PhotoRec (testdisk package) is required. Install it in Terminal. Installing onto the source drive may overwrite data."));
            ui.monospace("brew install testdisk");
            if action_cell(ui, tr(en, "Kopírovat příkaz", "Copy command"), false) {
                ui.ctx().copy_text("brew install testdisk".into())
            }
        }
        let from = volumes
            .iter()
            .find(|v| v.path.to_string_lossy() == s.source.as_str());
        let to = volumes
            .iter()
            .find(|v| v.path.to_string_lossy() == s.destination.as_str());
        if let (true, Some(from), Some(to)) = (tool.is_file(), from, to) {
            let base = if to.path == startup {
                tools::home()
            } else {
                to.path.clone()
            };
            ui.label(tr(en,"PhotoRec poběží v Terminálu a zeptá se na heslo správce. Výsledky budou ve složce QUANT Recovered. Názvy a složky se neobnoví.","PhotoRec runs in Terminal and asks for the admin password. Results go to the QUANT Recovered folder. Names and folders are not restored."));
            if primary(ui, tr(en, "Spustit PhotoRec", "Start PhotoRec")) {
                let started = results(&base, &from.path).and_then(|folder| {
                    let text = script(
                        tool.to_str()?,
                        &from.device,
                        &to.device,
                        folder.to_str()?,
                        &s.filter,
                    )?;
                    start(&text).ok().filter(|ok| *ok)
                });
                if started.is_none() {
                    self.notice = tr(
                        en,
                        "Spuštění se nezdařilo. Zkontroluj cílový disk.",
                        "Launch failed. Check the target drive.",
                    )
                    .into();
                }
            }
        }
        if action_cell(ui, tr(en, "Otevřít Koš", "Open Trash"), false)
            && let Err(e) = system::explore(&tools::home().join(".Trash"), false)
        {
            self.notice = e;
        }
    }
    pub fn duplicate_ui(&mut self, ui: &mut Ui) {
        let en = self.p.en;
        let s = &mut self.rescue;
        let mut start = None;
        ui.add_enabled_ui(!self.busy, |ui| {
            if action_cell(ui, tr(en, "Vybrat složku", "Choose folder"), false)
                && let Some(root) = rfd::FileDialog::new().pick_folder()
            {
                s.root = Some(root);
                s.scan = Default::default();
            }
            if let Some(p) = &s.root {
                ui.add(egui::Label::new(p.display().to_string()).truncate())
                    .on_hover_text(p.display().to_string());
            }
            if s.mode.is_empty() {
                s.mode = "exact".into()
            }
            let choices = [
                ("exact", tr(en, "Přesné kopie", "Exact copies")),
                ("similar", tr(en, "I podobné", "Include similar")),
            ]
            .map(|(a, b)| (a.to_owned(), b.to_owned()));
            let before = s.mode.clone();
            choose(ui, "comparison", "", &mut s.mode, &choices);
            if before != s.mode {
                s.scan = Default::default();
            }
            ui.label(tr(
 en,
 "Přesné kopie podle SHA-256. Podobnost fotek a videí je odhad. Nic se nemaže.",
 "Exact copies use SHA-256. Photo and video similarity is approximate. Nothing is deleted.",
 ));
            if let Some(root) = &s.root
                && primary(ui, tr(en, "Porovnat soubory", "Compare files"))
            {
                s.scan = Default::default();
                start = Some((root.clone(), s.mode == "similar", s.scan.clone()));
            }
        });
        if let Some((root, near, shared)) = start {
            self.work(move |cancel| match duplicates(&root, near, cancel) {
                Ok(report) => {
                    *shared.lock().unwrap() = Some(report);
                    (vec![], String::new())
                }
                Err(e) => (vec![], e),
            });
            return;
        }
        let report = s.scan.lock().unwrap();
        if let Some(r) = &*report {
            ui.label(format!(
                "{} {}   ·   {} {}   ·   {} {}",
                tr(en, "Souborů", "Files"),
                r.checked,
                tr(en, "Skupin", "Groups"),
                r.groups.len(),
                tr(en, "Přeskočeno", "Skipped"),
                r.skipped
            ));
            for (idx, (exact, paths)) in r.groups.iter().enumerate() {
                ui.separator();
                ui.strong(format!(
                    "{} {}  ·  {}",
                    if *exact {
                        tr(en, "Shoda", "Exact")
                    } else {
                        tr(en, "Podobné", "Similar")
                    },
                    idx + 1,
                    paths.len()
                ));
                for p in paths {
                    if ui
                        .add(
                            egui::Button::new(p.display().to_string())
                                .truncate()
                                .min_size(vec2(ui.available_width(), 30.)),
                        )
                        .on_hover_text(p.display().to_string())
                        .clicked()
                    {
                        if let Err(e) = system::explore(p, true) {
                            self.notice = e;
                        }
                    }
                }
            }
        }
    }
}
#[test]
fn recovery_arguments() {
    let ok = |from, to, filter| script("/x/photorec", from, to, "/Volumes/B/out", filter);
    // Same volume, same APFS container, unknown device or filter.
    assert!(ok("/dev/disk4s1", "/dev/disk4s1", "all").is_none());
    assert!(ok("/dev/disk4s1", "/dev/disk4s2", "all").is_none());
    assert!(ok("server:/share", "/dev/disk3s1", "all").is_none());
    assert!(ok("/dev/disk4s1", "/dev/disk3s1", "nothing").is_none());
    let text = ok("/dev/disk4s1", "/dev/disk3s1", "video").unwrap();
    assert!(text.contains("'/dev/rdisk4s1' 'partition_none,fileopt,everything,disable,mov,enable"));
}
#[test]
fn hostile_names_stay_text_in_the_terminal_script() {
    let dir = tempfile::tempdir().unwrap();
    let marker = dir.path().join("marker");
    let name = format!("a ' $(touch {0}) `touch {0}` ; b", marker.display());
    let out = Command::new("/bin/sh")
        .args(["-c", &format!("printf %s {}", quote(&name))])
        .output()
        .unwrap();
    assert_eq!(out.stdout, name.as_bytes());
    assert!(!marker.exists());
}
#[test]
fn results_never_land_on_the_source() {
    let dir = tempfile::tempdir().unwrap();
    assert!(results(dir.path(), dir.path()).is_none());
}
