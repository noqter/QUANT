#[path = "native/mod.rs"]
mod native;
use super::AppHandle;
use super::cues::{self, Cue};
use eframe::egui::Key;
use global_hotkey::{HotKeyState as ShortcutState, hotkey::{HotKey as Shortcut, Modifiers}};
use quant::engine::{Result, err};
use quant::mac::{self, Input, Permission};
use serde::{Deserialize, Serialize};
use std::{
    collections::VecDeque,
    fs,
    io::{self, Write},
    path::{Path, PathBuf},
    sync::OnceLock,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
#[serde(default, rename_all = "camelCase")]
pub struct Options {
    pub native_replay: bool,
    pub eco_replay: bool,
    /// Clip frame rate while no game or fullscreen app is in front. 0 = same.
    pub idle_fps: u32,
    /// Adds the name of the app in front to clip and recording file names.
    pub name_app: bool,
    pub cue_volume: u8,
    pub fullscreen_only: bool,
    pub games_only: bool,
    pub limit_minutes: u32,
    pub fps: u32,
    pub height: u32,
    pub bitrate: u32,
    pub encoder: String,
    pub preset: String,
    // Instant replay has its own quality. The fields above are for recordings.
    pub clip_fps: u32,
    pub clip_height: u32,
    pub clip_bitrate: u32,
    pub clip_preset: String,
    /// Recordings in 4:4:4: colour for every pixel, like the screen. Needs the HEVC 4:4:4 encoder of the Mac.
    pub full_color: bool,
    pub constant_fps: bool,
    pub exclude_quant: bool,
    pub format: String,
    pub monitor: u32,
    pub window: usize,
    /// Capture the window that is in front at the start.
    pub focused: bool,
    pub cursor: bool,
    pub seconds: usize,
    pub memory: usize,
    pub system: bool,
    pub mic: bool,
    pub output_device: String,
    pub mic_device: String,
    pub system_volume: u16,
    pub mic_volume: u16,
    pub audio_rate: u16,
    pub hide: bool,
    pub sounds: bool,
    // Recording, replay, save clip, open QUANT, screenshot. Older settings have fewer.
    #[serde(deserialize_with = "saved_keys")]
    pub keys: [String; KEYS],
}
pub const KEYS: usize = 5;
fn saved_keys<'de, D: serde::Deserializer<'de>>(
    d: D,
) -> std::result::Result<[String; KEYS], D::Error> {
    let mut keys = Options::default().keys;
    for (key, saved) in keys.iter_mut().zip(Vec::<String>::deserialize(d)?) {
        *key = saved;
    }
    Ok(keys)
}
impl Default for Options {
    fn default() -> Self {
        Self {
            native_replay: true,
            eco_replay: true,
            idle_fps: 0,
            name_app: false,
            cue_volume: 100,
            fullscreen_only: false,
            games_only: false,
            limit_minutes: 0,
            fps: 60,
            height: 0,
            bitrate: 16,
            encoder: "auto".into(),
            preset: "balanced".into(),
            clip_fps: 60,
            clip_height: 1080,
            clip_bitrate: 12,
            clip_preset: "balanced".into(),
            full_color: false,
            constant_fps: false,
            exclude_quant: true,
            format: "mp4".into(),
            monitor: 0,
            window: 0,
            focused: false,
            cursor: true,
            seconds: 30,
            memory: 256,
            system: true,
            mic: false,
            output_device: String::new(),
            mic_device: String::new(),
            system_volume: 100,
            mic_volume: 90,
            audio_rate: 192,
            hide: false,
            sounds: true,
            keys: [
                // Letters, as function keys need fn on a MacBook.
                "Ctrl+Alt+R".into(),
                "Ctrl+Alt+P".into(),
                "Ctrl+Alt+S".into(),
                String::new(),
                String::new(),
            ],
        }
    }
}
impl Options {
    // RGB conversion can occupy the 3D engine even when NVENC has headroom.
    // Keep it an explicit opt-in with Detailed, including on upgrade.
    pub fn normalize_color(&mut self) {
        if self.preset != "quality" {
            self.full_color = false;
        }
    }

    fn validate(&self) -> Result<()> {
        if self.limit_minutes > 720
            || !(10..=240).contains(&self.fps)
            || !(10..=240).contains(&self.clip_fps)
            || !(self.idle_fps == 0 || (5..=240).contains(&self.idle_fps))
            || self.cue_volume > 100
            || ![0, 360, 480, 720, 900, 1080, 1440, 2160].contains(&self.height)
            || ![0, 360, 480, 720, 900, 1080, 1440, 2160].contains(&self.clip_height)
            || !(1..=150).contains(&self.bitrate)
            || !(1..=150).contains(&self.clip_bitrate)
            || !["fast", "balanced", "quality"].contains(&self.clip_preset.as_str())
            || !["auto", "nvenc", "hevc", "amf", "qsv", "cpu"].contains(&self.encoder.as_str())
            || !["fast", "balanced", "quality"].contains(&self.preset.as_str())
            || !["mp4", "mkv"].contains(&self.format.as_str())
            || self.monitor > 15
            || !(5..=600).contains(&self.seconds)
            || !(64..=4096).contains(&self.memory)
            || self.system_volume > 200
            || self.mic_volume > 200
            || ![96, 128, 160, 192, 256, 320].contains(&self.audio_rate)
        {
            return Err("invalid".into());
        }
        Ok(())
    }
}
#[derive(Default, Clone)]
pub struct Hub(Arc<Mutex<Inner>>);
#[derive(Default)]
struct Inner {
    hwnd: isize,
    updates: Option<(mpsc::Sender<super::Event>, eframe::egui::Context)>,
    revision: u64,
    active_revision: u64,
    cfg: Options,
    mic_extra: std::collections::HashMap<String, f32>,
    folder: PathBuf,
    running: bool,
    replay: bool,
    recording: bool,
    pending_start: bool,
    native_buffer: Option<(usize, usize)>,
    // Nothing worth the full clip frame rate is in front.
    calm: bool,
    // The encoder runs below the recording quality (replay or eco settings).
    reduced: bool,
    stopping: bool,
    ready: bool,
    recovering: bool,
    sleeping: bool,
    clip: bool,
    saving: usize,
    saved: Option<PathBuf>,
    error: String,
    deadline: Option<Instant>,
    since: Option<Instant>,
    keys: Vec<(u32, usize)>,
    owner_pid: u32,
    frames: u64,
}
#[derive(Clone, Serialize)]
pub struct View {
    pub running: bool,
    pub replay: bool,
    pub recording: bool,
    pub ready: bool,
    pub recovering: bool,
    pub sleeping: bool,
    pub stopping: bool,
    pub native: bool,
    pub buffered: usize,
    pub ram: usize,
    pub saving: usize,

    pub error: String,
    pub elapsed: u64,
}
impl Hub {
    #[cfg(test)]
    pub(crate) fn recording_for_preview(&self) {
        self.ready_for_preview();
        self.0.lock().unwrap().recording = true;
    }
    #[cfg(test)]
    pub(crate) fn ready_for_preview(&self) {
        let mut s = self.0.lock().unwrap();
        s.running = true;
        s.ready = true;
        s.replay = true;
        s.native_buffer = Some((30, 0));
    }
    pub fn set_mic_extra(&self, levels: &std::collections::HashMap<String, f32>) {
        self.0.lock().unwrap().mic_extra.clone_from(levels);
    }
    pub fn mic_gain(&self, gain: u16) {
        self.0.lock().unwrap().cfg.mic_volume = gain.min(200);
    }
    pub fn clip_length(&self, seconds: usize) {
        self.0.lock().unwrap().cfg.seconds = seconds.clamp(5, 600);
    }
    pub fn change_folder(&self, folder: &Path) -> Result<()> {
        let mut s = self.0.lock().unwrap();
        if s.recording || s.stopping || s.clip || s.saving != 0 {
            return Err("running".into());
        }
        s.folder = folder.to_owned();
        Ok(())
    }
    #[cfg(test)]
    pub fn active(&self) -> bool {
        let s = self.0.lock().unwrap();
        s.running || s.saving != 0
    }
    pub fn view(&self) -> View {
        let s = self.0.lock().unwrap();
        View {
            running: s.running,
            replay: s.replay,
            recording: s.recording,
            ready: s.ready && (!s.replay || s.native_buffer.is_some_and(|(secs, _)| secs > 0)),
            recovering: s.recovering,
            sleeping: s.sleeping,
            stopping: s.stopping,
            native: s.native_buffer.is_some(),
            buffered: s.native_buffer.map_or(0, |v| v.0),
            ram: s.native_buffer.map_or(0, |v| v.1).div_ceil(1024 * 1024),
            saving: s.saving + usize::from(s.clip),

            error: s.error.clone(),
            elapsed: s.since.map_or(0, |t| t.elapsed().as_secs()),
        }
    }
    fn fail(&self, msg: String) {
        let mut s = self.0.lock().unwrap();
        s.error = msg;
        s.stopping = true;
    }
    fn switch(&self, action: &str, folder: PathBuf) -> Result<bool> {
        let mut s = self.0.lock().unwrap();
        if s.stopping {
            return Err("stopping".into());
        }
        if action == "record" && s.running && !s.sleeping && s.active_revision != s.revision {
            return Err("warming".into());
        }
        if action == "clip" {
            if s.sleeping {
                return Err("asleep".into());
            }
            if !s.replay {
                return Err("replayOff".into());
            }
            if s.active_revision != s.revision {
                return Err("warming".into());
            }
            if s.native_buffer.is_none_or(|v| v.0 == 0) {
                return Err("warming".into());
            }
            if s.clip || s.saving > 0 {
                return Err("saving".into());
            }
            s.error.clear();
            s.clip = true;
            return Ok(false);
        }
        if action != "record" && action != "replay" {
            return Err("invalid".into());
        }
        let start = !s.running;
        if start {
            s.cfg.validate()?;
            if s.cfg.focused {
                s.cfg.window = front_window().ok_or("noWindow")?;
                s.owner_pid = owner(s.cfg.window);
            }
            if s.cfg.window != 0 && (owner(s.cfg.window) == 0 || owner(s.cfg.window) != s.owner_pid)
            {
                return Err("windowGone".into());
            }
            fs::create_dir_all(&folder).map_err(err)?;
            s.folder = folder;
            s.frames = 0;
            s.ready = false;
            s.running = true;
        }
        s.error.clear();
        if action == "record" {
            s.recording = !s.recording;
            s.deadline = (s.recording && s.cfg.limit_minutes > 0)
                .then(|| Instant::now() + Duration::from_secs(s.cfg.limit_minutes as u64 * 60));
            s.pending_start = s.recording && (!s.ready || s.reduced);
            if s.recording {
                s.since = Some(Instant::now())
            }
        } else {
            s.replay = !s.replay;
        }
        if !s.replay && !s.recording {
            s.stopping = true;
        }
        Ok(start)
    }
    fn expire(&self, now: Instant) -> bool {
        let mut s = self.0.lock().unwrap();
        if s.stopping || !s.recording || !s.deadline.is_some_and(|end| now >= end) {
            return false;
        }
        s.recording = false;
        s.pending_start = false;
        s.deadline = None;
        s.stopping = !s.replay;
        if s.cfg.sounds {
            cues::play(Cue::Stop);
        }
        true
    }
    fn finish(&self) {
        let mut s = self.0.lock().unwrap();
        s.running = false;
        s.native_buffer = None;
        s.sleeping = false;
        s.reduced = false;
        s.pending_start = false;
        s.recovering = false;
        s.replay = false;
        s.recording = false;
        s.stopping = false;
        s.ready = false;
        s.clip = false;
        s.since = None;
    }
}
pub(super) fn stamp() -> String {
    let t = unsafe {
        let mut t: libc::tm = std::mem::zeroed();
        libc::localtime_r(&libc::time(std::ptr::null_mut()), &mut t);
        t
    };
    format!(
        "{:04}-{:02}-{:02} {:02}-{:02}-{:02}",
        t.tm_year + 1900, t.tm_mon + 1, t.tm_mday, t.tm_hour, t.tm_min, t.tm_sec
    )
}
// The manual recording uses the recording settings, replay uses the clip
// settings. Never run two encoders: switching restarts the one encoder.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Profile {
    Idle,
    Eco,
    Normal,
    Record,
}
fn profile(cfg: &Options, recording: bool, fullscreen: bool, game: bool) -> Profile {
    if recording {
        Profile::Record
    } else if (cfg.fullscreen_only && !fullscreen) || (cfg.games_only && !game) {
        Profile::Idle
    } else if cfg.eco_replay {
        Profile::Eco
    } else {
        Profile::Normal
    }
}
fn effective(mut cfg: Options, mode: Profile) -> Options {
    if mode == Profile::Record {
        cfg.normalize_color();
    } else {
        cfg.fps = cfg.clip_fps;
        cfg.height = cfg.clip_height;
        cfg.bitrate = cfg.clip_bitrate;
        cfg.preset.clone_from(&cfg.clip_preset);
        cfg.full_color = false;
    }
    if mode == Profile::Eco {
        cfg.fps = cfg.fps.min(15);
        cfg.bitrate = cfg.bitrate.min(5);
        cfg.preset = "fast".into();
    }
    cfg
}
// Compare the active encoder with the latest settings when switching modes.
// A sleeping replay must release the encoder even at identical quality.
fn change_profile(active: &Options, current: &Options, next: Profile) -> bool {
    if next == Profile::Idle {
        return true;
    }
    let next = effective(current.clone(), next);
    active.fps != next.fps
        || active.height != next.height
        || active.bitrate != next.bitrate
        || active.preset != next.preset
        || active.full_color != next.full_color
}

// Scoped to the live monitor session. A window source already excludes QUANT.
// ScreenCaptureKit leaves it out of this capture only, so other apps still see QUANT.
struct ExcludedWindow {
    window: u32,
    hidden: bool,
}
impl ExcludedWindow {
    /// `window`: the CGWindowID of QUANT, 0 when there is none yet.
    fn apply(window: isize, cfg: &Options) -> Option<Self> {
        (cfg.window == 0 && cfg.exclude_quant).then_some(Self {
            window: window as u32,
            hidden: false,
        })
    }
    /// `recording`: the frames go into a file that the user keeps.
    fn follow(&mut self, recording: bool) -> Result<()> {
        if self.hidden == recording {
            return Ok(());
        }
        if recording && self.window == 0 {
            return Err("excludeFailed".into());
        }
        mac::capture::exclude(if recording { self.window } else { 0 });
        self.hidden = recording;
        Ok(())
    }
}
impl Drop for ExcludedWindow {
    fn drop(&mut self) {
        if self.hidden {
            mac::capture::exclude(0);
        }
    }
}

/// Native full screen: the window reaches all four edges of the display. Under a
/// camera notch it starts below the bar, which then is not on the screen.
fn covers(rect: [i32; 4], display: [i32; 4], menu_bar: bool) -> bool {
    let top = rect[1] - display[1];
    [0, 2, 3].iter().all(|&i| rect[i].abs_diff(display[i]) <= 2)
        && (top.unsigned_abs() <= 2 || (!menu_bar && (0..=40).contains(&top)))
}
fn edges(r: mac::RECT) -> [i32; 4] {
    [r.left, r.top, r.right, r.bottom]
}
fn foreground_fullscreen(window: usize, monitor: u32, _app: &AppHandle) -> bool {
    let windows = mac::windows();
    let Some(front) = windows.iter().find(|w| w.layer == 0 && w.alpha > 0.) else {
        return false;
    };
    if front.pid == std::process::id() || (window != 0 && front.id as usize != window) {
        return false;
    }
    let displays = super::monitors();
    let full = |d: &mac::RECT| {
        let menu_bar = windows.iter().any(|w| {
            w.layer == 24 && w.owner == "Window Server" && (w.rect.left, w.rect.top) == (d.left, d.top)
        });
        covers(edges(front.rect), edges(*d), menu_bar)
    };
    if window != 0 {
        displays.iter().any(full)
    } else {
        displays.get(monitor as usize).is_some_and(full)
    }
}
// Launchers, editors and tools that sit next to games or in a game library.
const NOT_GAMES: [&str; 7] = [
    "robloxstudio",
    "leagueclientux",
    "leagueclient",
    "riotclientservices",
    "steam_osx",
    "steam helper",
    "epicgameslauncher",
];
/// `path` and `names` are lowercase program paths.
fn game_path(path: &str, names: &std::collections::HashSet<String>) -> bool {
    let file = path.rsplit('/').next().unwrap_or(path);
    !NOT_GAMES.contains(&file)
        && (names.contains(path)
            || file == "robloxplayer"
            || [
                "/steamapps/common/",
                "/riot games/",
                "/epic games/",
                "/gog galaxy/games/",
            ]
            .iter()
            .any(|dir| path.contains(dir)))
}
pub(super) fn image(pid: u32) -> Option<String> {
    mac::exe(pid).map(|p| p.to_string_lossy().to_lowercase())
}
/// "Game " for the app in front, ready to go into a file name. Empty for the
/// desktop and for QUANT itself.
fn front_app() -> String {
    let pid = mac::front().map_or(0, |w| w.pid);
    if pid == 0 || pid == std::process::id() {
        return String::new();
    }
    mac::app_name(pid)
        .or_else(|| mac::exe(pid)?.file_name().map(|n| n.to_string_lossy().into_owned()))
        .map_or(String::new(), |name| app_label(&name.replace(['/', ':'], " ")))
}
fn app_label(path: &str) -> String {
    let file = path.rsplit('/').next().unwrap_or(path);
    let stem = file.rsplit_once('.').map_or(file, |(stem, _)| stem);
    if stem.eq_ignore_ascii_case("finder") {
        return String::new();
    }
    let stem = stem
        .trim_end_matches("-Mac-Shipping")
        .trim_end_matches("PlayerBeta");
    let mut name: String = stem.chars().take(40).collect();
    if let Some(first) = name.get(..1) {
        name = first.to_uppercase() + &name[1..];
    }
    let name = name.trim();
    if name.is_empty() {
        String::new()
    } else {
        format!("{name} ")
    }
}
/// A game is running while any visible window belongs to a process that the
/// system lists as a game or that is installed in a game library.
/// Switching away from the game keeps the replay.
#[derive(Default)]
struct Games {
    names: std::collections::HashSet<String>,
    loaded: Option<Instant>,
    seen: std::collections::HashMap<u32, bool>,
}
impl Games {
    fn load(&mut self) {
        if self
            .loaded
            .is_none_or(|t| t.elapsed() >= Duration::from_secs(60))
        {
            self.names = super::system::known_games()
                .into_iter()
                .collect();
            self.loaded = Some(Instant::now());
            self.seen.clear();
        }
    }
    /// The window in front belongs to a game.
    fn front(&mut self) -> bool {
        self.load();
        let pid = mac::front().map_or(0, |w| w.pid);
        let names = &self.names;
        pid != 0
            && *self
                .seen
                .entry(pid)
                .or_insert_with(|| image(pid).is_some_and(|p| game_path(&p, names)))
    }
    fn running(&mut self) -> bool {
        self.load();
        let pids: Vec<u32> = mac::windows().iter().map(|w| w.pid).collect();
        self.seen.retain(|pid, _| pids.contains(pid));
        let names = &self.names;
        pids.iter().any(|&pid| {
            *self
                .seen
                .entry(pid)
                .or_insert_with(|| image(pid).is_some_and(|p| game_path(&p, names)))
        })
    }
}
fn session(h: &Hub, app: &AppHandle) -> Result<()> {
    let mut last_fg = None;
    let mut last_check = None::<Instant>;
    let mut fullscreen = false;
    let mut calm = false;
    let mut games = Games::default();
    let mut last_game = None::<Instant>;
    let mut game = false;
    let mut desired = || {
        // The limit may be set while clips already run, so it is checked here.
        if h.expire(Instant::now()) {
            super::save_intent(app, "record", false);
            notify(app);
        }
        let (window, monitor, gate, game_gate, slow) = {
            let s = h.0.lock().unwrap();
            (
                s.cfg.window,
                s.cfg.monitor,
                s.cfg.fullscreen_only && !s.recording,
                s.cfg.games_only && !s.recording,
                s.cfg.idle_fps > 0 && !s.recording,
            )
        };
        if game_gate {
            if last_game.is_none_or(|t| t.elapsed() >= Duration::from_secs(2)) {
                game = games.running();
                last_game = Some(Instant::now());
            }
        } else {
            last_game = None;
        }
        if gate || slow {
            let fg = mac::front().map(|w| w.id);
            if fg != last_fg || last_check.is_none_or(|t| t.elapsed() >= Duration::from_millis(500))
            {
                fullscreen = foreground_fullscreen(window, monitor, app);
                calm = slow && !fullscreen && !games.front();
                last_check = Some(Instant::now());
                last_fg = fg;
            }
        } else {
            last_check = None;
            calm = false;
        }
        let mut s = h.0.lock().unwrap();
        s.calm = calm;
        profile(&s.cfg, s.recording, fullscreen, game)
    };
    cycle(h, &mut desired, || notify(app), 0)
}
/// `test` > 0 captures generated frames of that width with a generated tone.
fn cycle(
    h: &Hub,
    desired: &mut impl FnMut() -> Profile,
    notify_state: impl Fn(),
    test: u32,
) -> Result<()> {
    supervise(h, || {
        loop {
            let mode = desired();
            let (hwnd, cfg, revision) = {
                let mut s = h.0.lock().unwrap();
                if s.stopping {
                    return Ok(());
                }
                let changed = s.sleeping != (mode == Profile::Idle);
                s.sleeping = mode == Profile::Idle;
                if changed {
                    drop(s);
                    notify_state();
                    continue;
                }
                if s.sleeping {
                    drop(s);
                    thread::sleep(Duration::from_millis(250));
                    continue;
                }
                let cfg = effective(s.cfg.clone(), mode);
                s.reduced = cfg != effective(s.cfg.clone(), Profile::Record);
                s.frames = 0;
                s.ready = false;
                s.active_revision = s.revision;
                (s.hwnd, cfg, s.revision)
            };
            let mut excluded = ExcludedWindow::apply(hwnd, &cfg);
            let mut changing = false;
            let mut current = mode;
            // Equal settings keep the encoder and the clip history running.
            let mut change = || {
                if let Some(guard) = excluded.as_mut() {
                    // Other apps may capture the window while QUANT only buffers.
                    // The lock is released first, the UI thread may be waiting for it.
                    let recording = h.0.lock().unwrap().recording;
                    let _ = guard.follow(recording);
                }
                let next = desired();
                let s = h.0.lock().unwrap();
                changing = s.revision != revision
                    || (next != current && change_profile(&cfg, &s.cfg, next));
                current = next;
                changing
            };
            native::run(h, &cfg, test, &mut change)?;
            drop(change);
            drop(excluded);
            let mut s = h.0.lock().unwrap();
            if !changing || s.stopping {
                return Ok(());
            }
            // Timestamps and keyframe cadence restart with each encoder.
            s.clip = false;
            s.ready = false;
            s.reduced = false;
            if !s.recording {
                s.since = None;
            }
        }
    })
}

fn supervise(h: &Hub, mut attempt: impl FnMut() -> Result<()>) -> Result<()> {
    let mut delay = 200;
    loop {
        if h.0.lock().unwrap().stopping {
            return Ok(());
        }
        let Err(error) = attempt() else {
            return Ok(());
        };
        {
            let mut s = h.0.lock().unwrap();
            if s.stopping {
                return Ok(());
            }
            let msg = error.to_ascii_lowercase();
            let lost = matches!(msg.as_str(), "displaystalled" | "desktopdenied");
            let unavailable = s.recovering && msg.starts_with("encoder 0x887a");
            if s.cfg.window != 0 || !(lost || unavailable) {
                return Err(error);
            }
            // The new display may have a different size. The native loop
            // already saved a requested clip and closed the recording.
            s.clip = false;
            if s.frames > 0 {
                delay = 200;
            }
            s.frames = 0;
            s.ready = false;
            s.recovering = true;
            s.since = None;
            if let Some((_, ctx)) = &s.updates {
                ctx.request_repaint();
            }
        }
        for _ in 0..delay / 50 {
            thread::sleep(Duration::from_millis(50));
            if h.0.lock().unwrap().stopping {
                return Ok(());
            }
        }
        delay = (delay * 2).min(4000);
        let mut s = h.0.lock().unwrap();
        if s.recording {
            s.since = Some(Instant::now());
        }
    }
}
fn report_save(h: &Hub, result: &Result<PathBuf>) {
    let updates = h.0.lock().unwrap().updates.clone();
    if let Some((tx, ctx)) = updates {
        let _ = tx.send(match result {
            Ok(path) => ("capture-saved", serde_json::json!(path)),
            Err(msg) => ("capture-warning", serde_json::json!(msg)),
        });
        ctx.request_repaint();
    }
}
fn notify(app: &AppHandle) {
    app.ctx.request_repaint();
}
pub fn dispatch(app: &AppHandle, action: &str) -> Result<()> {
    let h = app.hub.clone();
    let start = h.switch(action, super::folder(app.clone())?)?;
    if matches!(action, "record" | "replay") {
        let v = h.view();
        super::save_intent(
            app,
            action,
            if action == "record" {
                v.recording
            } else {
                v.replay
            },
        );
    }
    notify(app);
    let hide = {
        let state = h.0.lock().unwrap();
        action == "record" && state.recording && state.cfg.hide
    };
    if hide {
        app.visible(false);
    }
    let signal = {
        let state = h.0.lock().unwrap();
        match action {
            _ if !state.cfg.sounds || state.pending_start => None,
            "record" => Some(if state.recording {
                Cue::Start
            } else {
                Cue::Stop
            }),
            _ => None,
        }
    };
    if let Some(cue) = signal {
        cues::play(cue)
    }
    if start {
        let a = app.clone();
        thread::spawn(move || {
            if let Err(e) = session(&h, &a) {
                h.fail(e);
            }
            h.finish();
            notify(&a);
            let error = h.view().error;
            if !error.is_empty() && !a.quit.load(Ordering::SeqCst) {
                let _ = a.emit("capture-warning", error);
                a.visible(true)
            }
        });
    }
    Ok(())
}
pub fn shutdown(h: &Hub) {
    {
        let mut s = h.0.lock().unwrap();
        if s.running {
            s.stopping = true;
        }
    }
    for _ in 0..200 {
        let s = h.view();
        if !s.running && s.saving == 0 {
            return;
        }
        thread::sleep(Duration::from_millis(50));
    }
}
pub fn shortcut(app: &AppHandle, event: global_hotkey::GlobalHotKeyEvent) {
    if event.state != ShortcutState::Pressed || PAUSED.load(Ordering::Relaxed) {
        return;
    }
    let h = &app.hub;
    let idx =
        h.0.lock()
            .unwrap()
            .keys
            .iter()
            .find(|(id, _)| *id == event.id)
            .map(|(_, i)| *i);
    if let Some(i) = idx {
        fire(app, i)
    }
}
fn fire(app: &AppHandle, i: usize) {
    if super::clicker::ACTIVE.load(Ordering::SeqCst) && (super::clicker::stop_held() || down(0x62)) {
        return;
    }
    if i == 3 {
        app.visible(true);
        return;
    }
    if i == 4 {
        super::shot::start(app, super::shot::Mode::Pick, false);
        return;
    }
    let a = app.clone();
    thread::spawn(move || {
        if let Err(e) = dispatch(&a, ["record", "replay", "clip"][i]) {
            let _ = a.emit("capture-warning", &e);
        }
    });
}

#[derive(Debug, PartialEq)]
pub enum Binding {
    Key(Shortcut),
    Chord(u8, Vec<u16>),
    Mouse(u8, u8, Vec<u16>),
}
/// Function keys F1 to F20.
const F_KEYS: [u16; 20] = [
    122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90,
];
/// Characters of the US layout in the order of their key codes, a space where there is none.
const LAYOUT: &str = "ASDFHGZXCV BQWERYT123465=97-80]OU[IP LJ'K;\\,/NM.";
/// Keys with a sign: the saved name, the key code and the sign on a US keyboard.
const MARKS: [(&str, u16, &str); 12] = [
    ("Semicolon", 41, ";"),
    ("Equal", 24, "="),
    ("Comma", 43, ","),
    ("Minus", 27, "-"),
    ("Period", 47, "."),
    ("Slash", 44, "/"),
    ("Backquote", 50, "`"),
    ("BracketLeft", 33, "["),
    ("Backslash", 42, "\\"),
    ("BracketRight", 30, "]"),
    ("Quote", 39, "'"),
    ("IntlBackslash", 10, "§"),
];
/// The saved name of a pressed key. Names say where the key is, not what it types, so a
/// shortcut stays on the same key in every keyboard layout. None for keys that cannot be watched.
pub(super) fn pressed(key: Key, physical: Option<Key>) -> Option<String> {
    let name = format!("{:?}", physical.unwrap_or(key)).replace("Num", "");
    let name = match name.as_str() {
        "Equals" => "Equal",
        "Backtick" => "Backquote",
        "OpenBracket" => "BracketLeft",
        "CloseBracket" => "BracketRight",
        "Plus" => "NumpadAdd",
        name => name,
    };
    vk(name).is_ok().then(|| name.into())
}
/// A saved key name as the keyboard of the user shows it.
pub(super) fn label(name: &str) -> String {
    let mark = MARKS.iter().find(|m| m.0 == name);
    let letter = name.len() == 1 && name.as_bytes()[0].is_ascii_alphabetic();
    let Some(code) = mark.map(|m| m.1).or(letter.then(|| vk(name).ok()).flatten()) else {
        return name.into();
    };
    // A plus joins the parts of a shortcut and digits have their own keys.
    match mac::key_char(code).filter(|c| !c.is_whitespace() && !c.is_control() && !c.is_ascii_digit() && *c != '+') {
        Some(c) if c.to_uppercase().count() == 1 => c.to_uppercase().collect(),
        Some(c) => c.into(),
        None => mark.map_or(name, |m| m.2).into(),
    }
}
/// The saved name of a key typed as its label.
pub(super) fn named(text: &str) -> String {
    let typed = text.to_uppercase();
    let letters = ('A'..='Z').map(String::from);
    let mut names = letters.chain(MARKS.iter().map(|m| m.0.into()));
    if text.chars().count() == 1 { names.find(|n| label(n) == typed) } else { None }.unwrap_or_else(|| text.into())
}
/// The macOS virtual key code (kVK_*) of a saved key name.
pub(super) fn vk(name: &str) -> Result<u16> {
    let at = |c: char| LAYOUT.find(c).map(|i| i as u16).ok_or_else(|| "invalidKey".into());
    if name.len() == 1 && name.as_bytes()[0].is_ascii_alphanumeric() {
        return at(name.as_bytes()[0].to_ascii_uppercase() as char);
    }
    if let Some(n) = name.strip_prefix('F').and_then(|a| a.parse::<usize>().ok()) {
        return F_KEYS.get(n.wrapping_sub(1)).copied().ok_or("invalidKey".into());
    }
    if let Some(mark) = MARKS.iter().find(|m| m.0 == name || m.2 == name) {
        return Ok(mark.1);
    }
    if let Some(n) = name
        .strip_prefix("VK")
        .and_then(|s| s.split(':').next()?.parse::<u16>().ok())
        .filter(|n| *n <= 127)
    {
        return Ok(n);
    }
    Ok(match name {
        "Backspace" => 51,
        "Tab" => 48,
        "Enter" => 36,
        "NumpadEnter" => 76,
        "CapsLock" => 57,
        "Escape" => 53,
        "Space" => 49,
        "PageUp" => 116,
        "PageDown" => 121,
        "End" => 119,
        "Home" => 115,
        "ArrowLeft" => 123,
        "ArrowRight" => 124,
        "ArrowDown" => 125,
        "ArrowUp" => 126,
        "Insert" => 114,
        "Delete" => 117,
        "ContextMenu" => 110,
        "NumLock" => 71,
        "NumpadMultiply" => 67,
        "NumpadAdd" => 69,
        "NumpadSubtract" => 78,
        "NumpadDecimal" => 65,
        "NumpadDivide" => 75,
        _ => {
            return name
                .strip_prefix("Numpad")
                .and_then(|a| a.parse::<usize>().ok())
                .and_then(|n| [82, 83, 84, 85, 86, 87, 88, 89, 91, 92].get(n).copied())
                .ok_or("invalidKey".into());
        }
    })
}
pub fn binding(text: &str) -> Result<Binding> {
    parse_binding(text, true)
}
// Keep the clip trigger and all shortcuts sharing its function key on the
// same listener so the most specific combination wins even while sprinting.
/// `listen`: macOS lets QUANT watch keys. Without that a function key stays a global hot key.
fn configured_binding(text: &str, texts: &[String], listen: bool) -> Result<Binding> {
    let parsed = parse_binding(text, false)?;
    if listen
        && let Binding::Chord(_, keys) = &parsed
        && keys.len() == 1
        && F_KEYS.contains(&keys[0])
        && let Some(clip) = texts.get(2)
        && let Ok(Binding::Chord(_, other)) = parse_binding(clip, false)
        && *keys == other
    {
        return Ok(parsed);
    }
    binding(text)
}
fn parse_binding(text: &str, function_shortcuts: bool) -> Result<Binding> {
    let mut mods = 0;
    let mut keys = Vec::new();
    let mut button = 0;
    for name in text.split('+') {
        match name {
            "Ctrl" => mods |= 1,
            "Alt" => mods |= 2,
            "Shift" => mods |= 4,
            "Win" => mods |= 8,
            "MouseLeft" => button = 2,
            "MouseRight" => button = 3,
            "MouseMiddle" => button = 1,
            "Mouse4" => button = 4,
            "Mouse5" => button = 5,
            "WheelUp" => button = 6,
            "WheelDown" => button = 7,
            _ => keys.push(vk(name)?),
        }
    }
    keys.sort_unstable();
    keys.dedup();
    if button != 0 {
        return Ok(Binding::Mouse(mods, button, keys));
    }
    // Function keys and shortcuts with Option or Command belong to QUANT alone. They also work
    // without Input Monitoring. Plain typing keys must pass through to games.
    if function_shortcuts
        && keys.len() == 1
        && (F_KEYS.contains(&keys[0]) || mods & (2 | 8) != 0)
        && let Ok(k) = text.replace("Win", "Super").parse::<Shortcut>()
    {
        return Ok(Binding::Key(k));
    }
    Ok(Binding::Chord(mods, keys))
}
/// This part of a shortcut is held right now.
pub fn held(name: &str) -> bool {
    match parse_binding(name, false) {
        Ok(Binding::Chord(0, keys)) => keys.iter().all(|k| down(*k)),
        Ok(Binding::Chord(mods, _)) => modifiers() & mods == mods,
        _ => false,
    }
}
fn down(k: u16) -> bool {
    mac::key_down(k)
}
fn modifiers() -> u8 {
    mac::modifiers()
}
/// The window in front is one of QUANT.
fn in_front() -> bool {
    mac::front().is_some_and(|w| w.pid == std::process::id())
}
type Chord = (u8, Vec<u16>, usize);
static CHORDS: Mutex<Vec<Chord>> = Mutex::new(Vec::new());
static TYPING: AtomicBool = AtomicBool::new(false);
pub fn typing(active: bool) {
    TYPING.store(active, Ordering::Relaxed)
}
// Match only configured shortcuts. Do not consume the game's input.
fn allows(action: usize, required: u8, actual: u8) -> bool {
    actual == required
        || (action == 2 && (actual & required) == required && (actual & !required & !5) == 0)
}
fn input_blocked(app: &AppHandle) -> bool {
    PAUSED.load(Ordering::Relaxed)
        || (TYPING.load(Ordering::Relaxed) && app.hwnd != 0 && in_front())
}
fn hit(
    chords: &[Chord],
    vk: u16,
    up: bool,
    held: &mut [bool; KEYS],
    mods: u8,
    blocked: bool,
) -> Option<usize> {
    let mut best = None;
    let mut score = 0;
    for (m, keys, action) in chords {
        if !keys.contains(&vk) {
            continue;
        }
        if up {
            held[*action] = false;
            continue;
        }
        if held[*action] || !keys.iter().all(|k| *k == vk || down(*k)) {
            continue;
        }
        held[*action] = true;
        let rank = keys.len() * 8 + m.count_ones() as usize + 1;
        if !blocked && allows(*action, *m, mods) && rank > score {
            best = Some(*action);
            score = rank;
        }
    }
    best
}
// An event tap wakes for every key and button, including short taps between
// game frames. No injection or input suppression.
static LISTENING: AtomicBool = AtomicBool::new(false);
fn listen(app: &AppHandle) {
    // Asks once. Until macOS allows it, the next saved settings try again.
    if !mac::allowed(Permission::Input, true) || LISTENING.swap(true, Ordering::SeqCst) {
        return;
    }
    let app = app.clone();
    thread::spawn(move || {
        let mut held = [false; KEYS];
        let mut wheel = None::<Instant>;
        let ok = mac::watch(false, |input, mods| {
            match input {
                Input::Key { code, down } => {
                    let chords = CHORDS.lock().unwrap();
                    if chords.iter().any(|(_, keys, _)| keys.contains(&code)) {
                        let blocked = input_blocked(&app);
                        let action = hit(&chords, code, !down, &mut held, mods, blocked);
                        drop(chords);
                        if let Some(i) = action {
                            fire(&app, i);
                        }
                    }
                }
                Input::Button { down: false, .. } => {}
                Input::Button { number, .. } => mouse(&app, button_id(number), mods, &mut wheel),
                Input::Wheel(turn) => mouse(&app, if turn > 0 { 6 } else { 7 }, mods, &mut wheel),
            }
            false
        });
        if !ok {
            LISTENING.store(false, Ordering::SeqCst);
        }
    });
}
/// Native button numbers to the ids of `Binding::Mouse`.
fn button_id(number: u8) -> u8 {
    match number {
        0 => 2,
        1 => 3,
        2 => 1,
        3 => 4,
        4 => 5,
        _ => 0,
    }
}
fn mouse(app: &AppHandle, button: u8, mods: u8, wheel: &mut Option<Instant>) {
    if PAUSED.load(Ordering::Relaxed) {
        return;
    }
    let hit = MOUSE
        .lock()
        .unwrap()
        .iter()
        .filter(|(m, b, keys, i)| {
            *b == button && allows(*i, *m, mods) && keys.iter().all(|k| down(*k))
        })
        .max_by_key(|(m, _, keys, _)| keys.len() * 8 + m.count_ones() as usize)
        .map(|t| t.3);
    let Some(i) = hit else { return };
    // Clicks and scrolling inside QUANT are not shortcuts.
    if matches!(button, 2 | 3 | 6 | 7) {
        let p = mac::cursor();
        let own = mac::windows()
            .into_iter()
            .find(|w| {
                let r = w.rect;
                w.layer == 0 && w.alpha > 0. && (r.left..r.right).contains(&p.x) && (r.top..r.bottom).contains(&p.y)
            })
            .is_some_and(|w| w.pid == std::process::id());
        if own {
            return;
        }
    }
    if button < 6
        || !wheel
            .replace(Instant::now())
            .is_some_and(|t| t.elapsed() < Duration::from_millis(220))
    {
        fire(app, i)
    }
}

// Modifier-only shortcuts send no key events, so they are polled.
static LISTENER: OnceLock<thread::Thread> = OnceLock::new();
fn watch_chords(app: AppHandle) {
    LISTENER.get_or_init(|| {
        thread::spawn(move || {
            let mut held = [false; KEYS];
            let mut armed = false;
            loop {
                thread::sleep(Duration::from_millis(if armed { 9 } else { 40 }));
                let chords = CHORDS.lock().unwrap();
                if chords.iter().all(|(_, k, _)| !k.is_empty()) {
                    drop(chords);
                    armed = false;
                    thread::park();
                    continue;
                }
                if input_blocked(&app) {
                    armed = false;
                    held = [false; KEYS];
                    continue;
                }
                for (m, keys, i) in chords.iter() {
                    if !keys.is_empty() {
                        continue;
                    }
                    let pressed = *m == modifiers();
                    if armed && pressed && !held[*i] {
                        fire(&app, *i)
                    }
                    held[*i] = pressed;
                }
                armed = true;
            }
        })
        .thread()
        .clone()
    });
}
static MOUSE: Mutex<Vec<(u8, u8, Vec<u16>, usize)>> = Mutex::new(Vec::new());
static PAUSED: AtomicBool = AtomicBool::new(false);
// Only consume side buttons during explicit rebinding in QUANT.
static BINDING: AtomicBool = AtomicBool::new(false);
fn bind_watch(app: AppHandle) {
    let may = mac::allowed(Permission::Accessibility, false) || mac::allowed(Permission::Input, false);
    if !may || BINDING.swap(true, Ordering::SeqCst) {
        return;
    }
    thread::spawn(move || {
        let side = |input, mods| match input {
            Input::Button { number: number @ (3 | 4), down: true }
                if PAUSED.load(Ordering::Relaxed) && in_front() =>
            {
                let _ = app.emit("bind-side", (mods, button_id(number)));
                true
            }
            _ => false,
        };
        // Keeping the button from others needs Accessibility. Without it only report it.
        if !mac::watch(true, side) && !mac::watch(false, side) {
            BINDING.store(false, Ordering::SeqCst);
        }
    });
}
/// Some saved shortcut cannot work until macOS allows Input Monitoring.
pub fn input_missing(keys: &[String]) -> bool {
    !mac::allowed(Permission::Input, false)
        && keys.iter().any(|t| {
            !t.is_empty()
                && match binding(t) {
                    Ok(Binding::Mouse(..)) => true,
                    Ok(Binding::Chord(_, k)) => !k.is_empty(),
                    _ => false,
                }
        })
}
fn register(_app: &AppHandle, texts: &[String]) -> Result<()> {
    let manager = super::Keys;
    let _ = manager.unregister_all();
    let listen = mac::allowed(Permission::Input, false);
    for text in texts {
        if let Ok(Binding::Key(key)) = configured_binding(text, texts, listen)
            && manager.register(key).is_err()
        {
            let _ = manager.unregister_all();
            return Err(format!("conflict:{text}"));
        }
    }
    if let Some(key) = clip_with_shift(texts, listen) {
        let _ = manager.register(key);
    }
    Ok(())
}
/// Saving a clip also works while Shift is held to sprint.
fn clip_with_shift(texts: &[String], listen: bool) -> Option<Shortcut> {
    let Ok(Binding::Key(key)) = configured_binding(texts.get(2)?, texts, listen) else { return None };
    let more = Shortcut::new(Some(key.mods | Modifiers::SHIFT), key.key);
    let taken = texts.iter().any(|t| matches!(binding(t), Ok(Binding::Key(k)) if k == more));
    (!taken).then_some(more)
}
/// Release every shortcut while the user records a new one, so the old combination reaches the window.
pub fn keys_pause(app: AppHandle, pause: bool) -> Result<()> {
    PAUSED.store(pause, Ordering::Relaxed);
    if pause {
        bind_watch(app);
        let _ = super::Keys.unregister_all();
        Ok(())
    } else {
        let keys = app.hub.0.lock().unwrap().cfg.keys.clone();
        register(&app, &keys)
    }
}
fn owner(window: usize) -> u32 {
    u32::try_from(window).map_or(0, mac::capture::owner)
}
// Changes that cannot be applied to a live encoder start a new replay
// segment. Never interrupt a manual recording or an in-progress clip.
fn restart_needed(old: &Options, cfg: &Options, recording: bool) -> bool {
    let mut live = old.clone();
    // Only the quality in use matters. The other one applies at the next switch.
    if recording {
        live.clip_fps = cfg.clip_fps;
        live.clip_height = cfg.clip_height;
        live.clip_bitrate = cfg.clip_bitrate;
        live.clip_preset.clone_from(&cfg.clip_preset);
    } else {
        live.fps = cfg.fps;
        live.height = cfg.height;
        live.bitrate = cfg.bitrate;
        live.preset.clone_from(&cfg.preset);
        live.full_color = cfg.full_color;
        live.constant_fps = cfg.constant_fps;
        live.limit_minutes = cfg.limit_minutes;
        live.hide = cfg.hide;
    }
    live.native_replay = cfg.native_replay;
    live.eco_replay = cfg.eco_replay;
    live.fullscreen_only = cfg.fullscreen_only;
    live.games_only = cfg.games_only;
    live.keys.clone_from(&cfg.keys);
    live.idle_fps = cfg.idle_fps;
    live.name_app = cfg.name_app;
    live.cue_volume = cfg.cue_volume;
    live.sounds = cfg.sounds;
    live.seconds = cfg.seconds;
    live.memory = cfg.memory;
    live.mic_volume = cfg.mic_volume;
    live.system_volume = cfg.system_volume;
    if (live.mic || live.system) && (cfg.mic || cfg.system) {
        live.mic = cfg.mic;
        live.system = cfg.system;
    }
    live != *cfg
}
/// A running capture of the active window keeps the one it started with.
fn kept_window(s: &Inner, cfg: &Options) -> usize {
    match cfg.focused {
        true if s.running && s.cfg.focused => s.cfg.window,
        true => 0,
        false => cfg.window,
    }
}
pub fn capture_setup(app: AppHandle, mut cfg: Options) -> Result<()> {
    cfg.validate()?;
    let hub = &app.hub;
    {
        let s = hub.0.lock().unwrap();
        cfg.window = kept_window(&s, &cfg);
        let restart = s.running && restart_needed(&s.cfg, &cfg, s.recording);
        if restart && (s.recording || s.stopping || s.clip || s.saving > 0) {
            return Err("running".into());
        }
    }
    let mut ids = Vec::new();
    let mut mouse = Vec::new();
    let mut chords = Vec::new();
    let listens = mac::allowed(Permission::Input, false);
    for (i, text) in cfg.keys.iter().enumerate() {
        if text.is_empty() {
            continue;
        }
        match configured_binding(text, &cfg.keys, listens)? {
            Binding::Key(key) if ids.iter().any(|(id, _)| *id == key.id()) => {
                return Err("duplicate".into());
            }
            Binding::Key(key) => ids.push((key.id(), i)),
            Binding::Mouse(m, b, keys) => {
                if mouse
                    .iter()
                    .any(|(a, c, k, _)| *a == m && *c == b && k == &keys)
                {
                    return Err("duplicate".into());
                }
                mouse.push((m, b, keys, i));
            }
            Binding::Chord(m, keys) => {
                if chords.iter().any(|(a, k, _)| *a == m && k == &keys) {
                    return Err("duplicate".into());
                }
                chords.push((m, keys, i));
            }
        }
    }
    if let Some(key) = clip_with_shift(&cfg.keys, listens) {
        ids.push((key.id(), 2));
    }
    let old_keys = {
        let s = hub.0.lock().unwrap();
        let owner_pid = owner(cfg.window);
        if cfg.window != 0
            && !cfg.focused
            && (owner_pid == 0 || (s.cfg.window == cfg.window && owner_pid != s.owner_pid))
        {
            return Err("windowGone".into());
        }
        s.cfg.keys.clone()
    };
    let owner_pid = owner(cfg.window);
    PAUSED.store(false, Ordering::Relaxed);
    if let Err(e) = register(&app, &cfg.keys) {
        let _ = register(&app, &old_keys);
        return Err(e);
    }
    let mut s = hub.0.lock().unwrap();
    if s.running && restart_needed(&s.cfg, &cfg, s.recording) {
        if s.recording || s.stopping || s.clip || s.saving > 0 {
            drop(s);
            let _ = register(&app, &old_keys);
            return Err("running".into());
        }
        s.revision = s.revision.wrapping_add(1);
        s.ready = false;
    }
    if !mouse.is_empty() || chords.iter().any(|(_, k, _)| !k.is_empty()) {
        listen(&app);
    }
    if chords.iter().any(|(_, k, _)| k.is_empty()) {
        watch_chords(app.clone());
    }
    *CHORDS.lock().unwrap() = chords;
    if let Some(t) = LISTENER.get() {
        t.unpark();
    }
    *MOUSE.lock().unwrap() = mouse;
    s.hwnd = mac::window_number(app.hwnd) as isize;
    s.updates = Some((app.tx.clone(), app.ctx.clone()));
    s.owner_pid = owner_pid;
    cues::volume(cfg.cue_volume);
    s.cfg = cfg;
    s.keys = ids;
    Ok(())
}

#[derive(Serialize, Deserialize)]
pub struct Sources {
    pub audio: Vec<(String, String, bool)>,
    pub windows: Vec<(usize, String)>,
    pub monitors: Vec<String>,
}
/// Windows of other apps, the front one first.
fn open_windows() -> Vec<(usize, String)> {
    mac::windows()
        .into_iter()
        .filter(|w| w.layer == 0 && w.alpha > 0. && w.pid != std::process::id())
        // Titles are empty without the Screen Recording permission. Untitled
        // helper windows are small.
        .filter(|w| {
            !w.title.is_empty() || (w.rect.right - w.rect.left >= 200 && w.rect.bottom - w.rect.top >= 100)
        })
        .map(|w| {
            let name = if w.title.is_empty() { w.owner } else { w.title };
            (w.id as usize, name)
        })
        .collect()
}
/// The front window that can be seen. QUANT itself does not count, so its own
/// record button works too.
fn front_window() -> Option<usize> {
    open_windows().first().map(|w| w.0)
}
pub fn capture_sources() -> Sources {
    let monitors = mac::displays()
        .iter()
        .map(|d| format!("{} × {}", d.width, d.height))
        .collect();
    let windows = open_windows();
    let audio = thread::spawn(super::sound::devices)
        .join()
        .unwrap_or_default();
    Sources {
        audio,
        windows,
        monitors,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;
    fn probe(path: &Path) -> serde_json::Value {
        let p = quant::engine::hidden(Command::new(quant::engine::tool("ffprobe")))
            .args([
                "-v",
                "error",
                "-show_entries",
                "format=duration:stream=codec_name,codec_type,width,duration,r_frame_rate",
                "-of",
                "json",
            ])
            .arg(path)
            .output()
            .unwrap();
        serde_json::from_slice(&p.stdout).unwrap()
    }
    fn decodes(path: &Path) {
        let verify = quant::engine::hidden(Command::new(quant::engine::tool("ffmpeg")))
            .args(["-v", "error", "-xerror", "-i"])
            .arg(path)
            .args(["-f", "null", "-"])
            .output()
            .unwrap();
        assert!(
            verify.status.success(),
            "{}",
            String::from_utf8_lossy(&verify.stderr)
        );
    }
    fn wait(h: &Hub, check: impl Fn(&Inner) -> bool) {
        let start = Instant::now();
        while !check(&h.0.lock().unwrap()) {
            if start.elapsed() > Duration::from_secs(10) {
                panic!("capture transition timed out");
            }
            thread::sleep(Duration::from_millis(25));
        }
    }
    /// Files in the output folder and its subfolders.
    fn files(dir: &Path) -> Vec<PathBuf> {
        let mut v: Vec<_> = fs::read_dir(dir)
            .unwrap()
            .flatten()
            .map(|f| f.path())
            .flat_map(|p| {
                if p.is_dir() {
                    fs::read_dir(&p).unwrap().flatten().map(|f| f.path()).collect()
                } else {
                    vec![p]
                }
            })
            .collect();
        v.sort();
        v
    }
    #[test]
    #[ignore = "Uses the hardware and software encoders and ffprobe"]
    fn synth_record_and_clip() {
        for (enc, audio) in [("cpu", false), ("auto", true)] {
            let dir = tempfile::tempdir().unwrap();
            let h = Hub::default();
            h.0.lock().unwrap().cfg = Options {
                encoder: enc.into(),
                fps: 30,
                bitrate: 3,
                clip_fps: 30,
                clip_bitrate: 3,
                seconds: 5,
                system: audio,
                ..Default::default()
            };
            assert!(h.switch("replay", dir.path().to_owned()).unwrap());
            let worker = h.clone();
            let t = thread::spawn(move || {
                let r = cycle(&worker, &mut || Profile::Normal, || {}, 480);
                worker.finish();
                r
            });
            wait(&h, |s| s.native_buffer.is_some_and(|v| v.0 >= 5));
            h.switch("record", dir.path().to_owned()).unwrap();
            h.switch("clip", PathBuf::new()).unwrap();
            thread::sleep(Duration::from_millis(3200));
            h.switch("record", dir.path().to_owned()).unwrap();
            wait(&h, |s| s.saving == 0 && !s.clip);
            h.switch("replay", dir.path().to_owned()).unwrap();
            t.join().unwrap().unwrap();
            shutdown(&h);
            assert_eq!(h.view().error, "");
            let files = files(dir.path());
            assert_eq!(files.len(), 2, "{files:?}");
            for f in files {
                let v = probe(&f);
                println!("{enc} {v}");
                let name = f.file_name().unwrap().to_string_lossy().into_owned();
                assert!(
                    name.starts_with("QUANT ") && name.ends_with(".mp4"),
                    "{name}"
                );
                let seconds: f64 = v["format"]["duration"].as_str().unwrap().parse().unwrap();
                if name.contains("Clip") {
                    assert!((4.95..6.1).contains(&seconds), "{name} {seconds}");
                } else {
                    assert!((seconds - 3.2).abs() < 0.4, "{name} {seconds}");
                }
                assert_eq!(v["streams"][0]["codec_name"], "h264");
                assert_eq!(v["streams"][0]["width"], 480);
                assert_eq!(v["streams"][0]["r_frame_rate"], "30/1");
                if audio {
                    assert_eq!(v["streams"][1]["codec_name"], "aac");
                    let a: f64 = v["streams"][1]["duration"]
                        .as_str()
                        .unwrap()
                        .parse()
                        .unwrap();
                    let b: f64 = v["streams"][0]["duration"]
                        .as_str()
                        .unwrap()
                        .parse()
                        .unwrap();
                    assert!((a - b).abs() < 0.3, "{a} {b}");
                }
                decodes(&f);
            }
        }
    }
    #[test]
    fn desktop_access_returns_after_unlock() {
        let h = Hub::default();
        let mut calls = 0;
        supervise(&h, || {
            calls += 1;
            if calls == 1 {
                return Err("desktopDenied".into());
            }
            assert!(h.view().recovering);
            Ok(())
        })
        .unwrap();
        assert_eq!(calls, 2);
        assert!(supervise(&h, || Err("captureDenied".into())).is_err());
        h.0.lock().unwrap().cfg.window = 1;
        assert!(supervise(&h, || Err("desktopDenied".into())).is_err());
    }
    #[test]
    fn display_loss_restarts_and_stop_cancels() {
        let h = Hub::default();
        let dir = tempfile::tempdir().unwrap();
        h.switch("replay", dir.path().into()).unwrap();
        h.switch("record", dir.path().into()).unwrap();
        let mut calls = 0;
        supervise(&h, || {
            calls += 1;
            let mut s = h.0.lock().unwrap();
            match calls {
                1 => {
                    s.frames = 24;
                    s.ready = true;
                    Err("displayStalled".into())
                }
                2 => {
                    assert!(s.recovering && s.replay && s.recording && !s.ready);
                    assert!(s.since.is_some());
                    Err("Encoder 0x887a0004".into())
                }
                3 => {
                    s.stopping = true;
                    Err("displayStalled".into())
                }
                _ => panic!(),
            }
        })
        .unwrap();
        assert_eq!(calls, 3);
        h.finish();
        assert!(!h.view().recovering);
        assert!(supervise(&h, || Err("Encoder 0x80004005".into())).is_err());
    }
    #[test]
    #[ignore = "Uses the software encoder and ffprobe"]
    fn display_change_splits_playable_recordings() {
        let dir = tempfile::tempdir().unwrap();
        let h = Hub::default();
        let cfg = Options {
            encoder: "cpu".into(),
            fps: 30,
            bitrate: 2,
            system: true,
            ..Default::default()
        };
        h.0.lock().unwrap().cfg = cfg.clone();
        h.switch("record", dir.path().into()).unwrap();
        h.switch("replay", dir.path().into()).unwrap();
        let mut widths = [320, 640].into_iter();
        supervise(&h, || {
            let width = widths.next().unwrap();
            let start = Instant::now();
            native::run(&h, &cfg, width, || {
                start.elapsed() > Duration::from_millis(1500)
            })?;
            assert!(!h.view().recovering);
            if width == 320 {
                Err("displayStalled".into())
            } else {
                Ok(())
            }
        })
        .unwrap();
        h.finish();
        shutdown(&h);
        assert!(h.view().error.is_empty(), "{}", h.view().error);
        let mut sizes = Vec::new();
        for f in files(dir.path()) {
            let v = probe(&f);
            assert_eq!(v["streams"][1]["codec_type"], "audio");
            sizes.push(v["streams"][0]["width"].as_u64().unwrap());
            decodes(&f);
        }
        sizes.sort();
        assert_eq!(sizes, vec![320, 640]);
    }
    #[test]
    fn recording_limit_leaves_replay_running() {
        let h = Hub::default();
        let d = tempfile::tempdir().unwrap();
        h.0.lock().unwrap().cfg.limit_minutes = 5;
        h.switch("replay", d.path().into()).unwrap();
        h.switch("record", d.path().into()).unwrap();
        assert!(!h.expire(Instant::now()));
        assert!(h.expire(Instant::now() + Duration::from_secs(301)));
        assert!(h.view().replay && !h.view().recording && !h.view().stopping);
        h.switch("replay", d.path().into()).unwrap();
        h.finish();
        h.switch("record", d.path().into()).unwrap();
        assert!(h.expire(Instant::now() + Duration::from_secs(301)));
        assert!(h.view().stopping);
    }
    #[test]
    fn retiring_frames_do_not_leak_into_new_clip() {
        let h = Hub::default();
        h.ready_for_preview();
        {
            let mut s = h.0.lock().unwrap();
            s.revision += 1;
            s.ready = false;
        }
        assert_eq!(h.switch("clip", PathBuf::new()).unwrap_err(), "warming");
        assert!(!h.view().ready);
    }
    #[test]
    fn change_replay_settings_without_manual_stop() {
        let h = Hub::default();
        h.ready_for_preview();
        let d = tempfile::tempdir().unwrap();
        h.change_folder(d.path()).unwrap();
        assert_eq!(h.0.lock().unwrap().folder, d.path());
        assert!(h.view().replay);
        h.switch("clip", d.path().into()).unwrap();
        assert!(h.change_folder(d.path()).is_err());
        let a = Options::default();
        let mut b = a.clone();
        b.seconds = 120;
        b.keys[2] = "Semicolon".into();
        assert!(!restart_needed(&a, &b, false));
        b.monitor += 1;
        assert!(restart_needed(&a, &b, false));
        b = a.clone();
        b.output_device = "changed".into();
        assert!(restart_needed(&a, &b, false));
        b = a.clone();
        b.bitrate = 50;
        assert!(!restart_needed(&a, &b, false));
        assert!(restart_needed(&a, &b, true));
        b = a.clone();
        b.clip_fps = 30;
        assert!(restart_needed(&a, &b, false));
        assert!(!restart_needed(&a, &b, true));
    }
    #[test]
    fn replay_releases_encoder_and_uses_updated_record_settings() {
        let mut cfg = Options {
            height: 1080,
            bitrate: 12,
            ..Default::default()
        };
        let active = effective(cfg.clone(), Profile::Normal);
        assert!(change_profile(&active, &cfg, Profile::Idle));
        assert!(!change_profile(&active, &cfg, Profile::Record));
        cfg.full_color = true;
        assert!(!change_profile(&active, &cfg, Profile::Record));
        cfg.preset = "quality".into();
        assert!(!restart_needed(&active, &cfg, false));
        assert!(change_profile(&active, &cfg, Profile::Record));
        assert!(change_profile(&active, &cfg, Profile::Eco));
    }

    #[test]
    fn capture_settings_upgrade() {
        let mut cfg: Options = serde_json::from_str(r#"{"hide":true}"#).unwrap();
        assert!(cfg.hide && cfg.exclude_quant && !cfg.constant_fps);
        let mut light: Options = serde_json::from_str(
            r#"{"preset":"fast","fullColor":true,"height":720,"fps":30}"#,
        )
        .unwrap();
        assert!(!effective(light.clone(), Profile::Record).full_color);
        light.normalize_color();
        assert!(!light.full_color);
        assert_eq!((light.height, light.fps), (720, 30));
        let old_profile = Options {
            full_color: true,
            constant_fps: true,
            height: 1440,
            fps: 60,
            ..Default::default()
        };
        let balanced = effective(old_profile, Profile::Record);
        assert!(!balanced.full_color && balanced.constant_fps);
        assert_eq!((balanced.height, balanced.fps), (1440, 60));
        let old = cfg.clone();
        cfg.constant_fps = true;
        assert!(!restart_needed(&old, &cfg, false));
        assert!(restart_needed(&old, &cfg, true));
        cfg.exclude_quant = false;
        assert!(restart_needed(&old, &cfg, false));
        let saved = serde_json::to_string(&cfg).unwrap();
        assert_eq!(cfg, serde_json::from_str(&saved).unwrap());
    }

    #[test]
    fn exclusion_restored_on_error() {
        {
            let mut cfg = Options::default();
            let fail = || -> Result<()> {
                let mut guard = ExcludedWindow::apply(7, &cfg).unwrap();
                // Buffering alone leaves the window open to other capture apps.
                assert!(!guard.hidden);
                guard.follow(true)?;
                assert!(guard.hidden);
                Err("encoder failed".into())
            };
            assert_eq!(fail().unwrap_err(), "encoder failed");
            let mut guard = ExcludedWindow::apply(7, &cfg).unwrap();
            guard.follow(true).unwrap();
            guard.follow(false).unwrap();
            assert!(!guard.hidden);
            assert!(ExcludedWindow::apply(0, &cfg).unwrap().follow(true).is_err());
            cfg.window = 1;
            assert!(ExcludedWindow::apply(7, &cfg).is_none());
            cfg.window = 0;
            cfg.exclude_quant = false;
            assert!(ExcludedWindow::apply(7, &cfg).is_none());
        }
    }

    #[test]
    fn active_window_stays_while_running() {
        let cfg = Options { focused: true, ..Default::default() };
        let mut s = Inner { cfg: Options { window: 7, ..cfg.clone() }, ..Default::default() };
        assert_eq!(kept_window(&s, &cfg), 0);
        s.running = true;
        assert_eq!(kept_window(&s, &cfg), 7);
        assert!(!restart_needed(&s.cfg, &Options { window: 7, ..cfg.clone() }, true));
        let picked = Options { window: 9, focused: false, ..cfg };
        assert_eq!(kept_window(&s, &picked), 9);
        s.cfg = picked;
        assert_eq!(kept_window(&s, &Options { focused: true, ..Default::default() }), 0);
    }

    #[test]
    fn replay_power_profiles() {
        let mut cfg = Options::default();
        assert_eq!(profile(&cfg, false, false, true), Profile::Eco);
        let eco = effective(cfg.clone(), Profile::Eco);
        assert_eq!((eco.fps, eco.bitrate), (15, 5));
        assert_eq!(eco.preset, "fast");
        cfg.fullscreen_only = true;
        assert_eq!(profile(&cfg, false, false, true), Profile::Idle);
        assert_eq!(profile(&cfg, false, true, true), Profile::Eco);
        assert_eq!(profile(&cfg, true, false, true), Profile::Record);
        cfg.full_color = true;
        cfg.preset = "quality".into();
        assert_eq!(effective(cfg.clone(), Profile::Record), cfg);
        let clip = effective(cfg.clone(), Profile::Normal);
        assert_eq!((clip.fps, clip.height, clip.bitrate), (60, 1080, 12));
        // 4:4:4 is for recordings only, replay stays light.
        assert!(!clip.full_color);
        assert_eq!(clip.preset, "balanced");
        cfg.eco_replay = false;
        assert_eq!(profile(&cfg, false, true, true), Profile::Normal);
        assert!(covers([-1920, 0, 0, 1080], [-1920, 0, 0, 1080], true));
        assert!(!covers([0, 0, 1920, 1040], [0, 0, 1920, 1080], false));
        assert!(covers([0, 39, 1800, 1169], [0, 0, 1800, 1169], false));
        assert!(!covers([0, 39, 1800, 1169], [0, 0, 1800, 1169], true));
        cfg.clip_fps = 10;
        cfg.clip_bitrate = 2;
        let low = effective(cfg, Profile::Eco);
        assert_eq!((low.fps, low.bitrate), (10, 2));
        let games = Options {
            games_only: true,
            ..Default::default()
        };
        assert_eq!(profile(&games, false, true, false), Profile::Idle);
        assert_eq!(profile(&games, false, false, true), Profile::Eco);
        assert_eq!(profile(&games, true, false, false), Profile::Record);
        let names = [
            "/applications/cs2.app/contents/macos/cs2".to_owned(),
            "/applications/robloxstudio.app/contents/macos/robloxstudio".to_owned(),
        ]
        .into();
        for (path, game) in [
            ("/applications/cs2.app/contents/macos/cs2", true),
            ("/users/a/library/application support/steam/steamapps/common/rematch/client", true),
            ("/applications/roblox.app/contents/macos/robloxplayer", true),
            ("/applications/robloxstudio.app/contents/macos/robloxstudio", false),
            ("/applications/steam.app/contents/macos/steam_osx", false),
            ("/system/library/coreservices/finder.app/contents/macos/finder", false),
        ] {
            assert_eq!(game_path(path, &names), game, "{path}");
        }
        Games::default().running();
    }
    #[test]
    #[ignore = "Uses the software encoder and ffprobe"]
    fn eco_clip_and_manual_recording_switch() {
        let dir = tempfile::tempdir().unwrap();
        let h = Hub::default();
        {
            let mut s = h.0.lock().unwrap();
            s.cfg.encoder = "cpu".into();
            s.cfg.clip_fps = 12;
            s.cfg.fullscreen_only = true;
        }
        h.switch("replay", dir.path().into()).unwrap();
        let worker = h.clone();
        let fg = Arc::new(AtomicBool::new(false));
        let full = fg.clone();
        let thread = thread::spawn(move || {
            let result = cycle(
                &worker,
                &mut || {
                    let s = worker.0.lock().unwrap();
                    profile(&s.cfg, s.recording, full.load(Ordering::Relaxed), true)
                },
                || {},
                480,
            );
            worker.finish();
            result
        });
        let buffered = |s: &Inner| s.native_buffer.is_some_and(|v| v.0 >= 2);
        wait(&h, |s| s.sleeping);
        assert!(h.switch("clip", PathBuf::new()).is_err());
        fg.store(true, Ordering::Relaxed);
        wait(&h, |s| s.reduced && buffered(s));
        h.switch("clip", PathBuf::new()).unwrap();
        wait(&h, |s| s.saved.is_some() && s.saving == 0);
        let first_clip = h.0.lock().unwrap().saved.take().unwrap();
        // Non-eco replay and Idle have identical video settings. Leaving
        // fullscreen must still release the device and throw out old frames.
        h.0.lock().unwrap().cfg.eco_replay = false;
        wait(&h, |s| s.ready && s.native_buffer.is_some());
        fg.store(false, Ordering::Relaxed);
        wait(&h, |s| s.sleeping && s.native_buffer.is_none());
        assert_eq!(h.switch("clip", PathBuf::new()).unwrap_err(), "asleep");
        // Increase the configured rate without manually pausing replay.
        // Eco must now use 15 fps, and manual recording the full 30 fps.
        {
            let mut s = h.0.lock().unwrap();
            s.revision += 1;
            s.cfg.fps = 30;
            s.cfg.clip_fps = 30;
            s.cfg.eco_replay = true;
            s.ready = false;
        }
        fg.store(true, Ordering::Relaxed);
        wait(&h, |s| {
            s.revision == s.active_revision && s.reduced && s.ready && buffered(s)
        });
        h.switch("clip", PathBuf::new()).unwrap();
        wait(&h, |s| s.saved.is_some() && s.saving == 0);
        h.switch("record", dir.path().into()).unwrap();
        fg.store(false, Ordering::Relaxed);
        wait(&h, |s| !s.reduced && !s.pending_start && s.frames >= 65);
        h.switch("record", PathBuf::new()).unwrap();
        wait(&h, |s| s.sleeping && s.saving == 0);
        h.switch("replay", PathBuf::new()).unwrap();
        thread.join().unwrap().unwrap();
        let files = files(dir.path());
        assert_eq!(files.len(), 3, "{files:?}");
        for f in files {
            let json = probe(&f);
            println!("{json}");
            assert_eq!(
                json["streams"][0]["r_frame_rate"],
                if f == first_clip {
                    "12/1"
                } else if f.file_name().unwrap().to_string_lossy().contains("Clip") {
                    "15/1"
                } else {
                    "30/1"
                }
            );
            assert_eq!(json["streams"][1]["codec_type"], "audio");
            decodes(&f);
        }
    }
    #[test]
    fn custom_values_and_encoders() {
        let ok = Options {
            fps: 75,
            seconds: 600,
            memory: 2048,
            ..Default::default()
        };
        ok.validate().unwrap();
        for bad in [
            Options {
                fps: 5,
                ..Default::default()
            },
            Options {
                seconds: 601,
                ..Default::default()
            },
            Options {
                memory: 8192,
                ..Default::default()
            },
        ] {
            assert!(bad.validate().is_err());
        }
        for (enc, codec) in [
            ("auto", 0),
            ("nvenc", 1),
            ("hevc", 2),
            ("amf", 3),
            ("qsv", 3),
            ("cpu", 4),
        ] {
            assert_eq!(native::codec_id(enc), codec);
        }
    }
    #[test]
    fn game_shortcuts() {
        let keys = vec!["Ctrl+Alt+F9".into(), "Ctrl+F10".into(), "F10".into()];
        assert_eq!(
            configured_binding("F10", &keys, true).unwrap(),
            Binding::Chord(0, vec![109])
        );
        assert_eq!(
            configured_binding("Ctrl+F10", &keys, true).unwrap(),
            Binding::Chord(1, vec![109])
        );
        assert!(matches!(
            configured_binding("Ctrl+Alt+F9", &keys, true).unwrap(),
            Binding::Key(_)
        ));
        // Without Input Monitoring the function keys keep working.
        assert!(matches!(configured_binding("F10", &keys, false).unwrap(), Binding::Key(_)));
        assert!(matches!(binding("Win+F9").unwrap(), Binding::Key(_)));
        assert_eq!((vk("A").unwrap(), vk("E").unwrap(), vk("T").unwrap(), vk("0").unwrap()), (0, 14, 17, 29));
        assert_eq!((vk("M").unwrap(), vk("Period").unwrap(), vk("Quote").unwrap(), vk("Numpad8").unwrap()), (46, 47, 39, 91));
        assert!(vk("F21").is_err() && vk("VK128").is_err());

        let mut held = [false; KEYS];
        let keys = vec![(0, vec![41], 2), (1, vec![41], 0)];
        assert_eq!(hit(&keys, 41, false, &mut held, 4, false), Some(2));
        assert_eq!(hit(&keys, 41, false, &mut held, 4, false), None);
        hit(&keys, 41, true, &mut held, 0, false);
        assert_eq!(hit(&keys, 41, false, &mut held, 1, false), Some(0));
        hit(&keys, 41, true, &mut held, 1, false);
        assert_eq!(hit(&keys, 41, false, &mut held, 0, true), None);
        assert!(allows(2, 0, 5) && !allows(1, 0, 4) && !allows(2, 1, 0));
    }
    #[test]
    fn keyboard_and_mouse_bindings() {
        assert_eq!(
            binding("Ctrl+Mouse4").unwrap(),
            Binding::Mouse(1, 4, vec![])
        );
        assert_eq!(binding("Mouse5").unwrap(), Binding::Mouse(0, 5, vec![]));
        assert_eq!(
            binding("Alt+Shift+MouseMiddle").unwrap(),
            Binding::Mouse(6, 1, vec![])
        );
        assert!(matches!(binding("Ctrl+Alt+F9").unwrap(), Binding::Key(_)));
        assert!(matches!(binding("F7").unwrap(), Binding::Key(_)));
        assert!(matches!(
            binding("Ctrl+Shift+K").unwrap(),
            Binding::Chord(5, _)
        ));
        assert_eq!(binding("E").unwrap(), Binding::Chord(0, vec![14]));
        assert_eq!(binding("E+Q").unwrap(), binding("Q+E").unwrap());
        assert_eq!(
            binding("Shift+E+MouseRight").unwrap(),
            Binding::Mouse(4, 3, vec![14])
        );
        assert_eq!(binding("WheelUp").unwrap(), Binding::Mouse(0, 6, vec![]));
        for key in [
            "Delete",
            "Backspace",
            "Escape",
            "Ctrl",
            "Win+Numpad7",
            "VK110:ContextMenu",
            "MouseLeft",
        ] {
            binding(key).unwrap();
        }
        assert!(binding("Ctrl+Mouse9").is_err());
    }
    #[test]
    fn every_pressed_key_can_be_a_shortcut() {
        // Keys that only a sign needs, never the key under it, and keys no Mac keyboard has.
        let none = "Copy Cut Paste Colon Pipe Questionmark Exclamationmark OpenCurlyBracket CloseCurlyBracket";
        for key in Key::ALL {
            let name = format!("{key:?}");
            let missing = none.split(' ').any(|n| n == name)
                || name.strip_prefix('F').and_then(|n| n.parse::<u8>().ok()).is_some_and(|n| n > 20);
            assert_eq!(pressed(*key, None).is_none(), missing, "{name}");
        }
        // On a Czech keyboard the key left of Backspace but one types "=" and the one by Shift "-".
        assert_eq!(pressed(Key::Equals, Some(Key::Minus)).unwrap(), "Minus");
        assert_eq!(pressed(Key::Minus, Some(Key::Slash)).unwrap(), "Slash");
        for (name, code, sign) in MARKS {
            assert_eq!((vk(name).unwrap(), vk(sign).unwrap()), (code, code));
            assert_eq!((label(name).as_str(), named(sign).as_str()), (sign, name));
        }
        assert_eq!((named("y"), named("5"), named("F9")), ("Y".into(), "5".into(), "F9".into()));
    }
    #[test]
    fn shortcuts_with_option_or_command_belong_to_quant() {
        for keys in ["Ctrl+Alt+S", "Ctrl+Alt+Equal", "Alt+Comma", "Shift+Win+K", "Alt+5"] {
            assert!(matches!(binding(keys).unwrap(), Binding::Key(_)), "{keys}");
        }
        let defaults = Options::default().keys;
        let clip = |keys: &[String]| clip_with_shift(keys, true);
        assert_eq!(clip(&defaults), "Ctrl+Alt+Shift+S".parse().ok());
        let mut taken = defaults.clone();
        taken[3] = "Ctrl+Alt+Shift+S".into();
        assert_eq!(clip(&taken), None);
    }
    #[test]
    fn validate_options() {
        let mut cfg = Options::default();
        cfg.validate().unwrap();
        for key in cfg.keys.iter().filter(|k| !k.is_empty()) {
            binding(key).unwrap();
        }
        cfg.fps = 0;
        assert!(cfg.validate().is_err());
    }
}
