//! The panel under the menu bar icon: app mixer, recording and every tool. It works while the window is hidden.
use super::*;
use layout::tr;
use quant::mac::{audio, bar as native};
use std::sync::{LazyLock, OnceLock, atomic::AtomicUsize};

static APP: OnceLock<AppHandle> = OnceLock::new();
static TAB: AtomicUsize = AtomicUsize::new(0);
static LOOK: LazyLock<Mutex<Look>> = LazyLock::new(Default::default);
/// Why the last change in the mixer failed.
static ERROR: Mutex<&str> = Mutex::new("");
/// The output that the volumes in the panel belong to.
static OUT: Mutex<String> = Mutex::new(String::new());

/// The part of the preferences that the panel shows.
#[derive(Default)]
struct Look {
    en: bool,
    favs: HashSet<String>,
    hidden: HashSet<String>,
    uses: HashMap<String, u32>,
    items: Vec<V>,
}
pub fn init(app: &AppHandle) {
    let _ = APP.set(app.clone());
}
/// The menu bar icon that the panel hangs on.
pub fn under(tray: &tray_icon::TrayIcon) {
    if let Some(item) = tray.ns_status_item() {
        native::under(&*item as *const _ as _)
    }
}
pub fn configure(p: &Prefs) {
    let mut look = LOOK.lock().unwrap();
    if look.items.is_empty() || look.en != p.en {
        look.items = catalog(p.en);
    }
    look.en = p.en;
    look.favs = p.favs.clone();
    look.uses = p.look.uses.iter().map(|(id, n)| (id.clone(), *n)).collect();
    look.hidden = p.look.hidden.iter().cloned().collect();
}
pub fn toggle() {
    *ERROR.lock().unwrap() = "";
    native::toggle(include_bytes!("../../ui/macos/mark.png"), read, act)
}

/// SF Symbol, title, then the category and groups of the tools in the tab.
type Tab = (&'static str, &'static str, &'static str, &'static str, &'static [&'static str]);
const TABS: [Tab; 9] = [
    ("speaker.wave.2.fill", "Mixér hlasitosti", "Volume mixer", "", &[]),
    ("record.circle", "Nahrávání a klipy", "Recording and clips", "", &[]),
    ("star.fill", "Oblíbené", "Favorites", "", &[]),
    ("arrow.down.circle", "Stahování", "Downloads", "online", &["video", "audio"]),
    ("film", "Video", "Video", "media", &["video"]),
    ("waveform", "Zvuk", "Audio", "media", &["audio"]),
    ("photo", "Obrázky", "Images", "images", &["photo", "video"]),
    ("wrench.and.screwdriver", "Nástroje", "Tools", "other", &["utils"]),
    ("textformat", "Text a čas", "Text and time", "other", &["text", "time"]),
];

fn icon(id: &str) -> String {
    static ICONS: LazyLock<HashMap<String, String>> =
        LazyLock::new(|| serde_json::from_str(include_str!("../../ui/icons.json")).unwrap());
    let parts = ICONS.get(id).unwrap_or(&ICONS["tools"]).replace("currentColor", "#000");
    format!(
        r##"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="#000" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round">{parts}</svg>"##
    )
}
fn tools(look: &Look, tab: usize) -> Vec<V> {
    let (.., category, groups) = TABS[tab];
    let id = |t: &V| t["id"].as_str().unwrap_or_default().to_owned();
    let mut list: Vec<&V> = look.items.iter().filter(|t| !look.hidden.contains(&id(t))).collect();
    if tab == 2 {
        // Before the first star the tools that are used the most.
        let stars = !look.favs.is_empty();
        list.retain(|t| if stars { look.favs.contains(&id(t)) } else { look.uses.contains_key(&id(t)) });
        if !stars {
            list.sort_by_key(|t| std::cmp::Reverse(look.uses[&id(t)]));
            list.truncate(8);
        }
    } else {
        list.retain(|t| t["category"] == category && groups.iter().any(|g| t["group"] == *g));
    }
    if list.is_empty() {
        return vec![json!({"k": "note", "title": tr(look.en, "Přidej nástroj hvězdičkou v QUANT.", "Star a tool in QUANT to see it here.")})];
    }
    list.iter().map(|t| json!({"k": "button", "id": t["id"], "title": t["title"], "icon": icon(&id(t))})).collect()
}
fn recording(en: bool, v: &capture::View, cover: bool) -> Vec<V> {
    let t = |cs, e| tr(en, cs, e);
    let record = if v.recording {
        format!("{} · {:02}:{:02}", t("Zastavit nahrávání", "Stop recording"), v.elapsed / 60, v.elapsed % 60)
    } else {
        t("Nahrávat", "Record").into()
    };
    let dot = if v.recording { "stop.circle.fill" } else { "record.circle" };
    let mut rows = vec![
        json!({"k": "button", "id": "record", "title": record, "icon": dot, "on": v.recording, "stay": true}),
        json!({"k": "button", "id": "clip", "title": t("Uložit klip", "Save clip"), "icon": "scissors", "stay": true}),
        json!({"k": "button", "id": "shot", "title": t("Snímek obrazovky", "Screenshot"), "icon": "camera.viewfinder"}),
        json!({"k": "line"}),
        json!({"k": "switch", "id": "replay", "title": t("Klipování", "Clipping"), "on": v.replay}),
        json!({"k": "switch", "id": "cover", "title": t("Krytí obrazovky", "Anti screen share"), "on": cover}),
        json!({"k": "line"}),
        json!({"k": "button", "id": "library", "title": t("Knihovna", "Library"), "icon": icon("library")}),
        json!({"k": "button", "id": "folder", "title": t("Výsledky", "Output"), "icon": icon("folder")}),
    ];
    if !v.error.is_empty() {
        rows.insert(0, json!({"k": "note", "title": record::message(en, &v.error), "bad": true}));
    }
    rows
}

/// What the mixer shows, read from macOS.
#[derive(Default)]
struct Sound {
    devices: Vec<audio::Device>,
    /// Volume and mute of the output and of the microphone.
    levels: [Option<(u32, Option<bool>)>; 2],
    apps: Vec<audio::App>,
}
impl Sound {
    fn read() -> Self {
        let devices = audio::devices();
        let level = |uid: &str, mic| Some((mixer::percent(audio::volume(uid, mic)?), audio::muted(uid, mic)));
        let output = devices.iter().find(|d| d.default_output).map(|d| d.uid.clone()).unwrap_or_default();
        let input = devices.iter().find(|d| d.default_input).map(|d| d.uid.clone()).unwrap_or_default();
        // As on Windows, a boost ends when another output is chosen.
        let mut out = OUT.lock().unwrap();
        if *out != output {
            audio::end_boosts(&output);
            *out = output.clone();
        }
        Self {
            levels: [level(&output, false), level(&input, true)],
            apps: if output.is_empty() { vec![] } else { audio::apps(&output) },
            devices,
        }
    }
    fn rows(&self, en: bool, error: &str) -> Vec<V> {
        let t = |cs, e| tr(en, cs, e);
        let mut rows = vec![];
        if !error.is_empty() {
            rows.push(json!({"k": "note", "title": mixer::message(en, error), "bad": true}));
        }
        type Is = fn(&audio::Device) -> bool;
        let parts: [(&str, &str, &str, Is, Is); 3] = [
            ("out", "hifispeaker", t("Výstup", "Output"), |d| d.output, |d| d.default_output),
            ("alert", "bell", t("Systémové zvuky", "Alert sounds"), |d| d.output, |d| d.default_alert),
            ("mic", "mic", t("Mikrofon", "Microphone"), |d| d.input, |d| d.default_input),
        ];
        for (id, symbol, title, fits, chosen) in parts {
            let choices: Vec<_> = self.devices.iter().filter(|d| fits(d)).map(|d| [&d.uid, &d.name]).collect();
            if choices.is_empty() {
                continue;
            }
            let value = self.devices.iter().find(|d| chosen(d)).map(|d| &d.uid);
            rows.push(json!({"k": "pick", "id": id, "icon": symbol, "title": title, "choices": choices, "value": value}));
            let level = match id {
                "out" => self.levels[0].map(|l| (l, "speaker.wave.2.fill", "speaker.slash.fill")),
                "mic" => self.levels[1].map(|l| (l, "mic.fill", "mic.slash.fill")),
                _ => None,
            };
            if let Some(((value, muted), on, off)) = level {
                rows.push(json!({"k": "level", "id": id, "title": title, "value": value, "icon": on, "off": off,
                    "muted": muted == Some(true), "fixed": muted.is_none()}));
            }
        }
        rows.push(json!({"k": "line"}));
        let own = [String::new(), t("Výchozí", "Default").into()];
        let outputs = self.devices.iter().filter(|d| d.output && !d.default_output);
        let routes: Vec<_> = std::iter::once(own).chain(outputs.map(|d| [d.uid.clone(), d.name.clone()])).collect();
        for a in &self.apps {
            rows.push(json!({"k": "app", "id": a.key, "title": a.name, "value": a.volume, "muted": a.muted,
                "active": a.active, "route": a.route, "choices": routes}));
        }
        if self.apps.is_empty() {
            rows.push(json!({"k": "note", "title": t("Žádná aplikace teď nepoužívá zvuk.", "No app uses sound now.")}));
        }
        rows
    }
}

fn page(tab: usize, look: &Look, rows: Vec<V>) -> V {
    let t = |cs, e| tr(look.en, cs, e);
    let [r, g, b, _] = layout::green().to_array();
    let heading = if tab == 2 && look.favs.is_empty() && !look.uses.is_empty() {
        t("Nejpoužívanější", "Most used")
    } else {
        t(TABS[tab].1, TABS[tab].2)
    };
    json!({
        "tab": tab,
        "tabs": TABS.map(|(symbol, cs, en, ..)| [symbol, t(cs, en)]),
        "heading": heading,
        "rows": rows,
        "accent": [r, g, b],
        "foot": [
            ["show", "macwindow", t("Otevřít", "Open")],
            ["settings", "gearshape", t("Nastavení", "Settings")],
            ["quit", "power", t("Ukončit", "Quit")],
        ],
        "words": {
            "mute": t("Ztlumit", "Mute"),
            "unmute": t("Zapnout zvuk", "Unmute"),
            "more": t("Další možnosti", "More options"),
            "route": t("Výstup", "Output"),
            "reset": t("Vrátit na 100 % a výchozí výstup", "Reset to 100 % and the default output"),
            "front": t("Přejít do aplikace", "Go to the app"),
        },
    })
}
fn read() -> String {
    let tab = TAB.load(SeqCst);
    // Core Audio may take a while, so the preferences are not locked meanwhile.
    let sound = if tab == 0 { Sound::read() } else { Default::default() };
    let look = LOOK.lock().unwrap();
    let rows = match tab {
        0 => sound.rows(look.en, *ERROR.lock().unwrap()),
        1 => APP.get().map(|a| recording(look.en, &a.hub.view(), cover::active())).unwrap_or_default(),
        _ => tools(&look, tab),
    };
    page(tab, &look, rows).to_string()
}

/// What was done with a row. Presses come on the main thread, the rest from the queue of the panel.
fn act(row: &str, action: &str, value: &str) {
    if action == "press" {
        if let Some(app) = APP.get() {
            command(app, row)
        }
        return;
    }
    if action == "tab" {
        TAB.store(value.parse().unwrap_or(0).min(TABS.len() - 1), SeqCst);
        *ERROR.lock().unwrap() = "";
        return;
    }
    let done = if ["out", "alert", "mic"].contains(&row) {
        device(row, action, value).then_some(()).ok_or("device")
    } else {
        app_sound(row, action, value)
    };
    *ERROR.lock().unwrap() = done.err().unwrap_or_default();
}
fn device(row: &str, action: &str, value: &str) -> bool {
    use audio::Role::*;
    let mic = row == "mic";
    if action == "pick" {
        return audio::set_default(value, if mic { Input } else if row == "out" { Output } else { Alert });
    }
    let Ok(uid) = audio::resolve("", mic) else { return false };
    let muted = audio::muted(&uid, mic);
    match action {
        "mute" => audio::set_mute(&uid, mic, muted != Some(true)),
        _ => {
            if muted == Some(true) {
                audio::set_mute(&uid, mic, false);
            }
            audio::set_volume(&uid, mic, value.parse().unwrap_or(0).min(100) as f32 / 100.)
        }
    }
}
fn app_sound(key: &str, action: &str, value: &str) -> std::result::Result<(), &'static str> {
    let output = audio::resolve("", false).map_err(|_| "device")?;
    let app = audio::apps(&output).into_iter().find(|a| a.key == key).ok_or("boost")?;
    match action {
        "level" => {
            // Only an app that plays can be louder than 100 %.
            let top = if app.active { 200 } else { 100 };
            audio::set_app(&output, key, Some(value.parse().unwrap_or(100).min(top)), Some(false))
        }
        "mute" => audio::set_app(&output, key, None, Some(!app.muted)),
        "route" => audio::set_route(&output, key, value),
        "reset" => audio::set_route(&output, key, "").and_then(|_| audio::set_app(&output, key, Some(100), Some(false))),
        _ => {
            quant::mac::activate(app.pid);
            Ok(())
        }
    }
    .map_err(|e| mixer::code(&e))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn device(uid: &str, input: bool, chosen: bool) -> audio::Device {
        audio::Device {
            uid: uid.into(),
            name: uid.into(),
            input,
            output: !input,
            default_input: input && chosen,
            default_output: !input && chosen,
            default_alert: !input && chosen,
        }
    }
    fn sample() -> Sound {
        let app = |key: &str, name: &str, volume, muted, active, route: &str| audio::App {
            key: key.into(),
            pid: 1,
            name: name.into(),
            volume,
            muted,
            active,
            route: route.into(),
        };
        Sound {
            devices: vec![
                device("MacBook Pro Speakers", false, true),
                device("AirPods Pro", false, false),
                device("MacBook Pro Microphone", true, true),
            ],
            levels: [Some((37, Some(false))), Some((44, Some(false)))],
            apps: vec![
                app("/System/Library/CoreServices/Finder.app", "Finder", 100, false, false, ""),
                app("/System/Applications/Mail.app", "Mail", 60, true, false, ""),
                app("/System/Applications/Music.app", "Music", 123, false, true, "AirPods Pro"),
                app("/Applications/Safari.app", "Safari", 100, false, true, ""),
            ],
        }
    }
    #[test]
    fn every_tool_is_in_one_tab() {
        let look = Look { items: catalog(true), ..Default::default() };
        let mut seen: Vec<String> = (3..TABS.len())
            .flat_map(|tab| tools(&look, tab))
            .map(|r| r["id"].as_str().unwrap().to_owned())
            .collect();
        seen.sort();
        let mut all: Vec<String> = look.items.iter().map(|t| t["id"].as_str().unwrap().to_owned()).collect();
        all.sort();
        assert_eq!(seen, all);
    }
    #[test]
    fn favorites_come_before_the_most_used() {
        let mut look = Look { items: catalog(true), ..Default::default() };
        let ids = |look: &Look| tools(look, 2).iter().map(|r| r["id"].as_str().unwrap_or("").to_owned()).collect::<Vec<_>>();
        assert_eq!(ids(&look), [""]);
        look.uses = [("qr".into(), 1), ("mixer".into(), 5), ("gone".into(), 9)].into();
        assert_eq!(ids(&look), ["mixer", "qr"]);
        look.hidden = ["mixer".into()].into();
        assert_eq!(ids(&look), ["qr"]);
        look.favs = ["json".into()].into();
        assert_eq!(ids(&look), ["json"]);
    }
    #[test]
    fn mixer_offers_other_outputs_and_hides_missing_controls() {
        let mut sound = sample();
        let rows = sound.rows(true, "");
        let kinds: Vec<_> = rows.iter().map(|r| r["k"].as_str().unwrap()).collect();
        assert_eq!(kinds, ["pick", "level", "pick", "pick", "level", "line", "app", "app", "app", "app"]);
        assert_eq!(rows[6]["choices"], json!([["", "Default"], ["AirPods Pro", "AirPods Pro"]]));
        // HDMI has no volume, and a Mac mini has no microphone.
        sound.levels = [None, None];
        sound.devices.retain(|d| !d.input);
        sound.apps.clear();
        let rows = sound.rows(true, "permission");
        let kinds: Vec<_> = rows.iter().map(|r| r["k"].as_str().unwrap()).collect();
        assert_eq!(kinds, ["note", "pick", "pick", "line", "note"]);
    }
}
