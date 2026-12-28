mod bar;
mod capture;
mod clicker;
mod connect;
mod cover;
#[path = "../controls.rs"]
mod controls;
#[path = "../cues.rs"]
mod cues;
mod deck;
mod display;
mod firewall;
#[path = "../flow.rs"]
mod flow;
mod glass;
#[path = "../layout.rs"]
mod layout;
#[path = "../look.rs"]
mod look;
mod limiter;
mod media;
mod mixer;
#[path = "../narration.rs"]
mod narration;
mod overlay;
#[path = "../phone.rs"]
mod phone;
mod point_hud;
#[path = "../popup.rs"]
mod popup;
mod record;
mod rescue;
mod resize;
#[path = "../share.rs"]
mod share;
mod shot;
mod sorter;
mod sound;
mod storage;
mod suite;
#[path = "../tabs.rs"]
mod tabs;
#[path = "../symbols.rs"]
mod symbols;
mod timeline;
#[path = "../tools.rs"]
mod tools;
mod updates;
mod vision;
mod voice;
mod welcome;
use eframe::egui::*;
use global_hotkey::{GlobalHotKeyEvent, GlobalHotKeyManager, hotkey::HotKey};
use quant::{
    engine::{self, Result, err},
    mac::{self, POINT, RECT},
    system,
};
use raw_window_handle::{HasWindowHandle, RawWindowHandle};
use serde::{Deserialize, Serialize};
use serde_json::{Value as V, json};
use std::{
    collections::{HashMap, HashSet},
    fs,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering::SeqCst},
        mpsc,
    },
    time::{Duration, Instant},
};
use tray_icon::{
    MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent,
    menu::{Menu, MenuEvent, MenuItem},
};
/// Displays in global points, the main one first.
fn monitors() -> Vec<RECT> {
    mac::displays().iter().map(|d| d.rect).collect()
}
type Event = (&'static str, V);
#[derive(Clone)]
struct AppHandle {
    ctx: Context,
    hwnd: isize,
    hub: capture::Hub,
    tx: mpsc::Sender<Event>,
    quit: Arc<AtomicBool>,
    folder: Arc<Mutex<PathBuf>>,
    intent: Arc<Mutex<[bool; 2]>>,
}
impl AppHandle {
    fn emit(&self, id: &'static str, v: impl Serialize) -> Result<()> {
        self.tx.send((id, json!(v))).map_err(err)?;
        self.ctx.request_repaint();
        Ok(())
    }
    fn visible(&self, on: bool) {
        mac::window_show(self.hwnd, on);
        self.ctx.request_repaint()
    }
}
fn folder(app: AppHandle) -> Result<PathBuf> {
    Ok(app.folder.lock().unwrap().clone())
}
fn save_intent(app: &AppHandle, action: &str, on: bool) {
    let mut flags = app.intent.lock().unwrap();
    let slot = usize::from(action != "record");
    if flags[slot] == on {
        return;
    }
    flags[slot] = on;
    let _ = write("intent", &*flags);
}
fn home() -> PathBuf {
    PathBuf::from(std::env::var_os("HOME").unwrap_or_default())
}
fn user_folder(desktop: bool) -> PathBuf {
    home().join(if desktop { "Desktop" } else { "Downloads" })
}
fn dir() -> PathBuf {
    // Tests leave the settings of the user alone.
    if cfg!(test) {
        return std::env::temp_dir().join("QUANT-test");
    }
    home().join("Library/Application Support/QUANT")
}
fn write(name: &str, value: &impl Serialize) -> Result<()> {
    write_to(&dir(), name, value)
}
fn write_to(d: &Path, name: &str, value: &impl Serialize) -> Result<()> {
    fs::create_dir_all(d).map_err(err)?;
    let tmp = d.join(format!("{name}.new"));
    fs::write(&tmp, serde_json::to_vec_pretty(value).map_err(err)?).map_err(err)?;
    fs::rename(tmp, d.join(format!("{name}.json"))).map_err(err)
}
fn read<T: serde::de::DeserializeOwned + Default>(name: &str) -> T {
    fs::read(dir().join(format!("{name}.json")))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default()
}
struct Keys;
thread_local! {static REG:std::cell::RefCell<(Option<GlobalHotKeyManager>,Vec<HotKey>)>=std::cell::RefCell::new((GlobalHotKeyManager::new().ok(),vec![]));}
impl Keys {
    fn register(&self, k: HotKey) -> Result<()> {
        REG.with(|r| {
            let (m, keys) = &mut *r.borrow_mut();
            m.as_ref().ok_or("Hotkey")?.register(k).map_err(err)?;
            keys.push(k);
            Ok(())
        })
    }
    fn unregister_all(&self) -> Result<()> {
        REG.with(|r| {
            let (m, keys) = &mut *r.borrow_mut();
            if let Some(m) = m {
                for k in keys.drain(..) {
                    let _ = m.unregister(k);
                }
            }
            Ok(())
        })
    }
}
fn tray_menu(en: bool) -> Result<Menu> {
    let labels = if en {
        [
            "Open",
            "Save clip",
            "Screenshot",
            "Switch size",
            "Output",
            "Anti screen share",
            "Quit",
        ]
    } else {
        [
            "Otevřít",
            "Uložit klip",
            "Snímek obrazovky",
            "Přepnout velikost",
            "Výsledky",
            "Krytí obrazovky",
            "Ukončit",
        ]
    };
    let menu = Menu::new();
    for (key, label) in ["show", "clip", "shot", "mode", "folder", "cover", "quit"]
        .into_iter()
        .zip(labels)
    {
        menu.append(&MenuItem::with_id(key, label, true, None))
            .map_err(err)?;
    }
    Ok(menu)
}
/// An action from the menu bar, on the main thread.
fn command(app: &AppHandle, id: &str) {
    let done = match id {
        "cover" if cover::active() => {
            cover::hide();
            Ok(())
        }
        "cover" => cover::show(app),
        "clip" | "record" | "replay" => capture::dispatch(app, id),
        "shot" => {
            shot::start(app, shot::Mode::Pick, false);
            Ok(())
        }
        "folder" => folder(app.clone()).and_then(|p| system::explore(&p, false)),
        "quit" => {
            app.quit.store(true, SeqCst);
            app.visible(true);
            app.ctx.send_viewport_cmd(ViewportCommand::Close);
            Ok(())
        }
        "mode" => {
            app.visible(true);
            app.emit("mode", true)
        }
        "show" => {
            app.visible(true);
            Ok(())
        }
        // A tool or a page.
        _ => {
            app.visible(true);
            app.emit("open", id)
        }
    };
    if let Err(e) = done {
        let _ = app.emit("capture-warning", e);
        app.visible(true);
    }
}
fn tray(a: &AppHandle, en: bool) -> Result<tray_icon::TrayIcon> {
    let menu = tray_menu(en)?;
    let app = a.clone();
    MenuEvent::set_event_handler(Some(Arc::new(move |e: MenuEvent| command(&app, &e.id.0))));
    bar::init(a);
    TrayIconEvent::set_event_handler(Some(|e| {
        if matches!(
            e,
            TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Up,
                ..
            }
        ) {
            bar::toggle()
        }
    }));
    let icon = logo();
    let tray = TrayIconBuilder::new()
        .with_tooltip("QUANT")
        .with_menu(Box::new(menu))
        .with_menu_on_left_click(false)
        .with_icon(tray_icon::Icon::from_rgba(icon.rgba, icon.width, icon.height).map_err(err)?)
        .build()
        .map_err(err)?;
    bar::under(&tray);
    Ok(tray)
}
fn logo() -> IconData {
    let img = image::load_from_memory(include_bytes!("../../tray.png"))
        .unwrap()
        .into_rgba8();
    IconData {
        width: img.width(),
        height: img.height(),
        rgba: img.into_raw(),
    }
}
#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(default)]
struct Prefs {
    en: bool,
    compact: bool,
    /// The window has any size and no Compact button.
    free_size: bool,
    pinned: bool,
    toured: bool,
    /// The step of an open guide. macOS restarts QUANT after some permissions.
    tour: usize,
    greeting: bool,
    check_updates: bool,
    /// Closing the window only hides it, so clips and shortcuts go on.
    background: bool,
    /// QUANT Microphone was used, so it is there from the start.
    microphone: bool,
    show_record: bool,
    show_clips: bool,
    favs: HashSet<String>,
    notes: HashMap<String, String>,
    options: HashMap<String, String>,
    folder: PathBuf,
    record: capture::Options,
    resume: [bool; 2],
    reveal_result: bool,
    positions: [Option<[f32; 2]>; 2],
    size: [f32; 2],
    compact_size: [f32; 2],
    plan: clicker::Plan,
    category: usize,
    group: usize,
    display: display::Settings,
    sorter: sorter::Config,
    mobile: connect::Settings,
    suite: suite::Settings,
    mic_trim: HashMap<String, mixer::Trim>,
    mic_extra: HashMap<String, f32>,
    narration: narration::Settings,
    limit: limiter::Settings,
    look: look::Settings,
    shot: shot::Settings,
    /// The version that last ran, to say once that QUANT was updated.
    seen: String,
}
impl Default for Prefs {
    fn default() -> Self {
        Self {
            en: false,
            compact: true,
            free_size: true,
            check_updates: true,
            background: true,
            microphone: false,
            pinned: false,
            toured: true,
            tour: 0,
            greeting: true,
            show_record: true,
            show_clips: false,
            folder: user_folder(false).join("QUANT"),
            favs: Default::default(),
            notes: Default::default(),
            options: Default::default(),
            record: Default::default(),
            resume: [false, true],
            reveal_result: false,
            positions: [None, None],
            size: [980., 660.],
            compact_size: [476., 300.],
            plan: clicker::Plan {
                points: vec![],
                button: "left".into(),
                interval: 100,
                cycles: 0,
                countdown: 3,
                double: false,
                stop: clicker::default_stop(),
            },
            category: 0,
            group: 0,
            display: Default::default(),
            sorter: Default::default(),
            mobile: Default::default(),
            suite: Default::default(),
            mic_trim: Default::default(),
            mic_extra: Default::default(),
            narration: Default::default(),
            limit: Default::default(),
            look: Default::default(),
            shot: Default::default(),
            seen: String::new(),
        }
    }
}
/// The shared texts call the computer a PC.
fn mac_words(text: &str) -> String {
    [
        ("Mezi PC", "Mezi Macem"),
        ("mezi PC", "mezi Macem"),
        ("Zvuk PC", "Zvuk Macu"),
        ("z PC", "z Macu"),
        ("do PC", "do Macu"),
        ("k PC", "k Macu"),
        ("na PC", "na Macu"),
        ("v počítači", "v Macu"),
        ("do počítače", "do Macu"),
        ("Z počítače", "Z Macu"),
        ("PC", "Mac"),
        (" windows ", " mac "),
        (" winfr ", " photorec "),
        (" nvidia ", " "),
    ]
    .iter()
    .fold(text.to_owned(), |text, (pc, mac)| text.replace(pc, mac))
}
#[test]
fn shared_texts_are_for_a_mac() {
    for text in [include_str!("../../ui/en.json"), include_str!("../../ui/cs.json"), include_str!("../../ui/phone.html")] {
        let text = mac_words(text);
        for word in ["PC", "Windows", " windows ", "počítač"] {
            assert!(!text.contains(word), "{word}");
        }
    }
    assert!(catalog(false).iter().any(|item| item["sub"] == "Mezi Macem a mobilem přes QR"));
}
fn catalog(en: bool) -> Vec<V> {
    serde_json::from_str::<Vec<V>>(&mac_words(if en {
        include_str!("../../ui/en.json")
    } else {
        include_str!("../../ui/cs.json")
    }))
    .unwrap()
    .into_iter()
    .filter(|item| item["disabled"] != true)
    .collect()
}
struct App {
    a: AppHandle,
    rx: mpsc::Receiver<Event>,
    tray: Option<tray_icon::TrayIcon>,
    p: Prefs,
    last: Prefs,
    page: String,
    selected: usize,
    search: String,
    searching: bool,
    /// The search that led to the open tool. Leaving the tool shows it again.
    found: String,
    /// Favorites were the last list on screen, so tools close back to them.
    from_favorites: bool,
    items: Vec<V>,
    icons: HashMap<String, TextureHandle>,
    deps: std::collections::BTreeMap<&'static str, Vec<&'static str>>,
    notice: String,
    tool: tools::Form,
    tabs: tabs::Tabs,
    rescue: rescue::Files,
    limiter: limiter::Panel,
    netcheck: quant::netcheck::Test,
    busy: bool,
    cancel: Arc<AtomicBool>,
    paths: Vec<PathBuf>,
    record: record::Panel,
    preview: Option<media::Preview>,
    lib: Vec<engine::Entry>,
    delete: Option<usize>,
    files: media::FileUI,
    auto: bool,
    updates: updates::Panel,
    guide: welcome::Guide,
    hello: bool,
    first: bool,
    sync_visible: bool,
    clocks: [tools::Clock; 2],
    display: display::Panel,
    click_session: clicker::Session,
    mixer: mixer::Panel,
    phone: phone::Panel,
    suite: suite::Panel,
    vision: vision::Panel,
    storage: storage::Panel,
    indicators: Arc<Mutex<overlay::Badge>>,
    voice: voice::Panel,
    narration: narration::Panel,
    connect: connect::Panel,
    sorter: sorter::Panel,
    share: share::Panel,
    shot: shot::Panel,
    /// Switch between the two layouts after this frame.
    flip: bool,
    symbols: symbols::Panel,
    cover: cover::Panel,
    /// Mode and scale of the size limits that macOS currently enforces.
    limits: Option<(bool, bool, f32)>,
}
impl App {
    fn new(cc: &eframe::CreationContext, p: Prefs) -> Self {
        let hwnd = match cc.window_handle().unwrap().as_raw() {
            RawWindowHandle::AppKit(h) => unsafe { mac::window_of(h.ns_view.as_ptr()) },
            _ => unreachable!(),
        };
        let (tx, rx) = mpsc::channel();
        resize::attach(hwnd, &cc.egui_ctx);
        let a = AppHandle {
            ctx: cc.egui_ctx.clone(),
            hwnd,
            tx,
            hub: Default::default(),
            folder: Arc::new(Mutex::new(p.folder.clone())),
            quit: Default::default(),
            intent: Arc::new(Mutex::new(read("intent"))),
        };
        let icons = if autostart_launch() {
            HashMap::new()
        } else {
            layout::theme(&a.ctx)
        };
        look::apply(&a.ctx, &p.look, hwnd);
        let h = a.clone();
        mac::on_open(move || h.visible(true));
        bar::configure(&p);
        let tray = tray(&a, p.en).ok();
        let h = a.clone();
        GlobalHotKeyEvent::set_event_handler(Some(move |ev| capture::shortcut(&h, ev)));
        let folder = p.folder.clone();
        std::thread::spawn(move || engine::tidy(&folder));
        let mut app = Self {
            items: catalog(p.en),
            last: p.clone(),
            p,
            rx,
            a,
            tray,
            icons,
            selected: 0,
            page: String::new(),
            search: String::new(),
            searching: false,
            found: String::new(),
            from_favorites: false,
            notice: String::new(),
            tool: Default::default(),
            tabs: Default::default(),
            rescue: Default::default(),
            limiter: Default::default(),
            netcheck: Default::default(),
            busy: false,
            cancel: Default::default(),
            paths: vec![],
            preview: None,
            lib: vec![],
            delete: None,
            files: Default::default(),
            updates: Default::default(),
            guide: Default::default(),
            hello: false,
            auto: claim_autostart(),
            record: Default::default(),
            deps: engine::dependencies(),
            first: true,
            sync_visible: autostart_launch(),
            clocks: Default::default(),
            display: Default::default(),
            click_session: Default::default(),
            mixer: Default::default(),
            phone: Default::default(),
            suite: Default::default(),
            vision: Default::default(),
            storage: Default::default(),
            indicators: Default::default(),
            voice: Default::default(),
            narration: Default::default(),
            connect: Default::default(),
            sorter: Default::default(),
            share: Default::default(),
            shot: Default::default(),
            flip: false,
            symbols: Default::default(),
            cover: Default::default(),
            limits: None,
        };
        app.page = "tools".into();
        if app.p.look.start != "tools" && ["favorites", "library", "clipping", "capture"].contains(&app.p.look.start.as_str()) {
            let start = app.p.look.start.clone();
            app.go(&start);
        }
        app.a.hub.set_mic_extra(&app.p.mic_extra);
        // Discord and games keep their choice only while the device is there.
        if app.p.microphone {
            std::thread::spawn(mac::microphone::open);
        }
        app.suite.init(&app.p.suite);
        app.suite.sync(&app.a, &mut app.p, String::new(), None);
        app.setup();
        display::start(&app.p.display);
        if touring(&app.p) {
            app.guide.start();
            app.guide.step = app.p.tour.min(4);
        }
        app.hello = hello_launch(&app.p) && !app.guide.open;
        let version = env!("CARGO_PKG_VERSION");
        if app.p.toured && !app.guide.open && app.p.seen != version {
            app.updates.updated = true;
        }
        app.p.seen = version.into();
        app.configure_indicators();
        overlay::watch(app.a.clone(), app.indicators.clone());
        if app.tray.is_none() {
            app.notice = layout::tr(
                app.p.en,
                "Ikona v liště není dostupná. Křížek aplikaci ukončí.",
                "Tray unavailable. Closing the window quits the app.",
            )
            .into()
        }
        if autostart_launch() && !app.notice.is_empty() {
            app.a.visible(true)
        }
        app
    }
    fn events(&mut self) {
        while let Ok((id, v)) = self.rx.try_recv() {
            match id {
                "mode" if self.preview.is_none() => self.toggle(),
                "open" if self.preview.is_none() && !self.guide.open => {
                    let id = v.as_str().unwrap_or_default();
                    match self.items.iter().position(|t| t["id"] == id) {
                        Some(i) if self.page != "tool" || self.selected != i => {
                            self.go("tools");
                            self.open_tool(i)
                        }
                        Some(_) => {}
                        None => self.go(id),
                    }
                }
                "suite" => self.suite_event(v.as_str().unwrap_or_default()),
                "suite-error" => self.notice = v.as_str().unwrap_or_default().into(),
                "shot" => self.shot_event(v),
                "deck-pulse" => self.suite.snapshot(),
                "click-point" => self.p.plan.points.push(clicker::Point {
                    x: v[0].as_i64().unwrap() as _,
                    y: v[1].as_i64().unwrap() as _,
                    delay: self.p.plan.interval,
                    button: None,
                }),
                "click-count" => self.click_session.countdown = v.as_u64().unwrap_or(0),
                "click-progress" => self.click_session.done = v.as_u64().unwrap_or(0),
                "click-end" => {
                    let s = &mut self.click_session;
                    let en = self.p.en;
                    s.status = if s.picking {
                        format!(
                            "{} · {}/100",
                            layout::tr(en, "Výběr dokončen", "Selection finished"),
                            self.p.plan.points.len()
                        )
                    } else {
                        format!(
                            "{} · {}",
                            layout::tr(en, "Hotové kroky", "Steps completed"),
                            s.done
                        )
                    };
                    s.running = false;
                    s.picking = false;
                    s.countdown = 0;
                    if let Some(msg) = v.as_str().filter(|s| !s.is_empty()) {
                        self.notice = record::message(en, msg);
                    }
                }
                "capture-warning" => {
                    self.notice = record::message(self.p.en, v.as_str().unwrap_or(""))
                }
                "capture-saved" => {
                    if self.delete.is_none()
                        && self.files.rename.is_none()
                        && self.notice.is_empty()
                    {
                        self.success(layout::tr(
                            self.p.en,
                            "Uloženo do knihovny",
                            "Saved to library",
                        ));
                    }
                    self.files.dirty = true;
                }
                "trash-done" => {
                    self.files.pending = false;
                    self.files.dirty = true;
                    let (total, failed, msg): (usize, usize, String) =
                        serde_json::from_value(v).unwrap_or_default();
                    self.trashed(total, failed, &msg)
                }
                "result" => {
                    let paths: Vec<PathBuf> = serde_json::from_value(v[1].clone()).unwrap_or_default();
                    let notice = record::message(self.p.en, v[2].as_str().unwrap_or(""));
                    self.files.dirty = true;
                    if v[0] != self.tabs.current() {
                        self.tabs.finish(v[0].as_u64().unwrap_or(0), paths, notice);
                        continue;
                    }
                    self.busy = false;
                    self.paths = paths;
                    self.notice = notice;
                    if self.notice.is_empty() && !self.paths.is_empty() {
                        self.success(layout::tr(self.p.en, "Hotovo", "Done"))
                    }
                    if self.p.reveal_result
                        && let Some(file) = self.paths.last()
                        && let Err(e) = system::explore(file, true)
                    {
                        self.notice = record::message(self.p.en, &e);
                    }
                }
                "sources" => self.record.sources = serde_json::from_value(v).ok(),
                "bind-side" => self.side(v),
                _ => {}
            }
        }
    }
    fn configure_indicators(&self) {
        *self.indicators.lock().unwrap() = (
            self.p.show_record,
            self.p.show_clips,
            self.p.en,
            self.p.record.monitor,
            self.p.look.corner,
            self.p.look.badge_alpha(),
        );
        shot::configure(&self.p.shot, self.p.record.sounds);
        bar::configure(&self.p);
    }
    fn persist(&mut self) {
        // The size changes with every step of a drag. Save it once, at the end.
        if resize::ACTIVE.load(SeqCst) && !self.a.quit.load(SeqCst) {
            return;
        }
        self.suite.persist_paths(&mut self.p.suite);
        self.p.microphone |= mac::microphone::pid() != 0;
        if self.p != self.last {
            self.configure_indicators();
            if self.p.en != self.last.en
                && let Some(tray) = &self.tray
                && let Ok(menu) = tray_menu(self.p.en)
            {
                tray.set_menu(Some(Box::new(menu)));
            }
            match write("preferences", &self.p) {
                Ok(_) => self.last = self.p.clone(),
                Err(e) => self.notice = e,
            }
        }
    }
}
impl eframe::App for App {
    fn clear_color(&self, _: &eframe::egui::Visuals) -> [f32; 4] {
        if layout::glass() { [0.; 4] } else { layout::BG.to_normalized_gamma_f32() }
    }
    /// egui reads this only once on macOS, at the start.
    fn raw_input_hook(&mut self, _: &Context, input: &mut eframe::egui::RawInput) {
        if let Some(v) = input.viewports.get_mut(&eframe::egui::ViewportId::ROOT) {
            v.maximized = Some(mac::window_maximized(self.a.hwnd));
        }
    }
    fn update(&mut self, ctx: &Context, _: &mut eframe::Frame) {
        eframe::SMOOTH.store(false, SeqCst);
        engine::EN.store(self.p.en, SeqCst);
        self.events();
        self.share.poll(ctx);
        self.sorter.poll(ctx);
        self.storage.poll(self.p.en);
        self.phone.expire(self.p.en);
        if !self.connect.active() && self.suite.portal.sharing() {
            self.suite.portal.stop();
        }
        let activity = if self.suite.portal.sharing() {
            self.suite.portal.activity(self.p.en)
        } else if self.phone.sharing() {
            self.phone.activity(self.p.en)
        } else if self.busy || self.tabs.busy() || self.suite.working() {
            layout::tr(self.p.en, "Zpracovávám…", "Processing…").into()
        } else {
            String::new()
        };
        let progress = self
            .suite
            .portal
            .progress()
            .or_else(|| self.phone.progress());
        self.suite.sync(&self.a, &mut self.p, activity, progress);
        self.mixer
            .receive(&mut self.p.mic_trim, &mut self.p.mic_extra, &self.a.hub);
        if ctx.input(|i| i.viewport().close_requested()) {
            self.limiter.leave();
            self.netcheck.stop();
            self.phone.stop();
            self.voice.stop();
            self.connect.stop();
            self.vision.pause();
            self.mixer.stop_listening();
            self.close_preview();
            self.cancel_bind();
            if self.p.background && self.tray.is_some() && !self.a.quit.load(SeqCst) {
                ctx.send_viewport_cmd(ViewportCommand::CancelClose);
                self.a.visible(false)
            } else {
                return;
            }
        }
        if (!self.first || autostart_launch())
            && !self.a.quit.load(SeqCst)
            && mac::window_state(self.a.hwnd) != mac::WindowState::Visible
        {
            self.first = false;
            self.mixer.stop_listening();
            if self.phone.sharing() {
                if mac::window_state(self.a.hwnd) == mac::WindowState::Hidden {
                    self.phone.stop();
                } else {
                    self.phone.leave();
                }
            }
            capture::typing(false);
            self.narration.idle();
            self.persist();
            return;
        }
        if self.icons.is_empty() {
            self.icons = layout::theme(ctx);
            look::apply(ctx, &self.p.look, self.a.hwnd);
            ctx.request_repaint();
            return;
        }
        // A second launch may have shown the window outside winit.
        if self.sync_visible && !self.a.quit.load(SeqCst) {
            self.sync_visible = false;
            ctx.send_viewport_cmd(ViewportCommand::Visible(true));
        }
        self.draw(ctx);
        if !self.guide.open && !self.hello {
            let capture = self.a.hub.view();
            let busy = self.busy
                || self.tabs.busy()
                || capture.recording
                || capture.saving > 0
                || self.share.active()
                || self.phone.sharing()
                || self.suite.working()
                || self.storage.scanning()
                || self.storage.recycling()
                || self.connect.active()
                || self.narration.recording()
                || self.sorter.working();
            self.updates
                .tick(ctx, self.p.en, self.p.check_updates, busy);
            if self.updates.installing {
                self.a.quit.store(true, SeqCst);
                ctx.send_viewport_cmd(ViewportCommand::Close);
            }
        }
        capture::typing(ctx.wants_keyboard_input() && ctx.input(|i| i.focused));
        self.narration.idle();
        self.persist();
        self.first = false;
    }
    fn on_exit(&mut self, _: Option<&eframe::glow::Context>) {
        self.voice.stop();
        self.narration.stop();
        self.connect.stop();
        self.phone.stop();
        self.mixer.stop_listening();
        self.a.quit.store(true, SeqCst);
        clicker::click_stop();
        cover::hide();
        self.cancel.store(true, SeqCst);
        self.tabs.cancel();
        capture::shutdown(&self.a.hub);
        let _ = Keys.unregister_all();
        self.persist()
    }
}
fn autostart_launch() -> bool {
    std::env::args_os().any(|a| a == "--autostart")
}
// macOS starts QUANT with a visible welcome window unless it was turned off.
fn hello_launch(p: &Prefs) -> bool {
    autostart_launch() && p.greeting && !std::env::args_os().any(|a| a == "--updated")
}
// An older copy, such as a build folder, may own the login item. The installed
// QUANT takes it over so macOS starts the current version.
fn claim_autostart() -> bool {
    let Some(command) = system::autostart("QUANT") else {
        return false;
    };
    let Ok(exe) = std::env::current_exe() else {
        return true;
    };
    let own = exe.to_string_lossy();
    if exe.starts_with("/Applications") && !command.contains(&*own) {
        let _ = system::set_autostart("QUANT", Some(&format!(r#""{own}" --autostart"#)));
    }
    true
}
// A non-interactive package check for copied releases. Run before the
// single-instance check and preference loading, without starting capture.
fn check_bundle() -> bool {
    let tools = engine::tools();
    if !tools.is_dir()
        || catalog(true).len() != catalog(false).len()
    {
        return false;
    }
    for (name, args) in [
        ("ffmpeg", &["-version"][..]),
        ("ffprobe", &["-version"][..]),
        ("node", &["--version"][..]),
        ("yt-dlp", &["--ignore-config", "--version"][..]),
    ] {
        let mut cmd = engine::hidden(std::process::Command::new(tools.join(name)));
        if !cmd
            .args(args)
            .output()
            .is_ok_and(|out| out.status.success())
        {
            return false;
        }
    }
    let Ok(library) = mac::c_path(&tools.join("libonnxruntime.dylib")) else {
        return false;
    };
    unsafe {
        let lib = libc::dlopen(library.as_ptr(), libc::RTLD_NOW);
        if lib.is_null() {
            return false;
        }
        libc::dlclose(lib);
    }
    true
}
/// The guide was not finished, or macOS restarted QUANT in the middle of it.
fn touring(p: &Prefs) -> bool {
    !p.toured || p.tour > 0
}
/// Only one QUANT runs for a user. The lock ends with the process and holds its id.
fn single() -> Option<fs::File> {
    use std::io::{Seek, Write};
    fs::create_dir_all(dir()).ok()?;
    let mut file = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(dir().join("running"))
        .ok()?;
    if file.try_lock().is_err() {
        // The installer starts the new version with --updated. A copy that still
        // runs from before the update is closed, so the new one opens.
        if !std::env::args_os().any(|a| a == "--updated") {
            return None;
        }
        let pid: u32 = std::io::read_to_string(&file).ok()?.trim().parse().ok()?;
        if !mac::exe(pid).is_some_and(|p| p.file_name() == Some("QUANT".as_ref())) {
            return None;
        }
        unsafe { libc::kill(pid as _, libc::SIGKILL) };
        let ended = (0..100).any(|_| {
            std::thread::sleep(Duration::from_millis(50));
            file.try_lock().is_ok()
        });
        if !ended {
            return None;
        }
    }
    file.set_len(0).ok()?;
    file.rewind().ok()?;
    write!(file, "{}", std::process::id()).ok()?;
    Some(file)
}
pub fn main() -> eframe::Result {
    if std::env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new(firewall::ARGUMENT)) {
        std::process::exit(firewall::allow());
    }
    if std::env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new(mac::microphone::ARGUMENT)) {
        std::process::exit(mac::microphone::serve());
    }
    if std::env::args_os().any(|a| a == "--check-package") {
        std::process::exit(if check_bundle() { 0 } else { 2 });
    }
    let title = "QUANT";
    let Some(_lock) = single() else {
        if !autostart_launch() {
            mac::ask_open();
        }
        return Ok(());
    };
    updates::clear_staged();
    let mut p: Prefs = read("preferences");
    if !dir().join("preferences.json").exists() || std::env::args_os().any(|a| a == "--first-run") {
        p.toured = false;
    }
    let (min, max) = resize::limits(p.compact, p.free_size);
    let hidden = autostart_launch() && !hello_launch(&p);
    let mut viewport = ViewportBuilder::default()
        .with_title(title)
        .with_visible(!hidden)
        .with_icon(logo())
        .with_transparent(true)
        .with_decorations(false)
        .with_resizable(true)
        .with_maximize_button(!p.compact || p.free_size)
        .with_min_inner_size(min)
        .with_inner_size(if touring(&p) {
            welcome::SIZE
        } else {
            resize::fit(p.compact, p.free_size, if p.compact { p.compact_size } else { p.size })
        });
    if p.compact && !p.free_size && !touring(&p) {
        viewport = viewport.with_max_inner_size(max);
    }
    if p.pinned {
        viewport = viewport.with_always_on_top()
    }
    if let Some(pos) = p.positions[p.compact as usize] {
        let displays = monitors();
        if displays.iter().any(|d| {
            pos[0] + 120.0 > d.left as f32
                && pos[0] < d.right as f32 - 36.0
                && pos[1] >= d.top as f32 - 8.0
                && pos[1] < d.bottom as f32 - 36.0
        }) {
            viewport = viewport.with_position(pos)
        }
    }
    eframe::run_native(
        title,
        eframe::NativeOptions {
            viewport,
            multisampling: 0,
            event_loop_builder: Some(Box::new(move |builder| {
                use winit::platform::macos::{ActivationPolicy, EventLoopBuilderExtMacOS};
                // A hidden start at login shows only the menu bar icon and leaves the
                // focus where it is. So does a check with QUANT_QUIET.
                if hidden || std::env::var_os("QUANT_QUIET").is_some() {
                    builder.with_activation_policy(ActivationPolicy::Accessory);
                    builder.with_activate_ignoring_other_apps(false);
                }
            })),
            ..Default::default()
        },
        Box::new(move |cc| Ok(Box::new(App::new(cc, p)))),
    )
}

#[cfg(test)]
#[path = "../headless.rs"]
mod headless;
