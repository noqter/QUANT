//! Display colour: the settings, the panel and one thread that keeps the
//! colours on the screen. The ways to get there differ by desktop: the
//! wlr-gamma-control ramps here, `ramps` for X11 and GNOME, `colour_kde` for
//! KDE and `vibrance` for Hyprland. Also lists the connected monitors.
use super::{
    MUTED, RED,
    colour_kde::Kde,
    colour_x11::{self, X11},
    desktop::{self, Desktop},
    guard,
    ramps::{Ramps, Server},
    tr,
    vibrance::{self, Shader},
};
use eframe::egui::{Button, ComboBox, Slider, TextEdit, Ui};
use quant::engine::{Result, err};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    io::{Read, Seek, Write},
    os::{fd::AsFd, unix::process::CommandExt},
    process::{Command, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};
use wayland_client::{
    Connection, Dispatch, EventQueue, Proxy, QueueHandle, WEnum,
    globals::{GlobalListContents, registry_queue_init},
    protocol::{wl_output, wl_registry},
};
use wayland_protocols_wlr::gamma_control::v1::client::{
    zwlr_gamma_control_manager_v1::ZwlrGammaControlManagerV1,
    zwlr_gamma_control_v1::{self, ZwlrGammaControlV1},
};

#[derive(Clone, Default, Debug, PartialEq)]
pub struct Output {
    pub name: String,
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Channel {
    pub brightness: i32,
    pub contrast: i32,
    // Hundredths: 100 is a gamma of 1.00.
    pub gamma: i32,
}
impl Default for Channel {
    fn default() -> Self {
        Self {
            brightness: 50,
            contrast: 50,
            gamma: 100,
        }
    }
}
/// Same fields as on Windows, without the filter for a single monitor.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Color {
    pub rgb: [Channel; 3],
    // Percent: 50 changes nothing, 0 is grey.
    pub vibrance: i32,
    pub shadows: i32,
    pub midtones: i32,
    pub blacks: i32,
    pub clarity: i32,
    pub highlights: i32,
    pub warmth: i32,
}
impl Default for Color {
    fn default() -> Self {
        Self {
            rgb: Default::default(),
            vibrance: 50,
            shadows: 0,
            midtones: 0,
            blacks: 0,
            clarity: 0,
            highlights: 0,
            warmth: 0,
        }
    }
}
impl Color {
    /// The curves alone change nothing.
    fn flat(&self) -> bool {
        *self
            == Self {
                vibrance: self.vibrance,
                ..Default::default()
            }
    }
}
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    pub monitors: BTreeMap<String, Color>,
    pub presets: Vec<(String, Color)>,
}

// The curve of the Windows app: monotone, with fixed black and white points.
pub fn tone(c: &Color, ch: usize, input: f64) -> f64 {
    let p = c.rgb[ch];
    let gamma = p.gamma.clamp(30, 280) as f64 / 100.;
    let contrast = 1. + (p.contrast.clamp(0, 100) - 50) as f64 / 100.;
    let brightness = (p.brightness.clamp(0, 100) - 50) as f64 / 200.;
    let x = input.powf(1. / gamma);
    let lift = c.shadows.clamp(-100, 100) as f64 * 0.009;
    let light = c.highlights.clamp(-100, 100) as f64 * 0.009;
    let x = x + x * (1. - x) * (lift * (1. - x).powi(2) + light * x * x);
    let x = x + c.blacks.clamp(0, 100) as f64 * 0.023 * x * (1. - x).powi(10);
    let x = x + c.midtones.clamp(-100, 100) as f64 * 0.005 * x * (1. - x);
    let mapped = x + c.clarity.clamp(-100, 100) as f64 * 0.008 * x * (1. - x) * (2. * x - 1.);
    let temp = c.warmth.clamp(-100, 100) as f64 / 500.;
    let gain = 1. - [-temp, 0., temp][ch].max(0.);
    ((mapped - 0.5) * contrast + 0.5 + brightness) * gain
}
pub fn ramp(c: &Color, ch: usize, size: usize) -> Vec<u16> {
    let last = (size.max(2) - 1) as f64;
    (0..size)
        .map(|i| (tone(c, ch, i as f64 / last).clamp(0., 1.) * 65535.).round() as u16)
        .collect()
}
pub fn preset(i: usize) -> Color {
    let (shadows, highlights, warmth, vibrance, gamma) = match i {
        0 => (62, -24, -8, 72, 109),
        1 => (12, -8, 0, 78, 100),
        2 => (35, -20, 0, 62, 103),
        3 => (10, -55, -6, 68, 100),
        _ => (25, -35, 38, 58, 103),
    };
    Color {
        vibrance,
        shadows,
        highlights,
        warmth,
        blacks: if i == 2 { 50 } else { 0 },
        midtones: if i == 2 { 18 } else { 0 },
        clarity: if i == 3 { 64 } else { 0 },
        rgb: [Channel {
            gamma,
            ..Default::default()
        }; 3],
    }
}

// ---------------------------------------------------------------------------
// Wayland

#[derive(Default)]
struct State {
    outputs: Vec<(wl_output::WlOutput, Output)>,
    // Output index, control, ramp size (0 until known), refused.
    controls: BTreeMap<usize, (ZwlrGammaControlV1, u32, bool)>,
    // A monitor came or went since the connection was made.
    stale: bool,
}
impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for State {
    fn event(
        state: &mut Self,
        _: &wl_registry::WlRegistry,
        event: wl_registry::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        state.stale |= match event {
            wl_registry::Event::Global { interface, .. } => interface == "wl_output",
            _ => true,
        };
    }
}
impl Dispatch<ZwlrGammaControlManagerV1, ()> for State {
    fn event(
        _: &mut Self,
        _: &ZwlrGammaControlManagerV1,
        _: <ZwlrGammaControlManagerV1 as Proxy>::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}
impl Dispatch<wl_output::WlOutput, usize> for State {
    fn event(
        state: &mut Self,
        _: &wl_output::WlOutput,
        event: wl_output::Event,
        i: &usize,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        let Some((_, o)) = state.outputs.get_mut(*i) else {
            return;
        };
        match event {
            wl_output::Event::Name { name } => o.name = name,
            wl_output::Event::Geometry { x, y, .. } => (o.x, o.y) = (x, y),
            wl_output::Event::Mode {
                flags: WEnum::Value(f),
                width,
                height,
                ..
            } if f.contains(wl_output::Mode::Current) => (o.width, o.height) = (width, height),
            _ => {}
        }
    }
}
impl Dispatch<ZwlrGammaControlV1, usize> for State {
    fn event(
        state: &mut Self,
        _: &ZwlrGammaControlV1,
        event: zwlr_gamma_control_v1::Event,
        i: &usize,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let Some(c) = state.controls.get_mut(i) {
            match event {
                zwlr_gamma_control_v1::Event::GammaSize { size } => c.1 = size,
                zwlr_gamma_control_v1::Event::Failed => c.2 = true,
                _ => {}
            }
        }
    }
}

struct Wayland {
    queue: EventQueue<State>,
    state: State,
    manager: Option<ZwlrGammaControlManagerV1>,
}
impl Wayland {
    fn connect() -> Result<Self> {
        let conn = Connection::connect_to_env().map_err(err)?;
        let (globals, mut queue) = registry_queue_init::<State>(&conn).map_err(err)?;
        let qh = queue.handle();
        let mut state = State::default();
        for g in globals.contents().clone_list() {
            if g.interface == "wl_output" {
                let i = state.outputs.len();
                let o = globals.registry().bind::<wl_output::WlOutput, _, _>(
                    g.name,
                    g.version.min(4),
                    &qh,
                    i,
                );
                state.outputs.push((o, Output::default()));
            }
        }
        let manager = globals.bind(&qh, 1..=1, ()).ok();
        queue.roundtrip(&mut state).map_err(err)?;
        Ok(Self {
            queue,
            state,
            manager,
        })
    }
    /// Still connected, and to the monitors that there are now.
    fn current(&mut self) -> bool {
        self.queue.roundtrip(&mut self.state).is_ok() && !self.state.stale
    }
    fn set(&mut self, name: &str, color: Option<&Color>) -> Done {
        let i = self
            .state
            .outputs
            .iter()
            .position(|o| o.1.name == name)
            .ok_or("monitor")?;
        let Some(color) = color else {
            // Destroying the control restores the original colours.
            if let Some((c, ..)) = self.state.controls.remove(&i) {
                c.destroy();
                self.queue.roundtrip(&mut self.state).map_err(err)?;
            }
            return Ok(());
        };
        if !self.state.controls.contains_key(&i) {
            let manager = self.manager.as_ref().ok_or(Trouble::Unsupported)?;
            let c = manager.get_gamma_control(&self.state.outputs[i].0, &self.queue.handle(), i);
            self.state.controls.insert(i, (c, 0, false));
            self.queue.roundtrip(&mut self.state).map_err(err)?;
        }
        let (control, size, failed) = &self.state.controls[&i];
        if *failed || *size == 0 {
            let trouble = match failed {
                true => Trouble::Busy,
                false => Trouble::Unsupported,
            };
            control.destroy();
            self.state.controls.remove(&i);
            return Err(trouble);
        }
        let mut file = tempfile::tempfile().map_err(err)?;
        let bytes: Vec<u8> = (0..3)
            .flat_map(|ch| ramp(color, ch, *size as usize))
            .flat_map(u16::to_ne_bytes)
            .collect();
        file.write_all(&bytes).map_err(err)?;
        file.rewind().map_err(err)?;
        control.set_gamma(file.as_fd());
        self.queue.roundtrip(&mut self.state).map_err(err)?;
        if self.state.controls[&i].2 {
            self.state.controls.remove(&i);
            return Err(Trouble::Busy);
        }
        Ok(())
    }
}
/// Ramps through wlr-gamma-control. They vanish with the connection, so the
/// guard has nothing to do here.
#[derive(Default)]
struct Wlr {
    link: Option<Wayland>,
    held: BTreeMap<String, Color>,
}
impl Wlr {
    fn set(&mut self, name: &str, color: Option<&Color>) -> Done {
        match color {
            Some(c) => self.held.insert(name.to_owned(), *c),
            None => self.held.remove(name),
        };
        match &mut self.link {
            // A monitor plugged in later needs a new connection. Without that
            // reason it would only make the other monitors flicker.
            Some(link) => match link.set(name, color) {
                Err(Trouble::Other(_)) if !link.current() => {}
                result => return result,
            },
            None if color.is_none() => return Ok(()),
            None => {}
        }
        self.reopen(name)
    }
    /// The new connection has to set all ramps again.
    fn reopen(&mut self, name: &str) -> Done {
        self.link = None;
        let mut link = Wayland::connect()?;
        let mut result = Ok(());
        for (output, color) in &self.held {
            let one = link.set(output, Some(color));
            if output == name {
                result = one;
            }
        }
        self.link = Some(link);
        result
    }
    fn check(&mut self, name: &str) -> Done {
        let Some(color) = self.held.get(name).copied() else {
            return Ok(());
        };
        if !self.link.as_mut().is_some_and(|l| l.current()) {
            return self.reopen(name);
        }
        let link = self.link.as_mut().ok_or("wayland")?;
        let Some(i) = link.state.outputs.iter().position(|o| o.1.name == name) else {
            // Unplugged for now.
            return Ok(());
        };
        match link.state.controls.get(&i) {
            Some(c) if !c.2 => Ok(()),
            // Another app had the colours or took them.
            _ => {
                link.state.controls.remove(&i);
                link.set(name, Some(&color))
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Every desktop

/// Why the colours or the vibrance are not on the screen.
#[derive(Clone, Debug, PartialEq)]
pub enum Trouble {
    /// Another app holds the ramp.
    Busy,
    /// Another app keeps changing what QUANT sets.
    Contested,
    /// The compositor lets no app do it.
    Unsupported,
    /// The desktop has no way to change the saturation.
    NoVibrance,
    /// Hyprland already runs a screen shader of the user.
    OwnShader,
    /// KWin ignores the profile in HDR.
    Hdr,
    NoKscreen,
    Other(String),
}
impl From<String> for Trouble {
    fn from(e: String) -> Self {
        Self::Other(e)
    }
}
impl From<&str> for Trouble {
    fn from(e: &str) -> Self {
        Self::Other(e.to_owned())
    }
}
impl Trouble {
    fn text(&self, en: bool) -> String {
        let t = |cs: &str, eng: &str| if en { eng } else { cs }.to_owned();
        match self {
            Self::Busy => t(
                "Barvy už řídí jiná aplikace, například gammastep. Nejdřív ji ukonči.",
                "Another app already controls the colours, such as gammastep. Close it first.",
            ),
            Self::Contested => t(
                "Barvy pořád mění jiná aplikace, proto je QUANT nechal být.",
                "Another app keeps changing the colours, so QUANT left them alone.",
            ),
            Self::Unsupported => t(
                "Barvy tohoto monitoru tu aplikace měnit nemohou.",
                "Apps cannot change the colours of this monitor here.",
            ),
            Self::NoVibrance => match desktop::current() {
                Desktop::X11 => t(
                    "Ovladač grafiky tu živost neumí měnit.",
                    "The graphics driver has no vibrance control here.",
                ),
                Desktop::Gnome => t(
                    "GNOME na Waylandu nedovoluje aplikacím měnit živost.",
                    "GNOME on Wayland does not let apps change the vibrance.",
                ),
                Desktop::Sway => t(
                    "Sway nedovoluje aplikacím měnit živost.",
                    "Sway does not let apps change the vibrance.",
                ),
                _ => t(
                    "Tento kompozitor nedovoluje aplikacím měnit živost.",
                    "This compositor does not let apps change the vibrance.",
                ),
            },
            Self::OwnShader => t(
                "Hyprland už používá tvůj shader obrazovky (screen_shader) a živost by ho nahradila.",
                "Hyprland already uses a screen shader of yours (screen_shader), and vibrance would replace it.",
            ),
            Self::Hdr => t(
                "Barvy nejdou měnit, když má monitor zapnuté HDR.",
                "Colours cannot be changed while HDR is on for this monitor.",
            ),
            Self::NoKscreen => t(
                "Chybí program kscreen-doctor. Je v balíčku libkscreen (na Ubuntu libkscreen-bin).",
                "The program kscreen-doctor is missing. It is in the package libkscreen (libkscreen-bin on Ubuntu).",
            ),
            Self::Other(e) => e.clone(),
        }
    }
}
type Done = std::result::Result<(), Trouble>;

/// Runs a small program and returns what it prints. "missing" means that it is
/// not installed.
pub fn ask(argv: &[&str]) -> Result<String> {
    let mut command = Command::new(argv[0]);
    command
        .args(&argv[1..])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    // If QUANT is killed, a change on its way must not arrive after the guard
    // has put the old state back.
    // SAFETY: prctl is async-signal-safe.
    unsafe {
        command.pre_exec(|| {
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);
            Ok(())
        })
    };
    let mut child = command.spawn().map_err(|e| match e.kind() {
        std::io::ErrorKind::NotFound => "missing".to_owned(),
        _ => err(e),
    })?;
    let mut out = child.stdout.take().unwrap();
    let reader = thread::spawn(move || {
        let mut bytes = Vec::new();
        let _ = out.read_to_end(&mut bytes);
        bytes
    });
    let start = Instant::now();
    let status = loop {
        if let Some(status) = child.try_wait().map_err(err)? {
            break status;
        }
        if start.elapsed() > Duration::from_secs(10) {
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!("{}: timeout", argv[0]));
        }
        thread::sleep(Duration::from_millis(5));
    };
    if !status.success() {
        return Err(format!("{}: {status}", argv[0]));
    }
    let bytes = reader.join().unwrap_or_default();
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}

/// What did not work for one monitor. The two parts do not depend on each
/// other.
#[derive(Clone, Debug, Default, PartialEq)]
struct Report {
    curves: Option<Trouble>,
    vibrance: Option<Trouble>,
}
/// The way of this desktop to both parts.
enum Display {
    Hyprland(Wlr, Shader),
    /// Sway and other wlroots-style compositors.
    Wlr(Wlr),
    Gnome(Ramps),
    X11(Ramps, colour_x11::Vibrance),
    Kde(Kde),
}
impl Display {
    fn open() -> Result<Self> {
        Ok(match desktop::current() {
            Desktop::Hyprland => Self::Hyprland(Wlr::default(), Shader::new()),
            Desktop::Sway | Desktop::Wayland => Self::Wlr(Wlr::default()),
            Desktop::Gnome => Self::Gnome(Ramps::open(Server::Gnome)?),
            Desktop::X11 => Self::X11(Ramps::open(Server::X11)?, Default::default()),
            Desktop::Kde => Self::Kde(Kde::new()),
        })
    }
    /// `None` puts the monitor back as it was.
    fn set(&mut self, name: &str, color: Option<&Color>) -> Report {
        // Neutral curves leave the ramp to a night light.
        let curves = color.filter(|c| !c.flat());
        let vibrance = color.map_or(50, |c| c.vibrance);
        // A preset with vibrance still brings its curves.
        let missing = (vibrance != 50).then_some(Trouble::NoVibrance);
        match self {
            Self::Hyprland(w, s) => {
                // The ramp ends by itself, but shows until the next picture.
                if curves.is_some() && w.held.is_empty() {
                    let _ = guard::arm("redraw", vec![guard::Step::Redraw], false);
                }
                let report = Report {
                    curves: w.set(name, curves).err(),
                    vibrance: s.set(name, vibrance).err(),
                };
                if w.held.is_empty() {
                    let _ = guard::undo("redraw");
                }
                report
            }
            Self::Wlr(w) => Report {
                curves: w.set(name, curves).err(),
                vibrance: missing,
            },
            Self::Gnome(r) => Report {
                curves: r.set(name, curves).err(),
                vibrance: missing,
            },
            Self::X11(r, v) => Report {
                curves: r.set(name, curves).err(),
                vibrance: v.set(name, vibrance).err(),
            },
            Self::Kde(k) => Report {
                curves: k.set(name, color).err(),
                vibrance: None,
            },
        }
    }
    /// Puts back what a reloaded configuration, a game or a new monitor
    /// changed. `None` when there is nothing new to say.
    fn check(&mut self, name: &str) -> Option<Report> {
        let (curves, vibrance) = match self {
            Self::Hyprland(w, s) => (w.check(name), s.check()),
            Self::Wlr(w) => (w.check(name), Ok(())),
            Self::Gnome(r) if r.holds(name) => (r.check(name), Ok(())),
            Self::X11(r, v) if r.holds(name) => (r.check(name), v.check(name)),
            Self::X11(_, v) => (Ok(()), v.check(name)),
            // KWin keeps the profile itself.
            Self::Gnome(_) | Self::Kde(_) => return None,
        };
        Some(Report {
            curves: curves.err(),
            vibrance: vibrance.err(),
        })
    }
    /// Whether the vibrance slider does anything for this monitor.
    fn vibrance(&self, name: &str) -> Done {
        match self {
            Self::Hyprland(_, s) => s.available(),
            Self::Wlr(_) | Self::Gnome(_) => Err(Trouble::NoVibrance),
            Self::X11(..) => colour_x11::Vibrance::available(name),
            Self::Kde(_) => Kde::available(name),
        }
    }
    /// A dragged slider only needs its last position.
    fn pause(&self) -> Duration {
        Duration::from_millis(match self {
            // Every change starts a program and saves KWin's settings.
            Self::Kde(_) => 200,
            Self::Hyprland(..) => 30,
            _ => 15,
        })
    }
}

pub fn outputs() -> Vec<Output> {
    if std::env::var_os("WAYLAND_DISPLAY").is_some() {
        Wayland::connect()
            .map(|w| w.state.outputs.into_iter().map(|o| o.1).collect())
            .unwrap_or_default()
    } else {
        X11::connect().and_then(|x| x.outputs()).unwrap_or_default()
    }
}

enum Order {
    Set(String, Option<Color>),
    /// Asks whether the monitor can change its vibrance.
    Ask(String),
    /// Something changed on the desktop.
    Check,
}
enum Answer {
    Report(String, Report),
    Vibrance(String, Done),
}
/// Some ways end with their connection and others need watching, so one thread
/// owns them all.
struct Keeper {
    tx: mpsc::Sender<Order>,
    answers: mpsc::Receiver<Answer>,
}
impl Keeper {
    fn start() -> Self {
        let (tx, rx) = mpsc::channel::<Order>();
        let (say, answers) = mpsc::channel();
        let again = tx.clone();
        thread::spawn(move || {
            if desktop::current() == Desktop::Hyprland {
                vibrance::watch(move || again.send(Order::Check).is_ok());
            }
            keep(rx, move |a| {
                let _ = say.send(a);
            });
        });
        Self { tx, answers }
    }
}
/// A monitor with colours of QUANT.
struct Shown {
    color: Color,
    report: Report,
    /// When to try once more, and how long to wait after that.
    again: Option<(Instant, Duration)>,
}
impl Shown {
    /// A desktop that is still starting and a monitor that is not plugged in
    /// fail for now.
    fn new(color: Color, report: Report, pause: Duration) -> Self {
        let passing = [&report.curves, &report.vibrance]
            .iter()
            .any(|t| matches!(t, Some(Trouble::Other(_))));
        Self {
            color,
            report,
            again: passing.then(|| (Instant::now() + pause, pause)),
        }
    }
}
fn keep(rx: mpsc::Receiver<Order>, say: impl Fn(Answer)) {
    const PAUSE: Duration = Duration::from_secs(3);
    let mut display = Display::open();
    let mut shown: BTreeMap<String, Shown> = BTreeMap::new();
    loop {
        // As on Windows, look every few seconds while a colour is on.
        let first = if shown.is_empty() {
            match rx.recv() {
                Ok(order) => order,
                Err(_) => return,
            }
        } else {
            match rx.recv_timeout(PAUSE) {
                Ok(order) => order,
                Err(mpsc::RecvTimeoutError::Timeout) => Order::Check,
                Err(_) => return,
            }
        };
        if display.is_err() {
            display = Display::open();
        }
        if let (Order::Set(..), Ok(d)) = (&first, &display) {
            thread::sleep(d.pause());
        }
        let mut latest = BTreeMap::new();
        let mut check = false;
        for order in std::iter::once(first).chain(rx.try_iter()) {
            match order {
                Order::Set(name, color) => {
                    latest.insert(name, color);
                }
                Order::Ask(name) => {
                    let able = match &display {
                        Ok(d) => d.vibrance(&name),
                        Err(e) => Err(e.clone().into()),
                    };
                    say(Answer::Vibrance(name, able));
                }
                Order::Check => check = true,
            }
        }
        for (name, color) in latest {
            let report = match &mut display {
                Ok(d) => d.set(&name, color.as_ref()),
                Err(e) => Report {
                    curves: Some(e.clone().into()),
                    vibrance: None,
                },
            };
            if let Some(color) = color {
                shown.insert(name.clone(), Shown::new(color, report.clone(), PAUSE));
            } else {
                shown.remove(&name);
            }
            say(Answer::Report(name, report));
        }
        if let (true, Ok(d)) = (check, &mut display) {
            for (name, held) in &mut shown {
                if let Some((time, pause)) = held.again {
                    if Instant::now() >= time {
                        let report = d.set(name, Some(&held.color));
                        // On KDE every try starts a program.
                        let pause = match d {
                            Display::Kde(_) => (pause * 2).min(PAUSE * 20),
                            _ => pause,
                        };
                        *held = Shown::new(held.color, report.clone(), pause);
                        say(Answer::Report(name.clone(), report));
                    }
                    continue;
                }
                let old = &mut held.report;
                let Some(mut new) = d.check(name) else {
                    continue;
                };
                // What was given up stays so until the next change.
                for (new, old) in [
                    (&mut new.curves, &old.curves),
                    (&mut new.vibrance, &old.vibrance),
                ] {
                    if matches!(old, Some(Trouble::Contested | Trouble::NoVibrance)) {
                        *new = old.clone();
                    }
                }
                if new != *old {
                    *old = new.clone();
                    say(Answer::Report(name.clone(), new));
                }
            }
        }
    }
}

#[derive(Default)]
pub struct Panel {
    outputs: Option<Vec<Output>>,
    keeper: Option<Keeper>,
    /// Until when an answer of the keeper is expected.
    waiting: Option<Instant>,
    reports: BTreeMap<String, Report>,
    /// Which monitors can change their vibrance, once known.
    able: BTreeMap<String, Option<Done>>,
    monitor: usize,
    channel: usize,
    name: String,
}
impl Panel {
    /// Put saved colours back when the app starts.
    pub fn restore(&mut self, s: &Settings) {
        for (name, color) in &s.monitors {
            if *color != Color::default() {
                self.send(Order::Set(name.clone(), Some(*color)));
            }
        }
    }
    fn send(&mut self, order: Order) {
        if cfg!(test) {
            return;
        }
        self.waiting = Some(Instant::now() + Duration::from_secs(3));
        let _ = self.keeper.get_or_insert_with(Keeper::start).tx.send(order);
    }
    fn listen(&mut self, ui: &Ui) {
        let answers: Vec<Answer> = match &self.keeper {
            Some(k) => k.answers.try_iter().collect(),
            None => Vec::new(),
        };
        for answer in answers {
            match answer {
                Answer::Report(name, report) => {
                    self.reports.insert(name, report);
                }
                Answer::Vibrance(name, able) => {
                    self.able.insert(name, Some(able));
                }
            }
        }
        if self.waiting.is_some_and(|t| Instant::now() < t) {
            ui.ctx().request_repaint_after(Duration::from_millis(100));
        }
    }

    pub fn ui(&mut self, ui: &mut Ui, en: bool, s: &mut Settings) {
        let t = |cs: &'static str, eng: &'static str| tr(en, cs, eng);
        self.listen(ui);
        let list = self
            .outputs
            .get_or_insert_with(|| if cfg!(test) { Vec::new() } else { outputs() })
            .clone();
        let Some(out) = list.get(self.monitor).or(list.first()).cloned() else {
            ui.colored_label(RED, t("Žádný monitor", "No monitor"));
            if ui.button(t("Obnovit", "Refresh")).clicked() {
                self.outputs = None;
                self.able.clear();
            }
            return;
        };
        let label = |o: &Output| format!("{} · {}×{}", o.name, o.width, o.height);
        ui.horizontal(|ui| {
            ComboBox::from_id_salt("colour-monitor")
                .width(240.)
                .selected_text(label(&out))
                .show_ui(ui, |ui| {
                    for (i, o) in list.iter().enumerate() {
                        ui.selectable_value(&mut self.monitor, i, label(o));
                    }
                });
            if ui.button(t("Obnovit", "Refresh")).clicked() {
                self.outputs = None;
                self.able.clear();
            }
        });
        if !self.able.contains_key(&out.name) {
            self.able.insert(out.name.clone(), None);
            self.send(Order::Ask(out.name.clone()));
        }
        let able = self.able[&out.name].clone();
        // A profile must not carry what this monitor cannot show.
        let fit = |c: Color| match able {
            Some(Err(_)) => Color { vibrance: 50, ..c },
            _ => c,
        };
        let before = s.monitors.get(&out.name).copied().unwrap_or_default();
        let mut c = before;
        ui.horizontal_wrapped(|ui| {
            if ui.button(t("Výchozí", "Default")).clicked() {
                c = Color::default();
            }
            for (i, l) in [
                t("Stíny", "Shadows"),
                t("Živé", "Vivid"),
                t("Tmavé hry", "Dark games"),
                t("Jasné", "Bright scenes"),
                t("Teplé", "Warm"),
            ]
            .into_iter()
            .enumerate()
            {
                let preset = fit(preset(i));
                if ui.selectable_label(c == preset, l).clicked() {
                    c = preset;
                }
            }
            let mut remove = None;
            for (i, (name, saved)) in s.presets.iter().enumerate() {
                let saved = fit(*saved);
                let r = ui
                    .selectable_label(c == saved, name)
                    .on_hover_text(t("Pravým tlačítkem smažeš", "Right-click to delete"));
                if r.clicked() {
                    c = saved;
                }
                if r.secondary_clicked() {
                    remove = Some(i);
                }
            }
            if let Some(i) = remove {
                s.presets.remove(i);
            }
        });
        ui.separator();
        ui.add_enabled(
            matches!(able, Some(Ok(()))),
            Slider::new(&mut c.vibrance, 0..=100).text(t("Živost", "Vibrance")),
        );
        if let Some(Err(e)) = &able {
            ui.colored_label(MUTED, e.text(en));
        }
        for (v, l, low) in [
            (&mut c.shadows, t("Stíny", "Shadows"), -100),
            (&mut c.blacks, t("Nejtmavší místa", "Darkest areas"), 0),
            (&mut c.midtones, t("Střední tóny", "Midtones"), -100),
            (&mut c.highlights, t("Světla", "Highlights"), -100),
            (&mut c.clarity, t("Výraznost", "Clarity"), -100),
            (&mut c.warmth, t("Teplota", "Warmth"), -100),
        ] {
            ui.add(Slider::new(v, low..=100).text(l));
        }
        ui.separator();
        ui.horizontal(|ui| {
            for (i, l) in [t("Vše", "All"), "R", "G", "B"].into_iter().enumerate() {
                ui.selectable_value(&mut self.channel, i, l);
            }
        });
        let old = c.rgb[self.channel.saturating_sub(1)];
        let mut new = old;
        ui.add(Slider::new(&mut new.brightness, 0..=100).text(t("Jas", "Brightness")));
        ui.add(Slider::new(&mut new.contrast, 0..=100).text(t("Kontrast", "Contrast")));
        ui.add(
            Slider::new(&mut new.gamma, 30..=280)
                .text("Gamma")
                .custom_formatter(|v, _| format!("{:.2}", v / 100.)),
        );
        edit(&mut c, self.channel, old, new);
        if c != before {
            self.reports.remove(&out.name);
            let neutral = c == Color::default();
            if neutral {
                s.monitors.remove(&out.name);
            } else {
                s.monitors.insert(out.name.clone(), c);
            }
            self.send(Order::Set(out.name.clone(), (!neutral).then_some(c)));
        }
        ui.horizontal(|ui| {
            ui.add(
                TextEdit::singleline(&mut self.name)
                    .margin(eframe::egui::Margin::symmetric(9, 7))
                    .desired_width(160.)
                    .hint_text(t("Název profilu", "Profile name")),
            );
            let name = self.name.trim().to_owned();
            if ui
                .add_enabled(
                    !name.is_empty(),
                    Button::new(t("Uložit profil", "Save profile")),
                )
                .clicked()
            {
                s.presets.retain(|p| p.0 != name);
                s.presets.push((name, c));
                self.name.clear();
            }
        });
        if let Some(r) = self.reports.get(&out.name) {
            let vibrance = r.vibrance.as_ref().filter(|v| {
                // The slider says it already.
                r.curves.as_ref() != Some(v) && able.as_ref().is_none_or(|a| a.is_ok())
            });
            for e in r.curves.iter().chain(vibrance) {
                ui.colored_label(RED, e.text(en));
            }
        }
        ui.colored_label(
            MUTED,
            t(
                "Barvy platí, dokud QUANT běží. Pak se vrátí původní.",
                "Colours apply while QUANT is running. Then the earlier ones return.",
            ),
        );
        if let Some(note) = note(desktop::current(), en) {
            ui.colored_label(MUTED, note);
        }
    }
}
/// What is special on a desktop.
fn note(desktop: Desktop, en: bool) -> Option<&'static str> {
    Some(match desktop {
        Desktop::Hyprland => tr(
            en,
            "Živost je vidět i na snímcích celého monitoru, kurzor ale většinou nemění.",
            "Vibrance also shows in screenshots of the whole monitor, but usually not on the cursor.",
        ),
        Desktop::Kde => tr(
            en,
            "KDE dostane barvy jako barevný profil monitoru. Tvůj vlastní profil se pak vrátí.",
            "KDE gets the colours as a colour profile for the monitor. A profile of yours returns afterwards.",
        ),
        _ => return None,
    })
}

/// "All" links only the property that was moved and keeps the other channels.
fn edit(c: &mut Color, channel: usize, old: Channel, new: Channel) {
    for (i, p) in c.rgb.iter_mut().enumerate() {
        if channel != 0 && i + 1 != channel {
            continue;
        }
        if old.gamma != new.gamma {
            p.gamma = new.gamma;
        }
        if old.brightness != new.brightness {
            p.brightness = new.brightness;
        }
        if old.contrast != new.contrast {
            p.contrast = new.contrast;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ramps_are_neutral_and_monotone() {
        let flat = ramp(&Color::default(), 0, 1024);
        assert_eq!((flat[0], flat[1023]), (0, 65535));
        assert!((flat[512] as i32 - 32800).abs() < 40);
        for i in 0..5 {
            for ch in 0..3 {
                let r = ramp(&preset(i), ch, 256);
                assert!(r.windows(2).all(|w| w[0] <= w[1]), "preset {i}");
            }
        }
    }

    #[test]
    fn all_channels_keep_their_differences() {
        let mut c = Color::default();
        c.rgb[1].contrast = 70;
        let old = c.rgb[0];
        edit(&mut c, 0, old, Channel { gamma: 150, ..old });
        assert_eq!(c.rgb.map(|p| p.gamma), [150; 3]);
        assert_eq!(c.rgb[1].contrast, 70);
        let old = c.rgb[2];
        edit(
            &mut c,
            3,
            old,
            Channel {
                brightness: 10,
                ..old
            },
        );
        assert_eq!(c.rgb.map(|p| p.brightness), [50, 50, 10]);
    }

    #[test]
    fn older_settings_keep_a_neutral_vibrance() {
        let s: Settings = serde_json::from_str(
            r#"{"monitors":{"DP-1":{"warmth":10}},"presets":[["Game",{"shadows":5}]]}"#,
        )
        .unwrap();
        assert_eq!(
            (s.monitors["DP-1"].vibrance, s.presets[0].1.vibrance),
            (50, 50)
        );
        assert!(!s.monitors["DP-1"].flat());
        let c = Color {
            vibrance: 80,
            ..Default::default()
        };
        assert!(c.flat() && c != Color::default());
        let text = serde_json::to_string(&c).unwrap();
        assert_eq!(serde_json::from_str::<Color>(&text).unwrap(), c);
    }
    /// What programs can read back. A wlr-gamma-control ramp is not part of it.
    fn shown(output: &str) -> String {
        let ramp = |server| {
            Ok(format!(
                "{:?}",
                super::super::ramps::tests::shown(server, output)
            ))
        };
        match desktop::current() {
            Desktop::Hyprland => ask(&["hyprctl", "getoption", "decoration:screen_shader"])
                .map(|t| t.replace("[[EMPTY]]", "").replace("true", "false")),
            Desktop::Kde => ask(&["kscreen-doctor", "-o"]).map(|t| {
                let colour = |l: &&str| l.contains("olor") || l.contains("ICC");
                t.lines().filter(colour).collect()
            }),
            Desktop::Gnome => ramp(Server::Gnome),
            Desktop::X11 => ramp(Server::X11),
            _ => Ok(String::new()),
        }
        .unwrap()
    }

    /// A small QUANT without a window. Takes lines like `set 1 80 DP-1`
    /// (preset or -, vibrance, monitor), `default DP-1` and `end`, and prints
    /// the answers. The end of the input ends it without `finish`.
    #[test]
    #[ignore = "Changes the colours; the test below and people drive it"]
    fn driver() {
        use std::io::BufRead;
        let keeper = Keeper::start();
        for line in std::io::stdin().lock().lines().map_while(|l| l.ok()) {
            let words: Vec<&str> = line.split(' ').collect();
            let order = match words[..] {
                ["set", i, vibrance, name] => {
                    let color = i.parse().map_or(Color::default(), preset);
                    let vibrance = vibrance.parse().unwrap();
                    Order::Set(name.into(), Some(Color { vibrance, ..color }))
                }
                ["default", name] => Order::Set(name.into(), None),
                ["ask", name] => Order::Ask(name.into()),
                _ => break,
            };
            keeper.tx.send(order).unwrap();
            match keeper
                .answers
                .recv_timeout(Duration::from_secs(60))
                .unwrap()
            {
                Answer::Report(name, r) => println!("{name}: {r:?}"),
                Answer::Vibrance(name, r) => println!("{name}: {r:?}"),
            }
        }
        guard::finish();
    }

    /// `QUANT_GUARD=path/to/quant-linux cargo test -- --ignored colours_return`
    #[test]
    #[ignore = "Changes and restores the colours of the first monitor"]
    fn colours_return_after_default_exit_and_kill() {
        use std::io::{BufRead, BufReader};
        let name = outputs().remove(0).name;
        let before = shown(&name);
        for end in ["default", "end", "kill"] {
            let mut child = Command::new(std::env::current_exe().unwrap())
                .args(["--ignored", "--nocapture", "--exact"])
                .arg("linux_app::colour::tests::driver")
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap();
            let mut input = child.stdin.take().unwrap();
            let mut output = BufReader::new(child.stdout.take().unwrap()).lines();
            let mut answer = || {
                let found = output.find(|l| l.as_ref().unwrap().contains("Report {"));
                found.unwrap().unwrap()
            };
            for order in ["set 1 80", "set 2 50", "set 1 20"] {
                writeln!(input, "{order} {name}").unwrap();
                println!("{end}, {order}: {}", answer());
            }
            if !matches!(desktop::current(), Desktop::Sway | Desktop::Wayland) {
                assert_ne!(shown(&name), before);
            }
            match end {
                "default" => {
                    writeln!(input, "default {name}").unwrap();
                    println!("{end}: {}", answer());
                    assert_eq!(shown(&name), before, "{end}");
                }
                "kill" => child.kill().unwrap(),
                _ => {}
            }
            drop(input);
            child.wait().unwrap();
            // The guard may still be at work after a kill.
            let start = Instant::now();
            while shown(&name) != before && start.elapsed() < Duration::from_secs(20) {
                thread::sleep(Duration::from_millis(200));
            }
            assert_eq!(shown(&name), before, "{end}");
            println!("{end}: as before");
        }
    }
}
