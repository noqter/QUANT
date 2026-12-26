//! The panel under the menu bar icon: app mixer, recording and every tool. It works while the window is hidden.
use super::*;
use layout::{MUTED, TEXT, tr};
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
    /// Length of a clip.
    seconds: usize,
    items: Vec<V>,
}
pub fn init(app: &AppHandle) {
    let _ = APP.set(app.clone());
}
/// The menu bar icon that the panel hangs on.
pub fn under(tray: &tray_icon::TrayIcon) {
    if let Some(item) = tray.ns_status_item() {
        unsafe { native::under(&*item as *const _ as _, include_bytes!("../../ui/macos/mark.png"), read, act) }
    }
}
pub fn configure(p: &Prefs) {
    let mut look = LOOK.lock().unwrap();
    if look.items.is_empty() || look.en != p.en {
        look.items = catalog(p.en);
    }
    look.en = p.en;
    look.favs = p.favs.clone();
    look.seconds = p.record.seconds;
    look.uses = p.look.uses.iter().map(|(id, n)| (id.clone(), *n)).collect();
    look.hidden = p.look.hidden.iter().cloned().collect();
}
pub fn toggle() {
    *ERROR.lock().unwrap() = "";
    native::toggle()
}

/// Icon, title, what its button opens in the window, then the category and groups of the tools in it.
type Tab = (&'static str, &'static str, &'static str, &'static str, &'static str, &'static [&'static str]);
const TABS: [Tab; 9] = [
    ("mixer", "Mixér", "Mixer", "mixer", "", &[]),
    ("capture", "Nahrávání", "Recording", "capture", "", &[]),
    ("favorites", "Oblíbené", "Favorites", "favorites", "", &[]),
    ("download", "Stahování", "Downloads", "tools", "online", &["video", "audio"]),
    ("ytvideo", "Video", "Video", "tools", "media", &["video"]),
    ("audio", "Zvuk", "Audio", "tools", "media", &["audio"]),
    ("image", "Obrázky", "Images", "tools", "images", &["photo", "video"]),
    ("tools", "Nástroje", "Tools", "tools", "other", &["utils"]),
    ("case", "Text a čas", "Text & time", "tools", "other", &["text", "time"]),
];

fn icon(id: &str) -> String {
    static ICONS: LazyLock<HashMap<String, String>> =
        LazyLock::new(|| serde_json::from_str(include_str!("../../ui/icons.json")).unwrap());
    let parts = match id {
        // Only the panel has these.
        "quit" => r#"<path d="M12 3v9M6.8 6.4a8 8 0 1 0 10.4 0"/>"#,
        "more" => r#"<path d="M5 12h.01M12 12h.01M19 12h.01" stroke-width="2.6"/>"#,
        _ => ICONS.get(id).unwrap_or(&ICONS["tools"]),
    }
    .replace("currentColor", "#000");
    format!(
        r##"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="#000" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round">{parts}</svg>"##
    )
}
fn tools(look: &Look, tab: usize) -> Vec<V> {
    let (.., category, groups) = TABS[tab];
    let id = |t: &V| t["id"].as_str().unwrap_or_default().to_owned();
    let row = |t: &V| {
        let sound = t["category"] == "online" && id(t).ends_with("audio");
        let group = if sound { "audio" } else { t["group"].as_str().unwrap_or_default() };
        let key = match t["category"] == "online" {
            true if sound => "ytaudio".into(),
            true => "ytvideo".into(),
            false => id(t),
        };
        json!({"k": "button", "id": t["id"], "title": t["title"], "sub": t["sub"], "icon": icon(&key), "tint": rgba(layout::tint(t, group))})
    };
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
    list.into_iter().map(row).collect()
}
fn recording(en: bool, v: &capture::View, cover: bool, seconds: usize, folder: &Path) -> Vec<V> {
    let t = |cs, e| tr(en, cs, e);
    let record = if v.recording {
        format!("{} · {}", t("Ukončit záznam", "Stop recording"), overlay::elapsed(v.elapsed))
    } else {
        t("Spustit záznam", "Start recording").into()
    };
    let last = if en { format!("The last {seconds} s") } else { format!("Posledních {seconds} s") };
    let place = folder.strip_prefix(home()).map_or(folder.to_owned(), |p| Path::new("~").join(p));
    let mut rows = vec![
        json!({"k": "main", "id": "record", "title": record, "stay": true}),
        json!({"k": "switch", "id": "replay", "title": t("Klipy", "Clips"), "on": v.replay}),
        json!({"k": "switch", "id": "cover", "title": t("Krytí obrazovky", "Anti screen share"), "on": cover}),
        json!({"k": "line"}),
    ];
    for (id, key, title, sub, stay) in [
        ("clip", "clipping", t("Uložit klip", "Save clip"), last, true),
        ("shot", "screenshot", t("Snímek obrazovky", "Screenshot"), t("Vybrat oblast", "Select area").into(), false),
        ("library", "library", t("Knihovna", "Library"), t("Klipy, nahrávky a snímky", "Clips, recordings and screenshots").into(), false),
        ("folder", "folder", t("Výsledky", "Output"), place.to_string_lossy().into_owned(), false),
    ] {
        rows.push(json!({"k": "button", "id": id, "title": title, "sub": sub, "icon": icon(key),
            "tint": rgba(layout::tint(&V::Null, "video")), "stay": stay}));
    }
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
        let parts: [(&str, &str, Is, Is); 3] = [
            ("out", t("Výstup", "Output"), |d| d.output, |d| d.default_output),
            ("mic", t("Mikrofon", "Microphone"), |d| d.input, |d| d.default_input),
            ("alert", t("Systémové zvuky", "Alert sounds"), |d| d.output, |d| d.default_alert),
        ];
        for (id, title, fits, chosen) in parts {
            let choices: Vec<_> = self.devices.iter().filter(|d| fits(d)).map(|d| [&d.uid, &d.name]).collect();
            if choices.is_empty() {
                continue;
            }
            let value = self.devices.iter().find(|d| chosen(d)).map(|d| &d.uid);
            rows.push(json!({"k": "pick", "id": id, "title": title, "choices": choices, "value": value}));
            let level = match id {
                "out" => self.levels[0],
                "mic" => self.levels[1],
                _ => None,
            };
            if let Some((value, muted)) = level {
                rows.push(json!({"k": "level", "id": id, "title": title, "value": value, "muted": muted == Some(true), "fixed": muted.is_none()}));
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

/// For AppKit. `to_srgba_unmultiplied` goes through linear light and turns a faint white into grey.
fn rgba(c: Color32) -> [u8; 4] {
    let a = c.a();
    let part = |v: u8| if a == 0 { 0 } else { (f32::from(v) * 255. / f32::from(a)).round() as u8 };
    [part(c.r()), part(c.g()), part(c.b()), a]
}
/// The current look of the window, liquid glass included.
fn colors() -> V {
    let rgb = Color32::from_rgb;
    let glass = layout::glass();
    json!({
        "bg0": rgba(layout::BG),
        "bg": rgba(layout::bg()),
        "side": rgba(if glass { layout::glass_side() } else { rgb(16, 16, 19) }),
        "field": rgba(layout::field_bg()),
        "raised": rgba(layout::raised()),
        "line": rgba(layout::edge()),
        "rule": rgba(if glass { layout::edge() } else { rgb(30, 30, 35) }),
        "text": rgba(TEXT),
        "muted": rgba(MUTED),
        "accent": rgba(layout::green()),
        "red": rgba(layout::RED),
        "gold": rgba(mixer::GOLD),
        "off": rgba(rgb(65, 65, 73)),
        "rail": rgba(rgb(55, 56, 65)),
        "farrail": rgba(rgb(35, 35, 41)),
        "goldrail": rgba(rgb(78, 56, 32)),
    })
}
/// The same status as in the sidebar of the window: its colour and text.
fn status(look: &Look, v: &capture::View) -> Option<(&'static str, String)> {
    let t = |cs, e| tr(look.en, cs, e);
    Some(if v.recording {
        ("red", format!("REC  {}", overlay::elapsed(v.elapsed)))
    } else if v.saving > 0 {
        ("accent", t("Ukládám…", "Saving…").into())
    } else if !v.replay {
        return None;
    } else if v.sleeping {
        ("accent", t("Klipy · čekám", "Clips · idle").into())
    } else if !v.ready {
        ("accent", t("Klipy · start", "Clips · starting").into())
    } else {
        ("accent", format!("{} · {} s", t("Klipy", "Clips"), look.seconds))
    })
}
fn page(tab: usize, look: &Look, rows: Vec<V>, state: Option<(&str, String)>) -> V {
    let t = |cs, e| tr(look.en, cs, e);
    let heading = if tab == 2 && look.favs.is_empty() && !look.uses.is_empty() {
        t("Nejpoužívanější", "Most used")
    } else {
        t(TABS[tab].1, TABS[tab].2)
    };
    json!({
        "tab": tab,
        "tabs": TABS.map(|(id, cs, en, ..)| [icon(id), t(cs, en).into()]),
        "heading": heading,
        "rows": rows,
        "state": state,
        "colors": colors(),
        "glass": layout::glass(),
        "shade": glass::TINT,
        "open": [TABS[tab].3, &icon("open"), t("Otevřít v okně QUANT", "Open in the QUANT window")],
        "more": icon("more"),
        "foot": [
            ["settings", &icon("settings"), t("Nastavení", "Settings")],
            ["quit", &icon("quit"), t("Ukončit", "Quit")],
        ],
        "words": {
            "mute": t("Ztlumit", "Mute"),
            "unmute": t("Zapnout", "Unmute"),
            "more": t("Další možnosti", "More options"),
            "route": t("Výstup", "Output"),
            "full": t("Vrátit na 100 %", "Reset to 100 %"),
            "twice": t("Bílá čárka značí 100 %. Dvojklik vrátí 100 %.", "The white mark is 100 %. Double-click resets to 100 %."),
            "reset": t("Vrátit na 100 % a výchozí výstup", "Reset to 100 % and the default output"),
            "front": t("Přejít do aplikace", "Go to the app"),
        },
    })
}
fn read() -> String {
    let tab = TAB.load(SeqCst);
    // Core Audio may take a while, so the preferences are not locked meanwhile.
    let sound = if tab == 0 { Sound::read() } else { Default::default() };
    let Some(app) = APP.get() else { return String::new() };
    let view = app.hub.view();
    let look = LOOK.lock().unwrap();
    let rows = match tab {
        0 => sound.rows(look.en, *ERROR.lock().unwrap()),
        1 => recording(look.en, &view, cover::active(), look.seconds, &app.folder.lock().unwrap()),
        _ => tools(&look, tab),
    };
    page(tab, &look, rows, status(&look, &view)).to_string()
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
    fn faint_colours_keep_their_hue() {
        assert_eq!(rgba(layout::RED), layout::RED.to_array());
        assert_eq!(rgba(Color32::WHITE.gamma_multiply(layout::SHEEN)), [255, 255, 255, 18]);
        assert_eq!(rgba(Color32::TRANSPARENT), [0; 4]);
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
        assert_eq!(kinds, ["pick", "level", "pick", "level", "pick", "line", "app", "app", "app", "app"]);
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
