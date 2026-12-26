//! Sound devices, app volumes and streams.
use super::{Permission, allowed, app_name, exe, microphone, take};
use crate::engine::Result;
use std::{
    collections::{HashMap, VecDeque},
    ffi::{CString, c_char, c_int, c_void},
    path::Path,
    ptr::{NonNull, null_mut},
    sync::{
        LazyLock, Mutex, Once,
        atomic::{AtomicU32, Ordering::SeqCst},
    },
    thread,
    time::{Duration, Instant},
};

#[repr(C)]
struct RawDevice {
    uid: [c_char; 256],
    name: [c_char; 256],
    input: bool,
    output: bool,
    standard_in: bool,
    standard_out: bool,
    standard_alert: bool,
}
#[repr(C)]
#[derive(Clone, Copy)]
struct RawProcess {
    object: u32,
    pid: i32,
    output: bool,
    here: bool,
}
unsafe extern "C" {
    fn qm_audio_devices(out: *mut RawDevice, cap: c_int) -> c_int;
    fn qm_volume(uid: *const c_char, input: bool, value: *mut f32) -> bool;
    fn qm_set_volume(uid: *const c_char, input: bool, value: f32) -> bool;
    fn qm_mute(uid: *const c_char, input: bool) -> c_int;
    fn qm_set_mute(uid: *const c_char, input: bool, on: bool) -> bool;
    fn qm_db_range(uid: *const c_char, input: bool, min: *mut f32, max: *mut f32, db: *mut f32) -> bool;
    fn qm_set_db(uid: *const c_char, input: bool, db: f32) -> bool;
    fn qm_set_standard(uid: *const c_char, kind: c_int) -> bool;
    fn qm_capture_allowed(ask: bool) -> c_int;
    fn qm_audio_processes(uid: *const c_char, out: *mut RawProcess, cap: c_int) -> c_int;
    fn qm_stream_open(uid: *const c_char, input: bool, error: *mut *mut c_char) -> *mut c_void;
    fn qm_tap_open(
        uid: *const c_char,
        to: *const c_char,
        list: *const u32,
        n: c_int,
        mode: c_int,
        gain: f32,
        error: *mut *mut c_char,
    ) -> *mut c_void;
    fn qm_stream_close(h: *mut c_void);
    fn qm_stream_alive(h: *mut c_void) -> bool;
    fn qm_stream_read(h: *mut c_void, out: *mut f32, frames: c_int) -> c_int;
    fn qm_stream_write(h: *mut c_void, from: *const f32, frames: c_int) -> c_int;
    fn qm_stream_queued(h: *mut c_void) -> c_int;
    fn qm_stream_gain(h: *mut c_void, gain: f32);
    #[cfg_attr(not(test), allow(dead_code))]
    fn qm_stream_peak(h: *mut c_void, sent: bool) -> f32;
    fn qm_play(bytes: *const u8, n: usize);
}
fn c(text: &str) -> CString {
    super::c(text)
}

// ---- Devices ----

#[derive(Clone, Debug)]
pub struct Device {
    /// The Core Audio UID, stable across restarts.
    pub uid: String,
    pub name: String,
    pub input: bool,
    pub output: bool,
    pub default_input: bool,
    pub default_output: bool,
    /// Plays the alert sounds of macOS.
    pub default_alert: bool,
}
/// Every device except the ones QUANT makes for itself.
pub fn devices() -> Vec<Device> {
    const CAP: usize = 64;
    let mut raw: Vec<RawDevice> = Vec::with_capacity(CAP);
    unsafe {
        let n = qm_audio_devices(raw.as_mut_ptr(), CAP as _);
        raw.set_len(n as _);
    }
    raw.iter()
        .map(|d| Device {
            uid: super::text(&d.uid),
            name: super::text(&d.name),
            input: d.input,
            output: d.output,
            default_input: d.standard_in,
            default_output: d.standard_out,
            default_alert: d.standard_alert,
        })
        .collect()
}
/// The UID itself, or the one of the default device for "".
pub fn resolve(uid: &str, input: bool) -> Result<String> {
    if !uid.is_empty() {
        return Ok(uid.into());
    }
    devices()
        .into_iter()
        .find(|d| if input { d.default_input } else { d.default_output })
        .map(|d| d.uid)
        .ok_or_else(|| "No default audio device".into())
}
/// 0 to 1. None when the device has no volume control.
pub fn volume(uid: &str, input: bool) -> Option<f32> {
    let mut v = 0.;
    unsafe { qm_volume(c(uid).as_ptr(), input, &mut v) }.then_some(v)
}
pub fn set_volume(uid: &str, input: bool, value: f32) -> bool {
    unsafe { qm_set_volume(c(uid).as_ptr(), input, value) }
}
/// None when the device has no mute control.
pub fn muted(uid: &str, input: bool) -> Option<bool> {
    match unsafe { qm_mute(c(uid).as_ptr(), input) } {
        -1 => None,
        v => Some(v == 1),
    }
}
pub fn set_mute(uid: &str, input: bool, on: bool) -> bool {
    unsafe { qm_set_mute(c(uid).as_ptr(), input, on) }
}
/// (min, max, current) in dB.
pub fn db_range(uid: &str, input: bool) -> Option<(f32, f32, f32)> {
    let (mut min, mut max, mut db) = (0., 0., 0.);
    unsafe { qm_db_range(c(uid).as_ptr(), input, &mut min, &mut max, &mut db) }.then_some((min, max, db))
}
pub fn set_db(uid: &str, input: bool, db: f32) -> bool {
    unsafe { qm_set_db(c(uid).as_ptr(), input, db) }
}
#[derive(Clone, Copy)]
pub enum Role {
    Output = 0,
    Input = 1,
    /// Alert sounds of macOS.
    Alert = 2,
}
pub fn set_default(uid: &str, role: Role) -> bool {
    unsafe { qm_set_standard(c(uid).as_ptr(), role as _) }
}

// ---- Streams ----

/// The user has not answered yet whether QUANT may hear other apps.
pub fn undecided() -> bool {
    unsafe { qm_capture_allowed(false) == -1 }
}
/// Fails with advice while macOS does not let QUANT hear other apps. The first call asks.
fn permit() -> Result<()> {
    match unsafe { qm_capture_allowed(true) } {
        1 => Ok(()),
        0 => Err("System Audio Recording permission is off. Allow QUANT in System Settings > Privacy & Security > Screen & System Audio Recording.".into()),
        _ => Err("Allow System Audio Recording when macOS asks, then try again.".into()),
    }
}

#[derive(Clone, Copy)]
enum Tap {
    /// All sound sent to a device, except the listed processes.
    System = 0,
    /// Only the level of the listed processes.
    #[cfg_attr(not(test), allow(dead_code))]
    Meter = 1,
    /// The listed processes are muted and played again with a gain.
    Gain = 2,
}
/// One device stream or tap. Sound is interleaved stereo f32 at 48 kHz.
pub struct Stream {
    handle: NonNull<c_void>,
    pub uid: String,
    /// For system sound: the state of the app taps it was opened with.
    system: Option<u32>,
}
unsafe impl Send for Stream {}
impl Drop for Stream {
    fn drop(&mut self) {
        unsafe { qm_stream_close(self.handle.as_ptr()) }
    }
}
impl Stream {
    fn new(uid: String, open: impl FnOnce(*mut *mut c_char) -> *mut c_void) -> Result<Self> {
        let mut error = null_mut();
        match NonNull::new(open(&mut error)) {
            Some(handle) => Ok(Self { handle, uid, system: None }),
            None => Err(take(error).unwrap_or_else(|| "Core Audio".into())),
        }
    }
    /// "" is the default microphone.
    pub fn microphone(uid: &str) -> Result<Self> {
        if !allowed(Permission::Microphone, true) {
            return Err("Microphone permission is off. Allow QUANT in System Settings > Privacy & Security > Microphone.".into());
        }
        let uid = resolve(uid, true)?;
        let name = c(&uid);
        Self::new(uid, |e| unsafe { qm_stream_open(name.as_ptr(), true, e) })
    }
    /// "" is the default output.
    pub fn output(uid: &str) -> Result<Self> {
        let uid = resolve(uid, false)?;
        let name = c(&uid);
        Self::new(uid, |e| unsafe { qm_stream_open(name.as_ptr(), false, e) })
    }
    /// What plays on an output device, "" for the default one.
    pub fn system(uid: &str) -> Result<Self> {
        permit()?;
        let uid = resolve(uid, false)?;
        // Apps that QUANT replays are left out, their new volume comes with QUANT's own sound.
        let state = REPLAYED.load(SeqCst);
        let mut skip: Vec<u32> = lock().apps.values().filter(|s| s.tap.is_some()).flat_map(|s| s.objects.clone()).collect();
        // Nobody hears what goes to QUANT Microphone, so it is not a part of the system sound.
        let microphone = microphone::pid();
        skip.extend(raw_processes("").iter().filter(|p| p.pid as u32 == microphone && microphone != 0).map(|p| p.object));
        skip.sort_unstable();
        skip.dedup();
        let mut stream = Self::tap(&uid, &uid, &skip, Tap::System, 1.)?;
        stream.system = Some(state);
        Ok(stream)
    }
    /// Hears what is sent to one device. A gain tap plays it on the device `to`.
    fn tap(from: &str, to: &str, objects: &[u32], mode: Tap, gain: f32) -> Result<Self> {
        let names = [c(from), c(to)];
        Self::new(to.into(), |e| unsafe {
            qm_tap_open(names[0].as_ptr(), names[1].as_ptr(), objects.as_ptr(), objects.len() as _, mode as _, gain, e)
        })
    }
    fn alive(&self) -> bool {
        unsafe { qm_stream_alive(self.handle.as_ptr()) }
    }
    /// Appends what arrived since the last call. Fails when the device is gone.
    pub fn read(&mut self, out: &mut VecDeque<f32>) -> Result<()> {
        if self.system.is_some_and(|state| state != REPLAYED.load(SeqCst)) {
            *self = Self::system(&self.uid)?;
        }
        if !self.alive() {
            return Err("Audio device lost".into());
        }
        let mut block = [0f32; 2048];
        // Bounded, so that a fast device cannot keep the caller here.
        for _ in 0..128 {
            let n = unsafe { qm_stream_read(self.handle.as_ptr(), block.as_mut_ptr(), 1024) } as usize;
            if n == 0 {
                break;
            }
            out.extend(&block[..n * 2]);
        }
        Ok(())
    }
    /// Frames taken. 0 while enough sound waits already.
    pub fn write(&mut self, samples: &[f32]) -> Result<usize> {
        if !self.alive() {
            return Err("Audio device lost".into());
        }
        Ok(unsafe { qm_stream_write(self.handle.as_ptr(), samples.as_ptr(), (samples.len() / 2) as _) } as _)
    }
    /// Milliseconds of sound waiting to be played.
    pub fn queued(&self) -> u32 {
        unsafe { qm_stream_queued(self.handle.as_ptr()) as _ }
    }
    fn gain(&self, gain: f32) {
        unsafe { qm_stream_gain(self.handle.as_ptr(), gain) }
    }
    /// Loudest sample since the last call. `sent` is what a gain tap played on.
    #[cfg(test)]
    fn peak(&self, sent: bool) -> f32 {
        unsafe { qm_stream_peak(self.handle.as_ptr(), sent) }
    }
}

// ---- App volumes ----

/// One app with every helper process that plays for it.
#[derive(Clone, Debug)]
pub struct App {
    /// The app bundle or program path.
    pub key: String,
    pub pid: u32,
    pub name: String,
    /// 0 to 200.
    pub volume: u32,
    pub muted: bool,
    /// Plays sound now.
    pub active: bool,
    /// The output chosen for this app, or empty.
    pub route: String,
}
struct Process {
    object: u32,
    pid: u32,
    /// The process of the app it belongs to.
    owner: u32,
    key: String,
    output: bool,
    /// Uses the device that was asked about.
    here: bool,
}
/// The outermost app bundle of a program, else the program.
fn bundle(path: &Path) -> String {
    let outer = path.ancestors().filter(|p| p.extension().is_some_and(|e| e == "app")).last();
    outer.unwrap_or(path).to_string_lossy().into_owned()
}
fn raw_processes(device: &str) -> Vec<RawProcess> {
    const CAP: usize = 512;
    let mut raw: Vec<RawProcess> = Vec::with_capacity(CAP);
    unsafe {
        let n = qm_audio_processes(c(device).as_ptr(), raw.as_mut_ptr(), CAP as _);
        raw.set_len(n as _);
    }
    raw
}
fn processes(device: &str) -> Vec<Process> {
    let (me, microphone) = (std::process::id(), microphone::pid());
    raw_processes(device)
        .iter()
        .filter_map(|p| {
            let pid = p.pid as u32;
            let boss = super::responsible(pid);
            if pid == me || boss == me || pid == microphone {
                return None;
            }
            // Helpers inside a bundle belong to it. Others (web content services) to whoever is responsible.
            let own = exe(pid).map(|p| bundle(&p)).filter(|k| k.ends_with(".app"));
            let boss_key = exe(boss).map(|p| bundle(&p));
            let owner = if own.is_none() || own == boss_key { boss } else { pid };
            let key = own.or(boss_key).or_else(|| exe(pid).map(|p| bundle(&p)))?;
            Some(Process { object: p.object, pid, owner, key, output: p.output, here: p.here })
        })
        .collect()
}

struct Setting {
    volume: u32,
    muted: bool,
    /// The app plays on this device instead of its own, unless empty.
    route: String,
    objects: Vec<u32>,
    tap: Option<Stream>,
    heard: Instant,
}
impl Default for Setting {
    fn default() -> Self {
        Self { volume: 100, muted: false, route: String::new(), objects: Vec::new(), tap: None, heard: Instant::now() }
    }
}
impl Setting {
    /// An app at 100 % without mute on its own output is not touched at all.
    fn plain(&self) -> bool {
        self.volume == 100 && !self.muted && self.route.is_empty()
    }
    fn change(&mut self, volume: Option<u32>, muted: Option<bool>) {
        if let Some(n) = volume {
            self.volume = n.min(200);
        }
        if let Some(m) = muted {
            self.muted = m;
        }
        // Muting ends a boost.
        if self.muted {
            self.volume = self.volume.min(100);
        }
    }
    fn gain(&self) -> f32 {
        if self.muted { 0. } else { self.volume as f32 / 100. }
    }
}
/// Keyed by output device and app, like the per device volumes of Windows.
#[derive(Default)]
struct Mixer {
    apps: HashMap<(String, String), Setting>,
}
static MIXER: LazyLock<Mutex<Mixer>> = LazyLock::new(Default::default);
/// Counts changes of the set of replayed processes.
static REPLAYED: AtomicU32 = AtomicU32::new(0);
pub(super) fn replayed() {
    REPLAYED.fetch_add(1, SeqCst);
}
fn lock() -> std::sync::MutexGuard<'static, Mixer> {
    MIXER.lock().unwrap_or_else(|e| e.into_inner())
}
impl Mixer {
    /// Makes the taps match the settings and the processes that run now.
    fn sync(&mut self) -> Result<()> {
        if self.apps.is_empty() {
            return Ok(());
        }
        if self.apps.values().any(|s| !s.route.is_empty())
            && let Ok(now) = resolve("", false)
        {
            self.follow(&now);
        }
        let running = processes("");
        let mut error = None;
        self.apps.retain(|(device, key), s| {
            let mine = || running.iter().filter(|p| &p.key == key);
            let mut objects: Vec<u32> = mine().map(|p| p.object).collect();
            objects.sort_unstable();
            if mine().any(|p| p.output) {
                s.heard = Instant::now();
            } else if s.volume > 100 && s.heard.elapsed() > Duration::from_secs(3) {
                // As on Windows, a boost ends with the sound.
                s.volume = 100;
            }
            // System sound leaves out exactly the replayed processes, so it follows every new tap.
            let mut changed = false;
            let to = if s.route.is_empty() { device } else { &s.route };
            if s.plain() || objects != s.objects || s.tap.as_ref().is_some_and(|t| !t.alive() || t.uid != *to) {
                changed = s.tap.take().is_some();
            }
            s.objects = objects;
            if !s.plain() && !s.objects.is_empty() {
                match &s.tap {
                    Some(tap) => tap.gain(s.gain()),
                    None => match Stream::tap(device, to, &s.objects, Tap::Gain, s.gain()) {
                        Ok(tap) => {
                            s.tap = Some(tap);
                            changed = true;
                        }
                        Err(e) => error = Some(e),
                    },
                }
            }
            if changed {
                replayed();
            }
            // A setting that cannot be applied is dropped, so that the UI does not claim it.
            !s.plain() && (s.tap.is_some() || s.objects.is_empty())
        });
        error.map_or(Ok(()), Err)
    }
    /// Apps move to a new default output on their own. The output chosen for one stays with it.
    fn follow(&mut self, now: &str) {
        let left = |device: &str, s: &Setting| device != now && !s.route.is_empty();
        let moved: Vec<_> = self.apps.iter().filter(|((d, _), s)| left(d, s)).map(|(id, _)| id.clone()).collect();
        for id in moved {
            let mut s = self.apps.remove(&id).unwrap_or_default();
            if s.tap.take().is_some() {
                replayed();
            }
            if s.route == now {
                s.route.clear();
            }
            self.apps.insert((now.to_owned(), id.1), s);
        }
    }
}

/// Apps that can play on the device, ordered by name.
pub fn apps(device: &str) -> Vec<App> {
    let running = processes(device);
    let mixer = lock();
    let mut list: Vec<App> = Vec::new();
    for p in &running {
        let setting = mixer.apps.get(&(device.to_owned(), p.key.clone()));
        if !p.here && setting.is_none() {
            continue;
        }
        if let Some(app) = list.iter_mut().find(|a| a.key == p.key) {
            app.active |= p.output;
            if p.pid == p.owner {
                app.pid = p.pid;
            }
            continue;
        }
        list.push(App {
            key: p.key.clone(),
            pid: p.owner,
            name: String::new(),
            volume: setting.map_or(100, |s| s.volume),
            muted: setting.is_some_and(|s| s.muted),
            active: p.output,
            route: setting.map(|s| s.route.clone()).unwrap_or_default(),
        });
    }
    list.retain_mut(|app| {
        let window_name = app_name(app.pid);
        // Silent background services are not apps a person would look for.
        let show = app.active || window_name.is_some() || app.volume != 100 || app.muted || !app.route.is_empty();
        app.name = window_name.unwrap_or_else(|| {
            Path::new(&app.key).file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default()
        });
        show
    });
    list.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()).then(a.pid.cmp(&b.pid)));
    list
}
/// Changes the volume (0 to 200 %) or mute of one app on one output device.
pub fn set_app(device: &str, key: &str, volume: Option<u32>, muted: Option<bool>) -> Result<()> {
    update(device, key, |s| s.change(volume, muted))
}
/// Plays one app on another output, or with "" on the one it uses itself.
pub fn set_route(device: &str, key: &str, to: &str) -> Result<()> {
    let device = resolve(device, false)?;
    update(&device, key, |s| s.route = if to == device { String::new() } else { to.into() })
}
fn update(device: &str, key: &str, change: impl FnOnce(&mut Setting)) -> Result<()> {
    let device = resolve(device, false)?;
    let mut mixer = lock();
    let id = (device, key.to_owned());
    let mut next = mixer.apps.remove(&id).unwrap_or_default();
    change(&mut next);
    next.heard = Instant::now();
    if !next.plain()
        && let Err(e) = permit()
    {
        return Err(e);
    }
    mixer.apps.insert(id, next);
    static KEEP: Once = Once::new();
    KEEP.call_once(|| {
        thread::spawn(|| {
            loop {
                thread::sleep(Duration::from_millis(300));
                let _ = lock().sync();
            }
        });
    });
    mixer.sync()
}

/// Ends every boost except on this device, as when another output is chosen.
pub fn end_boosts(keep: &str) {
    let mut mixer = lock();
    for ((device, _), setting) in &mut mixer.apps {
        if device != keep {
            setting.volume = setting.volume.min(100);
        }
    }
    let _ = mixer.sync();
}

/// Plays a WAV file held in memory without waiting.
pub fn play_wav(bytes: &[u8]) {
    unsafe { qm_play(bytes.as_ptr(), bytes.len()) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{io::Write, process::Command};

    #[test]
    fn devices_have_one_default_each_way_and_none_of_ours() {
        let all = devices();
        println!("{all:#?}");
        assert!(all.iter().filter(|d| d.default_output).count() <= 1);
        assert!(all.iter().all(|d| (d.input || d.output) && !d.uid.starts_with("cz.breakthepattern.")));
        for d in &all {
            for input in [true, false] {
                if if input { d.input } else { d.output } {
                    println!("{} {input}: {:?} {:?} {:?}", d.name, volume(&d.uid, input), muted(&d.uid, input), db_range(&d.uid, input));
                }
            }
        }
    }
    #[test]
    fn helpers_belong_to_the_outer_app() {
        let helper = "/Applications/Google Chrome.app/Contents/Frameworks/x/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper";
        assert_eq!(bundle(Path::new(helper)), "/Applications/Google Chrome.app");
        assert_eq!(bundle(Path::new("/usr/bin/afplay")), "/usr/bin/afplay");
    }
    #[test]
    fn only_changed_apps_are_tapped_and_mute_ends_a_boost() {
        let mut s = Setting::default();
        assert!(s.plain());
        s.change(Some(999), None);
        assert_eq!((s.volume, s.gain()), (200, 2.));
        s.change(None, Some(true));
        assert_eq!((s.volume, s.gain(), s.plain()), (100, 0., false));
        s.change(None, Some(false));
        assert!(s.plain());
    }
    #[test]
    fn chosen_outputs_follow_the_default_one() {
        let mut mixer = Mixer::default();
        let id = |device: &str, app: &str| (device.to_owned(), app.to_owned());
        let routed = |to: &str| Setting { route: to.into(), ..Setting::default() };
        assert!(!routed("usb").plain());
        mixer.apps.insert(id("speakers", "music"), routed("usb"));
        mixer.apps.insert(id("speakers", "chat"), routed("airpods"));
        mixer.apps.insert(id("speakers", "game"), Setting { volume: 50, ..Setting::default() });
        mixer.follow("usb");
        // Music already plays there, chat stays on its own output, a plain volume belongs to its device.
        assert!(mixer.apps[&id("usb", "music")].plain());
        assert_eq!(mixer.apps[&id("usb", "chat")].route, "airpods");
        assert_eq!(mixer.apps[&id("speakers", "game")].volume, 50);
        assert_eq!(mixer.apps.len(), 3);
    }
    #[test]
    #[ignore = "plays silence on the default output"]
    fn silent_output_drains() {
        let mut out = Stream::output("").unwrap();
        let silence = [0f32; 2048];
        let mut sent = 0;
        for _ in 0..200 {
            sent += out.write(&silence).unwrap();
            thread::sleep(Duration::from_millis(2));
        }
        println!("{sent} frames, {} ms queued", out.queued());
        assert!(sent > 9600 && out.queued() <= 100);
    }
    #[test]
    #[ignore = "opens the default microphone and discards the samples"]
    fn microphone_delivers_samples() {
        let mut mic = match Stream::microphone("") {
            Ok(mic) => mic,
            Err(e) => return println!("microphone not available: {e}"),
        };
        let mut samples = VecDeque::new();
        thread::sleep(Duration::from_millis(500));
        mic.read(&mut samples).unwrap();
        println!("{} samples in 500 ms", samples.len());
        assert!(samples.len() > 9600);
    }
    #[test]
    #[ignore = "briefly moves the default output volume and restores it"]
    fn output_volume_round_trip() {
        let uid = resolve("", false).unwrap();
        let Some(before) = volume(&uid, false) else { return println!("no volume control") };
        let want = if before > 0.1 { before - 0.05 } else { before + 0.05 };
        assert!(set_volume(&uid, false, want));
        let got = volume(&uid, false).unwrap();
        assert!(set_volume(&uid, false, before));
        assert!((got - want).abs() < 0.03, "{got} {want}");
        if let Some(m) = muted(&uid, false) {
            assert!(set_mute(&uid, false, m));
        }
    }

    /// A very quiet tone played by another process.
    struct Tone(std::process::Child, #[allow(dead_code)] tempfile::TempDir);
    impl Drop for Tone {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    const LEVEL: f32 = 0.004;
    fn tone() -> Tone {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("tone.wav");
        let data: Vec<u8> = (0..48000 * 20)
            .flat_map(|i| (((i as f32 * 0.0576).sin() * LEVEL * 32767.) as i16).to_le_bytes())
            .collect();
        let mut f = std::fs::File::create(&path).unwrap();
        f.write_all(b"RIFF").unwrap();
        f.write_all(&(36 + data.len() as u32).to_le_bytes()).unwrap();
        f.write_all(b"WAVEfmt \x10\0\0\0\x01\0\x01\0\x80\xbb\0\0\0\x77\x01\0\x02\0\x10\0data").unwrap();
        f.write_all(&(data.len() as u32).to_le_bytes()).unwrap();
        f.write_all(&data).unwrap();
        Tone(Command::new("/usr/bin/afplay").arg(&path).spawn().unwrap(), dir)
    }
    fn object_of(pid: u32) -> u32 {
        for _ in 0..50 {
            if let Some(p) = processes("").iter().find(|p| p.pid == pid && p.output) {
                return p.object;
            }
            thread::sleep(Duration::from_millis(100));
        }
        panic!("afplay is not in the process list");
    }
    fn own_object() -> u32 {
        raw_processes("").iter().find(|p| p.pid as u32 == std::process::id()).expect("not in the process list").object
    }
    #[test]
    #[ignore = "plays a very quiet tone, needs System Audio Recording"]
    fn tap_hears_and_scales_another_process() {
        let allowed = unsafe { qm_capture_allowed(false) };
        println!("permission: {allowed}");
        let tone = tone();
        let object = object_of(tone.0.id());
        let uid = resolve("", false).unwrap();
        let meter = Stream::tap(&uid, &uid, &[object], Tap::Meter, 1.).unwrap();
        thread::sleep(Duration::from_millis(800));
        let level = meter.peak(false);
        println!("meter peak {level}, tone {LEVEL}");
        drop(meter);
        if level == 0. {
            assert!(allowed != 1, "allowed but silent");
            return println!("macOS delivers only silence here: per app volume is NOT verified");
        }
        assert!((level - LEVEL).abs() < LEVEL * 0.2);
        for gain in [0.5, 2., 0.] {
            let tap = Stream::tap(&uid, &uid, &[object], Tap::Gain, gain).unwrap();
            // What this process plays, which is only the replay.
            let own = Stream::tap(&uid, &uid, &[own_object()], Tap::Meter, 1.).unwrap();
            thread::sleep(Duration::from_millis(800));
            tap.peak(true);
            own.peak(false);
            thread::sleep(Duration::from_millis(500));
            let (sent, played) = (tap.peak(true), own.peak(false));
            println!("gain {gain}: sent {sent}, played by us {played}");
            assert!((sent - level * gain).abs() < LEVEL * 0.2);
            assert!((played - sent).abs() < LEVEL * 0.2);
        }
    }
    #[test]
    #[ignore = "plays a very quiet tone, needs System Audio Recording"]
    fn app_volume_end_to_end() {
        let tone = tone();
        object_of(tone.0.id());
        let uid = resolve("", false).unwrap();
        // A program outside any bundle shows under the app that started it.
        let key = processes("").into_iter().find(|p| p.pid == tone.0.id()).unwrap().key;
        let app = apps(&uid).into_iter().find(|a| a.key == key).expect("row");
        match set_app(&uid, &app.key, Some(50), None) {
            Ok(()) => (),
            // The shell cannot be granted the permission, but its taps may still hear sound, so go past the question.
            Err(e) => {
                println!("set_app refused here: {e}");
                let mut mixer = lock();
                mixer.apps.insert((uid.clone(), app.key.clone()), Setting { volume: 50, ..Setting::default() });
                mixer.sync().unwrap();
            }
        }
        let row = || apps(&uid).into_iter().find(|a| a.key == app.key).unwrap();
        assert_eq!((row().volume, row().muted), (50, false));
        thread::sleep(Duration::from_millis(800));
        let sent = lock().apps[&(uid.clone(), app.key.clone())].tap.as_ref().unwrap().peak(true);
        println!("{}: 50 % sends {sent} of {LEVEL}", app.name);
        set_app(&uid, &app.key, Some(100), None).unwrap();
        assert!(lock().apps.is_empty(), "a tap is left behind");
        assert!((sent - LEVEL * 0.5).abs() < LEVEL * 0.2);
    }
}
