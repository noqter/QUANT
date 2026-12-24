//! A real extra monitor for Virtual Display.
//!
//! Hyprland and sway add a monitor that exists only in the compositor when
//! told to over their socket. It would stay after a crash, so the display
//! guard knows how to remove it before it is made. KDE Plasma and GNOME add
//! one through the ScreenCast portal after the user agreed in the desktop's
//! own dialog; it lives only as long as our connection to the portal.
use super::{
    MUTED,
    colour::Output,
    connect::Settings,
    desktop::{self, Desktop},
    grab::{self, Grabber},
    guard, screen, tr,
};
use eframe::egui::{ComboBox, Context, Ui};
use quant::engine::{self, Result, err};
use serde::{Deserialize, Serialize};
use serde_json::Value as Json;
use std::{
    collections::HashMap,
    io::{ErrorKind, Read, Write},
    os::{
        fd::{AsRawFd, OwnedFd},
        unix::{net::UnixStream, process::CommandExt},
    },
    path::PathBuf,
    process::{ChildStdout, Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU32, Ordering::SeqCst},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};
use zbus::{
    blocking::{Connection, Proxy},
    zvariant::{OwnedObjectPath, OwnedValue, Value},
};

type Size = [i32; 2];
const SIZES: [Size; 3] = [[1280, 720], [1920, 1080], [1080, 1920]];
/// How long one answer of the compositor may take.
const ANSWER: Duration = Duration::from_secs(5);

/// Only the sizes offered here are ever asked for, whatever the file says.
fn known_size(size: Size) -> Size {
    if SIZES.contains(&size) {
        size
    } else {
        SIZES[0]
    }
}

// ---------------------------------------------------------------------------
// Hyprland

/// A compositor that is gone took its monitors with it.
fn connect(path: PathBuf) -> Result<Option<UnixStream>> {
    match UnixStream::connect(&path) {
        Ok(s) => {
            s.set_read_timeout(Some(ANSWER)).map_err(err)?;
            s.set_write_timeout(Some(ANSWER)).map_err(err)?;
            Ok(Some(s))
        }
        Err(e) if matches!(e.kind(), ErrorKind::NotFound | ErrorKind::ConnectionRefused) => {
            Ok(None)
        }
        Err(e) => Err(err(e)),
    }
}
fn hyprland_socket(name: &str) -> Result<Option<UnixStream>> {
    let var = |n| std::env::var_os(n).ok_or(n);
    let folder = PathBuf::from(var("XDG_RUNTIME_DIR")?)
        .join("hypr")
        .join(var("HYPRLAND_INSTANCE_SIGNATURE")?);
    connect(folder.join(name))
}
fn hyprland(request: &str) -> Result<Option<String>> {
    let Some(mut socket) = hyprland_socket(".socket.sock")? else {
        return Ok(None);
    };
    socket.write_all(request.as_bytes()).map_err(err)?;
    let mut answer = Vec::new();
    socket.read_to_end(&mut answer).map_err(err)?;
    Ok(Some(String::from_utf8_lossy(&answer).trim().to_owned()))
}
fn hyprland_ok(request: &str) -> Result<()> {
    match hyprland(request)?.as_deref() {
        Some("ok") => Ok(()),
        answer => Err(format!("Hyprland: {}", answer.unwrap_or("no answer"))),
    }
}
/// The names in the answer to `monitors all` or `get_outputs`.
fn names(json: &str) -> Result<Vec<String>> {
    let list: Vec<Json> = serde_json::from_str(json).map_err(err)?;
    Ok(list
        .iter()
        .filter_map(|m| m["name"].as_str().map(str::to_owned))
        .collect())
}
fn free_name(taken: &[String]) -> String {
    (1..)
        .map(|n| format!("QUANT-{n}"))
        .find(|n| !taken.contains(n))
        .unwrap()
}
/// The rule beats the user's own catch-all rule, which could pick another
/// size or scale. It is worded for the Lua and for the older kind of config.
fn hyprland_rules(name: &str, [w, h]: Size) -> [String; 2] {
    [
        format!(
            "/eval hl.monitor({{output=\"{name}\",mode=\"{w}x{h}@60\",position=\"auto\",scale=\"1\"}})"
        ),
        format!("/keyword monitor {name},{w}x{h}@60,auto,1"),
    ]
}
fn hyprland_size(name: &str, size: Size) -> Result<()> {
    let [lua, older] = hyprland_rules(name, size);
    // Each kind of config refuses the other request without doing anything.
    hyprland_ok(&lua).or_else(|e| hyprland_ok(&older).map_err(|_| e))
}

/// Hears when Hyprland has read its config again, which makes it forget the
/// rule for our monitor. The user's own later changes are left alone.
struct Reloads {
    socket: UnixStream,
    text: Vec<u8>,
}
impl Reloads {
    fn open() -> Option<Self> {
        let socket = hyprland_socket(".socket2.sock").ok()??;
        socket.set_nonblocking(true).ok()?;
        let text = Vec::new();
        Some(Self { socket, text })
    }
    fn any(&mut self) -> bool {
        let mut chunk = [0u8; 4096];
        while let Ok(n @ 1..) = self.socket.read(&mut chunk) {
            self.text.extend_from_slice(&chunk[..n]);
        }
        reloaded(&mut self.text)
    }
}
/// Takes the whole lines out of `text` and looks for a reload in them.
fn reloaded(text: &mut Vec<u8>) -> bool {
    let end = text.iter().rposition(|b| *b == b'\n').map_or(0, |i| i + 1);
    let lines: Vec<u8> = text.drain(..end).collect();
    let mut lines = lines.split(|b| *b == b'\n');
    lines.any(|l| l.starts_with(b"configreloaded>>"))
}

// ---------------------------------------------------------------------------
// sway

const COMMAND: u32 = 0;
const GET_OUTPUTS: u32 = 3;

fn sway_message(kind: u32, text: &str) -> Vec<u8> {
    let mut m = b"i3-ipc".to_vec();
    m.extend((text.len() as u32).to_ne_bytes());
    m.extend(kind.to_ne_bytes());
    m.extend(text.as_bytes());
    m
}
/// Speaks to sway directly: a helper program could still add the monitor
/// after QUANT and its guard have ended.
fn sway(kind: u32, text: &str) -> Result<Option<String>> {
    let path = std::env::var_os("SWAYSOCK").ok_or("SWAYSOCK")?;
    let Some(mut socket) = connect(path.into())? else {
        return Ok(None);
    };
    socket.write_all(&sway_message(kind, text)).map_err(err)?;
    let mut head = [0u8; 14];
    socket.read_exact(&mut head).map_err(err)?;
    let length = u32::from_ne_bytes([head[6], head[7], head[8], head[9]]);
    let mut answer = Vec::new();
    let mut body = socket.take(length.min(4 << 20) as u64);
    body.read_to_end(&mut answer).map_err(err)?;
    Ok(Some(String::from_utf8_lossy(&answer).into_owned()))
}
fn sway_ok(command: &str) -> Result<()> {
    sway_result(&sway(COMMAND, command)?.ok_or("sway")?)
}
fn sway_result(answer: &str) -> Result<()> {
    let list: Vec<Json> = serde_json::from_str(answer).map_err(err)?;
    match list.iter().find(|r| r["success"] != true) {
        None => Ok(()),
        Some(r) => Err(format!("sway: {}", r["error"].as_str().unwrap_or("error"))),
    }
}
fn sway_outputs() -> Result<Option<Vec<String>>> {
    sway(GET_OUTPUTS, "")?.map(|a| names(&a)).transpose()
}
/// The first monitor added after `before` was noted. sway counts upwards and
/// never uses a number twice; `WL-` and `X11-` are for sway inside a window.
fn added(before: &[String], now: &[String]) -> Option<String> {
    now.iter()
        .filter(|n| !before.contains(n))
        .filter_map(|n| {
            let number = ["HEADLESS-", "WL-", "X11-"]
                .iter()
                .find_map(|p| n.strip_prefix(p))?;
            Some((number.parse::<u32>().ok()?, n))
        })
        .min()
        .map(|(_, n)| n.clone())
}

// ---------------------------------------------------------------------------
// Removing

/// A monitor that QUANT added, or is about to add.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub enum Ours {
    Hyprland(String),
    Sway(String),
    /// sway picks the name itself. Until QUANT has read it, the monitors that
    /// were there before tell ours from everybody else's.
    SwayNext(Vec<String>),
}
impl Ours {
    /// Safe to repeat: a monitor that is gone already is fine.
    pub fn remove(&self) -> Result<()> {
        let name = match self {
            Self::Hyprland(name) => {
                return match hyprland(&format!("/output remove {name}"))?.as_deref() {
                    None | Some("ok" | "output not found") => Ok(()),
                    Some(e) => Err(format!("Hyprland: {e}")),
                };
            }
            Self::Sway(name) => {
                let there = sway_outputs()?.is_some_and(|l| l.contains(name));
                there.then(|| name.clone())
            }
            Self::SwayNext(before) => sway_outputs()?.and_then(|now| added(before, &now)),
        };
        name.map_or(Ok(()), |n| sway_ok(&format!("output {n} unplug")))
    }
}

/// True once QUANT is closing. Held while a monitor is being added, so one is
/// never added behind the back of the closing guard.
static CLOSED: Mutex<bool> = Mutex::new(false);
/// Call before `guard::finish`.
pub fn close() {
    *CLOSED.lock().unwrap() = true;
}

/// Removes the monitor together with itself.
struct Added {
    key: String,
    name: String,
}
impl Added {
    fn new(desktop: Desktop, size: Size) -> Result<Self> {
        static COUNT: AtomicU32 = AtomicU32::new(0);
        let closed = CLOSED.lock().unwrap();
        if *closed {
            return Err("closing".into());
        }
        // A key of its own: an earlier display may still be on its way out.
        let mut new = Self {
            key: format!("virtual-display-{}", COUNT.fetch_add(1, SeqCst)),
            name: String::new(),
        };
        if desktop == Desktop::Hyprland {
            let list = hyprland("j/monitors all")?.ok_or("Hyprland")?;
            let name = free_name(&names(&list)?);
            new.arm(Ours::Hyprland(name.clone()))?;
            hyprland_size(&name, size)?;
            if let Err(e) = hyprland_ok(&format!("/output create headless {name}")) {
                // Whatever has this name now is not ours.
                let _ = guard::arm(&new.key, Vec::new(), false);
                return Err(e);
            }
            new.name = name;
        } else {
            let before = sway_outputs()?.ok_or("sway")?;
            new.arm(Ours::SwayNext(before.clone()))?;
            sway_ok("create_output")?;
            let start = Instant::now();
            new.name = loop {
                let now = sway_outputs()?.ok_or("sway")?;
                if let Some(name) = added(&before, &now) {
                    break name;
                }
                if start.elapsed() > ANSWER {
                    return Err("sway: create_output".into());
                }
                thread::sleep(Duration::from_millis(20));
            };
            new.arm(Ours::Sway(new.name.clone()))?;
            let ([w, h], name) = (size, &new.name);
            sway_ok(&format!(
                "output {name} enable mode --custom {w}x{h}@60Hz scale 1 transform normal"
            ))?;
        }
        Ok(new)
    }
    fn arm(&self, ours: Ours) -> Result<()> {
        guard::arm(&self.key, vec![guard::Step::Display(ours)], false)
    }
}
impl Drop for Added {
    fn drop(&mut self) {
        let _ = guard::undo(&self.key);
    }
}

// ---------------------------------------------------------------------------
// The ScreenCast portal

const PORTAL: &str = "org.freedesktop.portal.Desktop";
const PORTAL_PATH: &str = "/org/freedesktop/portal/desktop";
const VIRTUAL: u32 = 4;
const CURSOR_IN_PICTURE: u32 = 2;

fn portal<'a>(bus: &Connection) -> Result<Proxy<'a>> {
    let name = "org.freedesktop.portal.ScreenCast";
    Proxy::new(bus, PORTAL, PORTAL_PATH, name).map_err(err)
}

/// Closing it also ends the threads that still listen on it.
struct Bus(Connection);
impl Drop for Bus {
    fn drop(&mut self) {
        let _ = self.0.clone().close();
    }
}
/// One open session. The desktop removes the display when it ends, and it
/// ends with the bus connection, whatever happens to QUANT.
struct Session {
    bus: Bus,
    path: OwnedObjectPath,
    gone: Arc<AtomicBool>,
}
impl Drop for Session {
    fn drop(&mut self) {
        let session = "org.freedesktop.portal.Session";
        let bus = &self.bus.0;
        let _ = bus.call_method(Some(PORTAL), &self.path, Some(session), "Close", &());
    }
}

type Options<'a> = HashMap<&'a str, Value<'a>>;
/// Calls a portal method and waits for the user's answer or for `live` to end.
fn request<'a>(
    bus: &Connection,
    live: &AtomicBool,
    en: bool,
    mut options: Options<'a>,
    call: impl FnOnce(&Proxy, Options<'a>) -> zbus::Result<OwnedObjectPath>,
) -> Result<HashMap<String, OwnedValue>> {
    static COUNT: AtomicU32 = AtomicU32::new(0);
    let token = format!("quant_display{}", COUNT.fetch_add(1, SeqCst));
    let own = bus.unique_name().ok_or("D-Bus")?.to_string();
    let own = own.trim_start_matches(':').replace('.', "_");
    let path = format!("{PORTAL_PATH}/request/{own}/{token}");
    let request = "org.freedesktop.portal.Request";
    let answer = Proxy::new(bus, PORTAL, path.clone(), request).map_err(err)?;
    let signals = answer.receive_signal("Response").map_err(err)?;
    options.insert("handle_token", Value::from(token));
    call(&portal(bus)?, options).map_err(err)?;
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        let _ = tx.send(signals.into_iter().next());
    });
    let start = Instant::now();
    let message = loop {
        match rx.recv_timeout(Duration::from_millis(100)) {
            Ok(m) => break m.ok_or("D-Bus")?,
            Err(_) if live.load(SeqCst) && start.elapsed() < Duration::from_secs(180) => {}
            Err(_) => {
                // Takes the dialog away.
                let _ = answer.call_method("Close", &());
                return Err(tr(
                    en,
                    "Plocha nový monitor nepovolila včas.",
                    "The desktop did not allow the new display in time.",
                )
                .into());
            }
        }
    };
    let (code, results): (u32, HashMap<String, OwnedValue>) =
        message.body().deserialize().map_err(err)?;
    if code != 0 {
        return Err(tr(
            en,
            "Nový monitor nebyl v dialogu plochy povolen.",
            "The new display was not allowed in the desktop's dialog.",
        )
        .into());
    }
    Ok(results)
}

/// The PipeWire node and, when the desktop says so, the size of the picture.
fn first_stream(results: &HashMap<String, OwnedValue>) -> Option<(u32, Option<Size>)> {
    let streams = results.get("streams")?.try_clone().ok()?;
    let streams: Vec<(u32, HashMap<String, OwnedValue>)> = streams.try_into().ok()?;
    let (node, about) = streams.into_iter().next()?;
    let size = about
        .get("size")
        .and_then(|s| s.try_clone().ok()?.try_into().ok())
        .map(|(w, h): (i32, i32)| [w, h])
        .filter(|s| s.iter().all(|n| (1..=16384).contains(n)));
    Some((node, size))
}

/// Asks the desktop for a display. Returns its stream and an open PipeWire
/// connection to it.
fn ask_desktop(live: &AtomicBool, en: bool) -> Result<(Session, u32, Option<Size>, OwnedFd)> {
    let bus = Connection::session().map_err(err)?;
    let owner = Bus(bus.clone());
    let cursor = portal(&bus)?
        .get_property::<u32>("AvailableCursorModes")
        .unwrap_or(0)
        & CURSOR_IN_PICTURE;
    let options = Options::from([("session_handle_token", Value::from("quant_display"))]);
    let made = request(&bus, live, en, options, |p, o| {
        p.call("CreateSession", &(o,))
    })?;
    let path: String = made
        .get("session_handle")
        .and_then(|v| v.try_clone().ok()?.try_into().ok())
        .ok_or("ScreenCast")?;
    let session = Session {
        path: path.try_into().map_err(err)?,
        gone: Arc::new(AtomicBool::new(false)),
        bus: owner,
    };
    let name = "org.freedesktop.portal.Session";
    let closed = Proxy::new(&bus, PORTAL, session.path.clone(), name)
        .and_then(|p| p.receive_signal("Closed"))
        .map_err(err)?;
    let gone = session.gone.clone();
    thread::spawn(move || {
        closed.into_iter().next();
        gone.store(true, SeqCst);
    });
    let mut options = Options::from([
        ("types", Value::from(VIRTUAL)),
        ("multiple", Value::from(false)),
    ]);
    if cursor != 0 {
        options.insert("cursor_mode", Value::from(cursor));
    }
    request(&bus, live, en, options, |p, o| {
        p.call("SelectSources", &(&session.path, o))
    })?;
    let started = request(&bus, live, en, Options::new(), |p, o| {
        p.call("Start", &(&session.path, "", o))
    })?;
    let (node, size) = first_stream(&started).ok_or("ScreenCast")?;
    let fd: zbus::zvariant::OwnedFd = portal(&bus)?
        .call("OpenPipeWireRemote", &(&session.path, Options::new()))
        .map_err(err)?;
    Ok((session, node, size, fd.into()))
}

/// `size` is what to ask for; GNOME makes the monitor as large as the reader
/// wants it. `known` is the size of a monitor that has one already.
fn gstreamer_args(source: &[String], size: Size, known: Option<Size>) -> Vec<String> {
    let [w, h] = known.unwrap_or(size);
    let (width, height) = grab::fit(w as u32, h as u32);
    let mut a = vec!["-q".to_owned(), "pipewiresrc".into()];
    a.extend_from_slice(source);
    // The last picture is repeated now and then while nothing changes.
    a.extend(["do-timestamp=true", "keepalive-time=1000", "!"].map(String::from));
    if known.is_none() {
        a.push(format!(
            "video/x-raw,width={w},height={h},max-framerate=60/1"
        ));
        a.push("!".into());
    }
    let quality = format!("quality={}", grab::QUALITY);
    a.extend(["videorate", "drop-only=true", "max-rate=14", "!"].map(String::from));
    a.extend(["videoconvert", "!", "videoscale", "!"].map(String::from));
    a.push(format!("video/x-raw,width={width},height={height}"));
    a.extend(
        [
            "!",
            "jpegenc",
            &quality,
            "!",
            "fdsink",
            "fd=1",
            "sync=false",
        ]
        .map(String::from),
    );
    a
}

/// Reads a PipeWire stream through GStreamer.
struct Stream {
    _child: super::audio::Proc,
    out: ChildStdout,
    buf: Vec<u8>,
}
impl Stream {
    fn open(args: &[String], fd: Option<&OwnedFd>) -> Result<Self> {
        let mut command = engine::hidden(Command::new("gst-launch-1.0"));
        command
            .args(args)
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        let fd = fd.map(|f| f.as_raw_fd());
        // SAFETY: both calls are async-signal-safe.
        unsafe {
            command.pre_exec(move || {
                libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);
                if let Some(fd) = fd
                    && libc::fcntl(fd, libc::F_SETFD, 0) < 0
                {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            })
        };
        let mut child = command.spawn().map_err(err)?;
        let out = child.stdout.take().unwrap();
        Ok(Self {
            _child: super::audio::Proc(child),
            out,
            buf: Vec::new(),
        })
    }
    fn next(&mut self, wait: Duration) -> Result<Option<Vec<u8>>> {
        let until = Instant::now() + wait;
        let mut chunk = [0u8; 65536];
        loop {
            // Only the newest picture counts when the phone is slow.
            let mut newest = None;
            while let Some(frame) = screen::take_jpeg(&mut self.buf) {
                newest = Some(frame);
            }
            if newest.is_some() {
                return Ok(newest);
            }
            let left = until.saturating_duration_since(Instant::now());
            let mut fd = libc::pollfd {
                fd: self.out.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            };
            // SAFETY: one valid entry.
            if unsafe { libc::poll(&mut fd, 1, left.as_millis() as i32) } <= 0 {
                return Ok(None);
            }
            match self.out.read(&mut chunk) {
                Ok(n) if n > 0 && self.buf.len() < 8 << 20 => {
                    self.buf.extend_from_slice(&chunk[..n])
                }
                _ => return Err("Display capture stopped".into()),
            }
        }
    }
}

// ---------------------------------------------------------------------------

enum Source {
    // The capture ends before the monitor it looks at.
    Compositor {
        grab: Box<Grabber>,
        added: Added,
        reloads: Option<Reloads>,
        size: Size,
    },
    Portal {
        stream: Stream,
        session: Session,
    },
}
/// The extra monitor with its pictures. Dropping it removes the monitor.
pub struct Extra(Source);
impl Extra {
    /// May wait for the user, so not for the UI thread. Gives up with `live`.
    pub fn open(size: Size, live: &AtomicBool, en: bool) -> Result<Self> {
        let size = known_size(size);
        let desktop = desktop::current();
        if matches!(desktop, Desktop::Kde | Desktop::Gnome) {
            let (session, node, known, fd) = ask_desktop(live, en)?;
            let source = [format!("fd={}", fd.as_raw_fd()), format!("path={node}")];
            let known = known.filter(|_| desktop == Desktop::Kde);
            let stream = Stream::open(&gstreamer_args(&source, size, known), Some(&fd))?;
            return Ok(Self(Source::Portal { stream, session }));
        }
        if !matches!(desktop, Desktop::Hyprland | Desktop::Sway) {
            return Err(cannot(en).into());
        }
        // Listens first, so no reload is missed.
        let reloads = (desktop == Desktop::Hyprland).then(Reloads::open).flatten();
        let added = Added::new(desktop, size)?;
        let start = Instant::now();
        // Programs learn about a new monitor a moment later.
        let grab = loop {
            match Grabber::open(&added.name) {
                Ok(g) => break g,
                Err(e) if start.elapsed() > ANSWER => return Err(e),
                Err(_) => thread::sleep(Duration::from_millis(50)),
            }
        };
        Ok(Self(Source::Compositor {
            grab: Box::new(grab),
            added,
            reloads,
            size,
        }))
    }
    /// The next JPEG frame, or `None` when nothing changed for `wait`.
    pub fn next(&mut self, wait: Duration) -> Result<Option<Vec<u8>>> {
        match &mut self.0 {
            Source::Compositor {
                grab,
                added,
                reloads,
                size,
            } => {
                if reloads.as_mut().is_some_and(Reloads::any) {
                    let _ = hyprland_size(&added.name, *size);
                }
                grab.next(wait)
            }
            Source::Portal { stream, session } => {
                if session.gone.load(SeqCst) {
                    return Err("The desktop removed the display".into());
                }
                stream.next(wait)
            }
        }
    }
}

// ---------------------------------------------------------------------------
// What this desktop can do, and the choice in the tool

#[derive(Clone, Copy, Debug, PartialEq)]
enum Support {
    /// The compositor does it at once, in the chosen size.
    Direct,
    /// The desktop asks the user first. GNOME takes our size, Plasma its own.
    Asks {
        sizes: bool,
    },
    /// GStreamer or its PipeWire plugin is not installed.
    NoReader,
    No,
}
fn has_reader() -> bool {
    [
        "pipewiresrc",
        "videorate",
        "videoconvert",
        "videoscale",
        "jpegenc",
    ]
    .iter()
    .all(|element| {
        engine::hidden(Command::new("gst-inspect-1.0"))
            .arg(element)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
    })
}
/// Asks the running desktop, so not for the UI thread.
fn support() -> Support {
    let desktop = desktop::current();
    match desktop {
        Desktop::Hyprland | Desktop::Sway => Support::Direct,
        Desktop::Kde | Desktop::Gnome => {
            let types = Connection::session()
                .map_err(err)
                .and_then(|bus| {
                    portal(&bus)?
                        .get_property("AvailableSourceTypes")
                        .map_err(err)
                })
                .unwrap_or(0u32);
            if types & VIRTUAL == 0 {
                Support::No
            } else if !has_reader() {
                Support::NoReader
            } else {
                Support::Asks {
                    sizes: desktop == Desktop::Gnome,
                }
            }
        }
        Desktop::Wayland | Desktop::X11 => Support::No,
    }
}
fn cannot(en: bool) -> &'static str {
    tr(
        en,
        "Tato plocha neumí přidat nový monitor. Zobrazit jde jen existující.",
        "This desktop cannot add a new display. Only an existing monitor can be shown.",
    )
}
fn hint(support: Support, extra: bool, en: bool) -> &'static str {
    match support {
        Support::No => cannot(en),
        Support::NoReader => tr(
            en,
            "Pro nový monitor nainstaluj GStreamer s doplňkem pro PipeWire: gstreamer1.0-tools, gstreamer1.0-plugins-good a gstreamer1.0-pipewire (Debian, Ubuntu), gst-plugins-good a gst-plugin-pipewire (Arch) nebo gstreamer1-plugins-good a pipewire-gstreamer (Fedora).",
            "To add a new display, install GStreamer with its PipeWire plugin: gstreamer1.0-tools, gstreamer1.0-plugins-good and gstreamer1.0-pipewire (Debian, Ubuntu), gst-plugins-good and gst-plugin-pipewire (Arch), or gstreamer1-plugins-good and pipewire-gstreamer (Fedora).",
        ),
        Support::Asks { .. } if extra => tr(
            en,
            "Po spárování se plocha zeptá, jestli smí monitor přidat.",
            "After pairing, the desktop asks whether it may add the display.",
        ),
        _ => "",
    }
}

/// The monitor list with "New display" on top.
#[derive(Default)]
pub struct Picker {
    support: Option<Support>,
    check: Option<mpsc::Receiver<Support>>,
}
impl Picker {
    pub fn refresh(&mut self) {
        *self = Self::default();
    }
    fn poll(&mut self, ctx: &Context) {
        if self.support.is_some() {
            return;
        }
        let ctx = ctx.clone();
        let check = self.check.get_or_insert_with(|| {
            let (tx, rx) = mpsc::channel();
            thread::spawn(move || {
                // Tests must not ask the desktop they happen to run on.
                let found = if cfg!(test) { Support::No } else { support() };
                let _ = tx.send(found);
                ctx.request_repaint();
            });
            rx
        });
        self.support = match check.try_recv() {
            Ok(s) => Some(s),
            Err(mpsc::TryRecvError::Empty) => None,
            Err(mpsc::TryRecvError::Disconnected) => Some(Support::No),
        };
    }
    /// False while it is not known yet whether the saved choice still works.
    pub fn ready(&self, settings: &Settings) -> bool {
        self.support.is_some() || !settings.extra
    }
    /// The size of the new display, or nothing to show an existing monitor.
    pub fn chosen(&self, settings: &Settings) -> Option<Size> {
        let can = matches!(self.support, Some(Support::Direct | Support::Asks { .. }));
        (can && settings.extra).then(|| known_size(settings.extra_size))
    }
    pub fn ui(&mut self, ui: &mut Ui, en: bool, list: &[Output], settings: &mut Settings) {
        self.poll(ui.ctx());
        let new = tr(en, "Nový monitor", "New display");
        let support = self.support.unwrap_or(Support::No);
        let offered = matches!(support, Support::Direct | Support::Asks { .. });
        let sizes = matches!(support, Support::Direct | Support::Asks { sizes: true });
        let extra = offered && settings.extra;
        ui.horizontal(|ui| {
            ComboBox::from_id_salt("mobile-screen")
                .width(220.)
                .selected_text(if extra { new } else { &settings.screen })
                .show_ui(ui, |ui| {
                    if offered && ui.selectable_label(extra, new).clicked() {
                        settings.extra = true;
                    }
                    for o in list {
                        let label = format!("{} · {}×{}", o.name, o.width, o.height);
                        let here = !extra && settings.screen == o.name;
                        if ui.selectable_label(here, label).clicked() {
                            settings.extra = false;
                            settings.screen = o.name.clone();
                        }
                    }
                });
            if extra && sizes {
                let label = |[w, h]: Size| format!("{w}×{h}");
                settings.extra_size = known_size(settings.extra_size);
                ComboBox::from_id_salt("mobile-size")
                    .width(110.)
                    .selected_text(label(settings.extra_size))
                    .show_ui(ui, |ui| {
                        for size in SIZES {
                            ui.selectable_value(&mut settings.extra_size, size, label(size));
                        }
                    });
            }
        });
        let hint = hint(support, extra, en);
        if self.support.is_some() && !hint.is_empty() {
            ui.colored_label(MUTED, hint);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::super::colour;
    use super::*;

    #[test]
    fn old_settings_still_show_the_chosen_monitor() {
        let old = r#"{"ip":"10.0.0.2","bookmark":"","browser":"","screen":"DP-2"}"#;
        let s: Settings = serde_json::from_str(old).unwrap();
        let mut picker = Picker {
            support: Some(Support::Direct),
            check: None,
        };
        assert_eq!(s.screen, "DP-2");
        assert_eq!(picker.chosen(&s), None);
        // A choice made elsewhere is kept, but only used where it works.
        let new = Settings {
            extra: true,
            extra_size: [1080, 1920],
            ..s
        };
        let text = serde_json::to_string(&new).unwrap();
        let new: Settings = serde_json::from_str(&text).unwrap();
        assert_eq!(picker.chosen(&new), Some([1080, 1920]));
        picker.support = Some(Support::No);
        assert!(picker.chosen(&new).is_none() && picker.ready(&new));
        picker.support = None;
        assert!(!picker.ready(&new));
        assert!(picker.ready(&Settings::default()));
        assert_eq!(known_size([0, 0]), [1280, 720]);
        assert_eq!(known_size([99999, -1]), [1280, 720]);
    }

    #[test]
    fn says_what_is_missing() {
        for en in [true, false] {
            assert!(hint(Support::No, true, en).contains("monitor"));
            assert!(hint(Support::NoReader, false, en).contains("gstreamer1.0-pipewire"));
            assert!(!hint(Support::Asks { sizes: true }, true, en).is_empty());
            assert!(hint(Support::Asks { sizes: true }, false, en).is_empty());
            assert!(hint(Support::Direct, true, en).is_empty());
        }
    }

    #[test]
    fn words_hyprland_requests() {
        let json = r#"[{"id":0,"name":"eDP-1"},{"id":1,"name":"QUANT-1","width":1280}]"#;
        let names = names(json).unwrap();
        assert_eq!(names, ["eDP-1", "QUANT-1"]);
        assert_eq!(free_name(&names), "QUANT-2");
        assert_eq!(free_name(&[]), "QUANT-1");
        let [lua, older] = hyprland_rules("QUANT-1", [1080, 1920]);
        assert_eq!(
            lua,
            r#"/eval hl.monitor({output="QUANT-1",mode="1080x1920@60",position="auto",scale="1"})"#
        );
        assert_eq!(older, "/keyword monitor QUANT-1,1080x1920@60,auto,1");
    }

    #[test]
    fn hears_hyprland_reload() {
        let mut text = b"workspace>>2\nconfigrel".to_vec();
        assert!(!reloaded(&mut text));
        text.extend(b"oaded>>\nactive");
        assert!(reloaded(&mut text));
        assert!(!reloaded(&mut text));
        text.extend(b"window>>a,configreloaded>>\n");
        assert!(!reloaded(&mut text));
        assert!(text.is_empty());
    }

    #[test]
    fn speaks_to_sway() {
        let m = sway_message(GET_OUTPUTS, "ab");
        assert_eq!(&m[..6], b"i3-ipc");
        assert_eq!(m[6..10], 2u32.to_ne_bytes());
        assert_eq!(m[10..14], 3u32.to_ne_bytes());
        assert_eq!(&m[14..], b"ab");
        assert!(sway_result(r#"[{"success":true},{"success":true}]"#).is_ok());
        let e = sway_result(r#"[{"success":false,"error":"no"}]"#).unwrap_err();
        assert_eq!(e, "sway: no");
        assert!(sway_result("?").is_err());
    }

    #[test]
    fn finds_only_the_monitor_that_was_added() {
        let list = |l: &[&str]| l.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        // The user has a headless monitor already and adds another one later.
        let before = list(&["DP-1", "HEADLESS-2"]);
        assert_eq!(added(&before, &before), None);
        let now = list(&["DP-1", "HEADLESS-10", "HEADLESS-2", "HEADLESS-9"]);
        assert_eq!(added(&before, &now).as_deref(), Some("HEADLESS-9"));
        // A real monitor plugged in at the same moment is not ours.
        let now = list(&["DP-1", "DP-2", "HEADLESS-2", "HDMI-A-1"]);
        assert_eq!(added(&before, &now), None);
        assert_eq!(
            added(&list(&["WL-1"]), &list(&["WL-1", "WL-2"])).unwrap(),
            "WL-2"
        );
    }

    #[test]
    fn the_guard_can_store_every_kind() {
        for ours in [
            Ours::Hyprland("QUANT-1".into()),
            Ours::Sway("HEADLESS-3".into()),
            Ours::SwayNext(vec!["DP-1".into()]),
        ] {
            let step = guard::Step::Display(ours);
            let text = serde_json::to_string(&step).unwrap();
            assert_eq!(serde_json::from_str::<guard::Step>(&text).unwrap(), step);
        }
    }

    #[test]
    fn builds_the_gstreamer_pipeline() {
        let source = ["fd=9".to_owned(), "path=42".to_owned()];
        // GNOME: the reader decides the size of the monitor.
        let a = gstreamer_args(&source, [1920, 1080], None).join(" ");
        assert!(a.starts_with("-q pipewiresrc fd=9 path=42 "), "{a}");
        assert!(a.contains("! video/x-raw,width=1920,height=1080,max-framerate=60/1 !"));
        assert!(a.contains("! video/x-raw,width=1440,height=810 ! jpegenc quality=75 !"));
        // Plasma: the monitor has its size already.
        let a = gstreamer_args(&source, [1280, 720], Some([1920, 1080])).join(" ");
        assert!(!a.contains("max-framerate") && !a.contains("1280"), "{a}");
        assert!(a.contains("! video/x-raw,width=1440,height=810 ! jpegenc"));
    }

    #[test]
    fn reads_the_portal_answer() {
        let about = HashMap::from([
            ("size", Value::from((1920i32, 1080i32))),
            ("source_type", Value::from(4u32)),
        ]);
        let owned = |v: Value| OwnedValue::try_from(v).unwrap();
        let answer = |streams: Vec<(u32, HashMap<&str, Value>)>| {
            HashMap::from([("streams".to_owned(), owned(Value::from(streams)))])
        };
        let found = first_stream(&answer(vec![(57, about)]));
        assert_eq!(found, Some((57, Some([1920, 1080]))));
        assert_eq!(
            first_stream(&answer(vec![(5, HashMap::new())])),
            Some((5, None))
        );
        assert_eq!(first_stream(&answer(vec![])), None);
        assert_eq!(first_stream(&HashMap::new()), None);
    }

    // The tests below need a running desktop and `QUANT_GUARD`, a path to a
    // normal quant-linux build.

    fn monitors() -> Vec<String> {
        let mut l: Vec<_> = colour::outputs().into_iter().map(|o| o.name).collect();
        l.sort();
        l
    }
    /// Name, left edge and width of every monitor, as windows see them.
    fn places() -> Vec<(String, i64, i64)> {
        let hypr = desktop::current() == Desktop::Hyprland;
        let json = if hypr {
            hyprland("j/monitors")
        } else {
            sway(GET_OUTPUTS, "")
        };
        let list: Vec<Json> = serde_json::from_str(&json.unwrap().unwrap()).unwrap();
        list.iter()
            .map(|m| {
                let name = m["name"].as_str().unwrap().to_owned();
                let r = if hypr { m } else { &m["rect"] };
                let scale = m["scale"].as_f64().filter(|_| hypr).unwrap_or(1.);
                let width = r["width"].as_f64().unwrap() / scale;
                (name, r["x"].as_i64().unwrap(), width as i64)
            })
            .collect()
    }
    fn wait_until(what: &str, mut ok: impl FnMut() -> bool) {
        let start = Instant::now();
        while !ok() {
            assert!(start.elapsed() < Duration::from_secs(40), "{what}");
            thread::sleep(Duration::from_millis(50));
        }
    }
    /// The first frame that satisfies `ok`.
    fn frame(e: &mut Extra, what: &str, ok: impl Fn(&image::RgbImage) -> bool) -> image::RgbImage {
        let mut last = None;
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(60) {
            if let Some(data) = e.next(Duration::from_millis(100)).unwrap() {
                let img = image::load_from_memory(&data).unwrap().to_rgb8();
                if ok(&img) {
                    return img;
                }
                last = Some((img.dimensions(), *img.get_pixel(20, 20)));
            }
        }
        panic!("{what}: {last:?}");
    }
    /// Fills one monitor with a colour.
    fn paint(name: &str, colour: &str) -> super::super::audio::Proc {
        let mut c = Command::new("swaybg");
        c.args(["-o", name, "-c", colour]).stderr(Stdio::null());
        super::super::audio::Proc(c.spawn().unwrap())
    }
    fn is(img: &image::RgbImage, want: [u8; 3]) -> bool {
        let (w, h) = img.dimensions();
        [(5, 5), (w / 2, h / 2), (w - 5, h - 5)].iter().all(|p| {
            let p = img.get_pixel(p.0, p.1).0;
            p.iter().zip(want).all(|(a, b)| a.abs_diff(b) < 12)
        })
    }
    fn name_of(e: &Extra) -> String {
        match &e.0 {
            Source::Compositor { added, .. } => added.name.clone(),
            Source::Portal { .. } => panic!("portal"),
        }
    }

    #[test]
    #[ignore = "Adds and removes displays in the running Hyprland or sway"]
    fn adds_shows_and_removes_a_display() {
        let live = AtomicBool::new(true);
        let before = monitors();
        assert!(!before.is_empty());
        for size in SIZES {
            let start = Instant::now();
            let mut e = Extra::open(size, &live, true).unwrap();
            let name = name_of(&e);
            assert!(!before.contains(&name));
            assert_eq!(monitors().len(), before.len() + 1);
            // Next to the others, not on top of one.
            let there = places();
            let own = there.iter().find(|p| p.0 == name).unwrap();
            let apart = |p: &(String, i64, i64)| p.0 == name || p.1 + p.2 <= own.1;
            assert!(there.iter().all(apart), "{there:?}");
            let (w, h) = grab::fit(size[0] as u32, size[1] as u32);
            let right = |i: &image::RgbImage| i.dimensions() == (w, h);
            frame(&mut e, "first frame", right);
            println!("{name} {size:?}: first frame after {:?}", start.elapsed());

            let red = paint(&name, "#c83264");
            frame(&mut e, "red", |i| right(i) && is(i, [200, 50, 100]));
            // A change that comes alone must reach the phone too.
            let _blue = paint(&name, "#3264c8");
            frame(&mut e, "blue", |i| right(i) && is(i, [50, 100, 200]));
            drop(red);
            let still = Instant::now();
            let mut extra = 0;
            while e.next(Duration::from_millis(1500)).unwrap().is_some() {
                extra += 1;
                assert!(
                    still.elapsed() < Duration::from_secs(60),
                    "{extra} pictures of a still screen"
                );
            }
            println!("quiet after {extra} pictures, {:?}", still.elapsed());

            // Reloading the config forgets the size; it comes back.
            if desktop::current() == Desktop::Hyprland {
                hyprland_ok("/reload").unwrap();
            } else {
                sway_ok("reload").unwrap();
            }
            // Also the scale, which a catch-all rule may set to 2.
            let there = |[w, h]: Size| {
                let o = colour::outputs().into_iter().find(|o| o.name == name);
                o.is_some_and(|o| [o.width, o.height] == [w, h])
                    && places().iter().any(|p| p.0 == name && p.2 == w as i64)
            };
            let reload = Instant::now();
            thread::sleep(Duration::from_millis(500));
            println!("size kept by the reload: {}", there(size));
            wait_until("size after a reload", || {
                e.next(Duration::from_millis(20)).unwrap();
                there(size)
            });
            println!("size is back after {:?}", reload.elapsed());
            let _green = paint(&name, "#32c864");
            frame(&mut e, "green after a reload", |i| {
                right(i) && is(i, [50, 200, 100])
            });
            thread::sleep(Duration::from_millis(500));
            frame_or_quiet(&mut e, right);
            assert!(there(size));

            let start = Instant::now();
            drop(e);
            wait_until("removed", || monitors() == before);
            println!("{name}: removed after {:?}", start.elapsed());
        }
    }
    fn frame_or_quiet(e: &mut Extra, ok: impl Fn(&image::RgbImage) -> bool) {
        while let Some(data) = e.next(Duration::from_millis(500)).unwrap() {
            let img = image::load_from_memory(&data).unwrap().to_rgb8();
            assert!(ok(&img), "{:?}", img.dimensions());
        }
    }

    #[test]
    #[ignore = "Adds displays in the running Hyprland or sway"]
    fn copes_with_what_the_user_does() {
        let live = AtomicBool::new(true);
        let hypr = desktop::current() == Desktop::Hyprland;
        let start = monitors();
        // The user has an extra monitor of the same kind.
        let make = |name: &str| {
            if hypr {
                hyprland_ok(&format!("/output create headless {name}")).unwrap();
            } else {
                sway_ok("create_output").unwrap();
            }
        };
        make("QUANT-1");
        wait_until("own", || monitors().len() == start.len() + 1);
        let before = monitors();
        // Two at once, and the first one goes first.
        let a = Extra::open([1280, 720], &live, true).unwrap();
        let mut b = Extra::open([1280, 720], &live, true).unwrap();
        assert_eq!(monitors().len(), before.len() + 2);
        make("MINE");
        let mine: Vec<_> = monitors()
            .into_iter()
            .filter(|n| !before.contains(n) && *n != name_of(&a) && *n != name_of(&b))
            .collect();
        assert_eq!(mine.len(), 1);
        drop(a);
        wait_until("first removed", || monitors().len() == before.len() + 2);
        // The user removes ours by hand.
        let name = name_of(&b);
        if hypr {
            hyprland_ok(&format!("/output remove {name}")).unwrap();
        } else {
            sway_ok(&format!("output {name} unplug")).unwrap();
        }
        let end = Instant::now();
        while b.next(Duration::from_millis(100)).is_ok() {
            assert!(end.elapsed() < Duration::from_secs(5));
        }
        guard::undo(match &b.0 {
            Source::Compositor { added, .. } => &added.key,
            _ => "",
        })
        .unwrap();
        drop(b);
        let mut want = [before, mine.clone()].concat();
        want.sort();
        assert_eq!(monitors(), want);
        // Killed before the name was known: only the first new one is ours.
        if !hypr {
            let before = sway_outputs().unwrap().unwrap();
            make("");
            make("");
            let now = sway_outputs().unwrap().unwrap();
            let ours = Ours::SwayNext(before.clone());
            ours.remove().unwrap();
            let left = sway_outputs().unwrap().unwrap();
            assert_eq!(left.len(), before.len() + 1);
            assert!(!left.contains(&added(&before, &now).unwrap()));
        }
    }

    /// Runs one of the ignored tests in another process as the owner.
    fn owner(test: &str) -> std::process::Child {
        Command::new(std::env::current_exe().unwrap())
            .args(["--ignored", "--nocapture", "--exact"])
            .arg(format!(
                "{}::{test}",
                module_path!().split_once("::").unwrap().1
            ))
            .env("QUANT_OWNER", "1")
            .stdout(Stdio::piped())
            .spawn()
            .unwrap()
    }

    #[test]
    #[ignore = "Adds a display, kills its owner and looks whether it goes away"]
    fn a_killed_owner_leaves_no_display() {
        if std::env::var_os("QUANT_OWNER").is_some() {
            let live = AtomicBool::new(true);
            let mut e = Extra::open([1280, 720], &live, true).unwrap();
            frame(&mut e, "first frame", |_| true);
            println!("OWNER READY");
            loop {
                let _ = e.next(Duration::from_millis(100));
            }
        }
        let before = monitors();
        // Killed while it runs, then at moments around the creation.
        let mut delays = vec![None];
        let mut round = 0;
        while round < delays.len() {
            let delay = delays[round];
            round += 1;
            let start = Instant::now();
            let mut child = owner("a_killed_owner_leaves_no_display");
            if let Some(delay) = delay {
                thread::sleep(delay);
            } else {
                wait_until("added", || monitors().len() > before.len());
                let took = start.elapsed();
                delays.extend((1..22).map(|n| Some(took * n / 20)));
                use std::io::{BufRead, BufReader};
                let out = BufReader::new(child.stdout.take().unwrap());
                let mut lines = out.lines().map_while(|l| l.ok());
                assert!(lines.any(|l| l.contains("OWNER READY")));
                assert_eq!(monitors().len(), before.len() + 1);
            }
            let there = monitors().len() - before.len();
            child.kill().unwrap();
            child.wait().unwrap();
            let start = Instant::now();
            if delay.is_some() {
                // One that is still being added would show up now.
                thread::sleep(Duration::from_millis(500));
            }
            wait_until("removed after the kill", || monitors() == before);
            println!(
                "killed at {delay:?} with {there} added: {:?}",
                start.elapsed()
            );
        }
    }

    #[test]
    #[ignore = "Asks KDE Plasma or GNOME for a display; somebody must allow it in the dialog"]
    fn the_desktop_adds_a_display_after_asking() {
        let live = AtomicBool::new(true);
        let owner_run = std::env::var_os("QUANT_OWNER").is_some();
        let before = monitors();
        println!("{:?}, offers {:?}", desktop::current(), support());
        let mut e = Extra::open([1280, 720], &live, true).unwrap();
        // GNOME makes the size that was asked for, Plasma picks its own.
        let gnome = desktop::current() == Desktop::Gnome;
        let img = frame(&mut e, "first frame", |i| {
            !gnome || i.dimensions() == (1280, 720)
        });
        println!(
            "picture {:?}, {:?}",
            img.dimensions(),
            img.get_pixel(640, 360)
        );
        if owner_run {
            println!("OWNER READY");
            loop {
                let _ = e.next(Duration::from_millis(100));
            }
        }
        let new: Vec<_> = colour::outputs()
            .into_iter()
            .filter(|o| !before.contains(&o.name))
            .collect();
        println!("new monitor {new:?}");
        assert_eq!(new.len(), 1);
        drop(e);
        wait_until("removed", || monitors() == before);

        use std::io::{BufRead, BufReader};
        let mut child = owner("the_desktop_adds_a_display_after_asking");
        let out = BufReader::new(child.stdout.take().unwrap());
        let mut lines = out.lines().map_while(|l| l.ok());
        assert!(lines.any(|l| l.contains("OWNER READY")));
        assert_eq!(monitors().len(), before.len() + 1);
        child.kill().unwrap();
        child.wait().unwrap();
        let start = Instant::now();
        wait_until("removed after the kill", || monitors() == before);
        println!("removed {:?} after the kill", start.elapsed());
    }
}
