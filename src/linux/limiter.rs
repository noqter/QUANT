//! Limiter: caps the download and upload speed of one app.
//!
//! A small root helper, started through pkexec, looks up which local ports
//! belong to the app and lets nftables drop packets above the limit; TCP then
//! settles at that speed. Matching ports covers transfers that are already
//! running, which a cgroup would miss: sockets keep the cgroup they were
//! created in. The helper removes its rules when its input closes, which also
//! happens if QUANT crashes, and a guard process does so if the helper itself
//! is killed.
use super::{ACCENT, MUTED, RED, TEXT, tr};
use eframe::egui::{
    Button, Color32, DragValue, Grid, RichText, ScrollArea, SelectableLabel, TextEdit, Ui, vec2,
};
use quant::engine::{Result, err};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, HashSet, VecDeque},
    fs,
    io::{BufRead, BufReader, Write},
    os::{fd::AsRawFd, unix::fs::MetadataExt},
    path::{Path, PathBuf},
    process::{Child, ChildStdin, Command, Stdio},
    sync::{Arc, Mutex},
    thread,
    time::{Duration, Instant},
};

#[path = "limiter_rules.rs"]
mod limiter_rules;
use limiter_rules::{Ports, Rates, Rules};

pub const ARGUMENT: &str = "--limiter-worker";
const RATES: std::ops::RangeInclusive<u64> = 12_500..=1_250_000_000;
/// Download and upload.
const COLOURS: [Color32; 2] = [ACCENT, Color32::from_rgb(255, 184, 92)];

#[derive(Clone, PartialEq, Debug, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    download: bool,
    kbps: u32,
    upload: bool,
    upload_kbps: u32,
    megabytes: bool,
}
impl Default for Settings {
    fn default() -> Self {
        Self {
            download: true,
            kbps: 25000,
            upload: false,
            upload_kbps: 5000,
            megabytes: false,
        }
    }
}
impl Settings {
    fn rates(&self) -> Rates {
        [(self.download, self.kbps), (self.upload, self.upload_kbps)].map(|(on, kbps)| {
            if on {
                u64::from(kbps.clamp(100, 10_000_000)) * 125
            } else {
                0
            }
        })
    }
    fn divisor(&self) -> f64 {
        if self.megabytes { 8000. } else { 1000. }
    }
}

// ---------------------------------------------------------------------------
// Processes

/// All processes of one program. Wine programs share an executable, so those
/// are told apart by their name.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Debug)]
struct Target {
    name: String,
    exe: String,
}
fn target(pid: u32) -> Option<Target> {
    let exe = fs::read_link(format!("/proc/{pid}/exe")).ok()?;
    let exe = exe
        .to_string_lossy()
        .trim_end_matches(" (deleted)")
        .to_owned();
    let file = Path::new(&exe).file_name()?.to_string_lossy().into_owned();
    let name = if file.starts_with("wine") {
        fs::read_to_string(format!("/proc/{pid}/comm"))
            .ok()?
            .trim()
            .to_owned()
    } else {
        file
    };
    Some(Target { name, exe })
}
fn processes(uid: u32) -> Vec<(u32, Target)> {
    fs::read_dir("/proc")
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let pid = e.file_name().to_str()?.parse().ok()?;
            (e.metadata().ok()?.uid() == uid)
                .then(|| target(pid))
                .flatten()
                .map(|t| (pid, t))
        })
        .collect()
}

// ---------------------------------------------------------------------------
// Root helper

/// Local port and inode of each row in /proc/net/{tcp,udp}{,6}.
fn sockets(text: &str) -> impl Iterator<Item = (u64, u16)> + '_ {
    text.lines().skip(1).filter_map(|l| {
        let mut f = l.split_whitespace();
        let port = f.nth(1)?.rsplit(':').next()?;
        Some((f.nth(7)?.parse().ok()?, u16::from_str_radix(port, 16).ok()?))
    })
}
/// Ports in use by the app, or None once all its processes are gone.
fn ports(uid: u32, want: &Target) -> Option<Ports> {
    let mut running = false;
    let mut inodes = HashSet::new();
    for (pid, _) in processes(uid).into_iter().filter(|p| p.1 == *want) {
        running = true;
        for fd in fs::read_dir(format!("/proc/{pid}/fd"))
            .into_iter()
            .flatten()
            .flatten()
        {
            if let Ok(link) = fs::read_link(fd.path())
                && let Some(n) = link.to_str().and_then(|l| l.strip_prefix("socket:["))
                && let Ok(n) = n.trim_end_matches(']').parse::<u64>()
            {
                inodes.insert(n);
            }
        }
    }
    let mut found = Ports::new();
    for (file, l4) in [("tcp", 6), ("tcp6", 6), ("udp", 17), ("udp6", 17)] {
        let text = fs::read_to_string(format!("/proc/net/{file}")).unwrap_or_default();
        found.extend(
            sockets(&text)
                .filter(|s| s.1 != 0 && inodes.contains(&s.0))
                .map(|s| (l4, s.1)),
        );
    }
    running.then_some(found)
}
/// Limits for download and upload, as "3125000 0"; 0 only measures.
fn parse_rates(line: &str) -> Option<Rates> {
    let mut n = line
        .split(' ')
        .map(|s| s.parse().ok().filter(|r| *r == 0 || RATES.contains(r)));
    match (n.next(), n.next(), n.next()) {
        (Some(Some(down)), Some(Some(up)), None) => Some([down, up]),
        _ => None,
    }
}
fn parse_bytes(text: &str) -> Option<Rates> {
    let (down, up) = text.split_once(' ')?;
    Some([down.parse().ok()?, up.parse().ok()?])
}
/// The newest limits among the complete lines, which are taken out.
fn newest(pending: &mut Vec<u8>) -> Option<Rates> {
    let end = pending.iter().rposition(|b| *b == b'\n')?;
    let lines: Vec<u8> = pending.drain(..=end).collect();
    let text = String::from_utf8_lossy(&lines);
    text.lines().rev().find_map(parse_rates)
}

/// `--limiter-worker <download> <upload> <executable> <name>`, as root, with
/// limits in bytes per second. New limits arrive on stdin, transferred bytes
/// go to stdout.
pub fn worker(args: &[String]) -> i32 {
    match serve(args) {
        Ok(()) => 0,
        Err(e) => {
            let _ = writeln!(std::io::stdout(), "error {e}");
            1
        }
    }
}
fn serve(args: &[String]) -> Result<()> {
    let [down, up, exe, name] = args else {
        return Err("arguments".into());
    };
    let rates = parse_rates(&format!("{down} {up}"))
        .filter(|r| *r != [0, 0])
        .ok_or("rate")?;
    // Only processes of the user who approved the prompt can be limited.
    let uid = ["PKEXEC_UID", "SUDO_UID"]
        .iter()
        .find_map(|k| std::env::var(k).ok()?.parse::<u32>().ok())
        .ok_or("Start this through QUANT")?;
    // Closing stdin is the way to stop.
    // SAFETY: ignoring signals has no preconditions.
    unsafe {
        for s in [libc::SIGINT, libc::SIGTERM, libc::SIGHUP, libc::SIGPIPE] {
            libc::signal(s, libc::SIG_IGN);
        }
    }
    let want = Target {
        name: name.clone(),
        exe: exe.clone(),
    };
    let mut rules = Rules::start(rates, ports(uid, &want).ok_or("gone")?)?;
    let mut reported = Instant::now();
    let mut pending = Vec::new();
    let stdin = std::io::stdin();
    let mut out = std::io::stdout();
    loop {
        let mut fd = libc::pollfd {
            fd: stdin.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: one valid pollfd.
        if unsafe { libc::poll(&mut fd, 1, 200) } > 0 {
            // Read past the std buffer: it would hide queued limits from poll.
            let mut buf = [0u8; 256];
            // SAFETY: the buffer is valid for its whole length.
            let n = unsafe { libc::read(stdin.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len()) };
            if n <= 0 {
                return Ok(());
            }
            pending.extend_from_slice(&buf[..n as usize]);
            if let Some(next) = newest(&mut pending) {
                rules.set_rates(next)?;
            }
            if pending.len() > 64 {
                return Err("input".into());
            }
        }
        rules.set_ports(ports(uid, &want).ok_or("gone")?)?;
        rules.follow_links()?;
        if reported.elapsed() < Duration::from_millis(500) {
            continue;
        }
        reported = Instant::now();
        if let Some([down, up]) = rules.passed()
            && writeln!(out, "bytes {down} {up}")
                .and_then(|_| out.flush())
                .is_err()
        {
            return Ok(());
        }
    }
}

// ---------------------------------------------------------------------------
// Window

#[derive(Default)]
struct Live {
    bytes: Option<(Rates, Instant)>,
    speed: VecDeque<[f64; 2]>,
    ended: Option<String>,
}
struct Session {
    child: Child,
    // Closing it stops the helper; root processes cannot be killed from here.
    input: Option<ChildStdin>,
    live: Arc<Mutex<Live>>,
    rates: Rates,
}
impl Drop for Session {
    fn drop(&mut self) {
        self.input = None;
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(3) {
            if !matches!(self.child.try_wait(), Ok(None)) {
                return;
            }
            thread::sleep(Duration::from_millis(20));
        }
    }
}
impl Session {
    fn start(t: &Target, rates: Rates, ctx: eframe::egui::Context) -> Result<Self> {
        // Root cannot read a user's AppImage mount, only the image itself.
        let program = std::env::var_os("APPIMAGE")
            .map(PathBuf::from)
            .map_or_else(std::env::current_exe, Ok)
            .map_err(err)?;
        let mut child = Command::new("pkexec")
            .arg(program)
            .args([ARGUMENT, &rates[0].to_string(), &rates[1].to_string()])
            .args([&t.exe, &t.name])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("pkexec: {e}"))?;
        let input = child.stdin.take();
        let output = child.stdout.take().unwrap();
        let live = Arc::new(Mutex::new(Live::default()));
        let state = live.clone();
        thread::spawn(move || {
            for line in BufReader::new(output).lines().map_while(|l| l.ok()) {
                let mut s = state.lock().unwrap();
                if let Some(n) = line.strip_prefix("bytes ").and_then(parse_bytes) {
                    let now = Instant::now();
                    if let Some((before, at)) = s.bytes {
                        let seconds = (now - at).as_secs_f64();
                        s.speed
                            .push_back([0, 1].map(|d: usize| {
                                (n[d] as f64 - before[d] as f64).max(0.) / seconds
                            }));
                        if s.speed.len() > 120 {
                            s.speed.pop_front();
                        }
                    }
                    s.bytes = Some((n, now));
                } else if let Some(e) = line.strip_prefix("error ") {
                    s.ended = Some(e.to_owned());
                }
                ctx.request_repaint();
            }
            let mut s = state.lock().unwrap();
            let denied = s.bytes.is_none();
            s.ended
                .get_or_insert_with(|| if denied { "denied" } else { "stopped" }.into());
            ctx.request_repaint();
        });
        Ok(Self {
            child,
            input,
            live,
            rates,
        })
    }
}

#[derive(Default)]
pub struct Panel {
    session: Option<Session>,
    list: Option<BTreeMap<Target, usize>>,
    chosen: Option<Target>,
    search: String,
    message: String,
}
impl Panel {
    pub fn active(&self) -> bool {
        self.session.is_some()
    }

    fn graph(ui: &mut Ui, speed: &VecDeque<[f64; 2]>, limits: Rates) {
        let (r, _) = ui.allocate_exact_size(
            vec2(ui.available_width(), 110.),
            eframe::egui::Sense::hover(),
        );
        let p = ui.painter_at(r);
        p.rect_filled(r, 7, super::PANEL);
        let limits = limits.map(|l| l as f64);
        let top = speed
            .iter()
            .flatten()
            .copied()
            .chain(limits.map(|l| l * 1.25))
            .fold(12_500., f64::max);
        let y = |v: f64| r.bottom() - (v / top) as f32 * r.height();
        for (d, colour) in COLOURS.into_iter().enumerate() {
            if limits[d] > 0. {
                p.extend(eframe::egui::Shape::dashed_line(
                    &[r.left(), r.right()].map(|x| eframe::egui::pos2(x, y(limits[d]))),
                    (1.0_f32, colour),
                    6.,
                    4.,
                ));
            }
            let points: Vec<_> = speed
                .iter()
                .enumerate()
                .map(|(i, v)| eframe::egui::pos2(r.left() + r.width() * i as f32 / 119., y(v[d])))
                .collect();
            p.add(eframe::egui::Shape::line(points, (2.0_f32, colour)));
        }
    }

    pub fn ui(&mut self, ui: &mut Ui, en: bool, s: &mut Settings) {
        let t = |cs: &'static str, eng: &'static str| tr(en, cs, eng);
        for kbps in [&mut s.kbps, &mut s.upload_kbps] {
            *kbps = (*kbps).clamp(100, 10_000_000);
        }
        if let Some(e) = self
            .session
            .as_ref()
            .and_then(|x| x.live.lock().unwrap().ended.clone())
        {
            self.session = None;
            self.message = match e.as_str() {
                "denied" => t("Spuštění nebylo potvrzeno.", "Launch was not approved.").into(),
                "gone" => t(
                    "Vybraný program skončil. Vyber jiný.",
                    "The selected program exited. Choose another.",
                )
                .into(),
                _ => e,
            };
        }
        ui.horizontal(|ui| {
            ui.label(t("Limit rychlosti", "Speed limit"));
            ui.selectable_value(&mut s.megabytes, false, "Mb/s");
            ui.selectable_value(&mut s.megabytes, true, "MB/s");
        });
        let k = s.divisor();
        let names = [t("Stahování", "Download"), t("Odesílání", "Upload")];
        Grid::new("limits").show(ui, |ui| {
            let rows = [
                (&mut s.download, &mut s.kbps),
                (&mut s.upload, &mut s.upload_kbps),
            ];
            for ((on, kbps), name) in rows.into_iter().zip(names) {
                ui.checkbox(on, name);
                let mut n = f64::from(*kbps) / k;
                let field = DragValue::new(&mut n)
                    .range(100. / k..=10_000_000. / k)
                    .speed(0.1)
                    .update_while_editing(false)
                    .max_decimals(3);
                if ui.add_enabled(*on, field).changed() {
                    *kbps = (n * k).round() as u32;
                }
                for preset in [5u32, 10, 25, 50, 100] {
                    let value = preset * k as u32;
                    let label = SelectableLabel::new(*kbps == value, preset.to_string());
                    if ui.add_enabled(*on, label).clicked() {
                        *kbps = value;
                    }
                }
                ui.end_row();
            }
        });
        ui.add_space(6.);
        if let Some(x) = &mut self.session {
            let rates = s.rates();
            // Each change allows a new burst, so one drag counts as one.
            if x.rates != rates
                && !ui.input(|i| i.pointer.any_down())
                && let Some(pipe) = &mut x.input
                && writeln!(pipe, "{} {}", rates[0], rates[1]).is_ok()
            {
                x.rates = rates;
            }
            let name = self.chosen.as_ref().map_or("", |c| &c.name);
            let name = RichText::new(name).strong().color(TEXT);
            let live = x.live.lock().unwrap();
            if live.bytes.is_none() {
                ui.label(name);
                ui.horizontal(|ui| {
                    ui.spinner();
                    ui.label(t(
                        "Čekám na potvrzení správce…",
                        "Waiting for admin approval…",
                    ));
                });
            } else {
                let now = live.speed.back().copied().unwrap_or_default();
                let unit = if s.megabytes { "MB/s" } else { "Mb/s" };
                ui.horizontal_wrapped(|ui| {
                    ui.label(name);
                    for d in 0..2 {
                        ui.add_space(12.);
                        let text = format!("{} {:.2} {unit}", names[d], now[d] / 125. / k);
                        ui.colored_label(COLOURS[d], text);
                    }
                });
                Self::graph(ui, &live.speed, rates);
            }
            drop(live);
            if ui
                .horizontal(|ui| {
                    ui.add(
                        Button::new(t("Vypnout limit", "Stop limiting")).min_size(vec2(170., 36.)),
                    )
                })
                .inner
                .clicked()
            {
                self.session = None;
            }
            ui.colored_label(
                MUTED,
                t(
                    "Limit se vypne při ukončení QUANT.",
                    "The limit stops when QUANT exits.",
                ),
            );
            return;
        }
        if self.list.is_none() {
            // SAFETY: getuid cannot fail.
            let uid = unsafe { libc::getuid() };
            let mut list = BTreeMap::new();
            for (_, p) in processes(uid) {
                *list.entry(p).or_insert(0) += 1;
            }
            self.list = Some(list);
        }
        if ui
            .horizontal(|ui| {
                ui.add_enabled(
                    self.chosen.is_some() && (s.download || s.upload),
                    Button::new(
                        RichText::new(t("Zapnout limit", "Start limiting"))
                            .color(super::BG)
                            .family(super::bold_family()),
                    )
                    .fill(super::ACCENT)
                    .min_size(vec2(170., 36.)),
                )
            })
            .inner
            .clicked()
            && let Some(c) = &self.chosen
        {
            self.message.clear();
            match Session::start(c, s.rates(), ui.ctx().clone()) {
                Ok(x) => self.session = Some(x),
                Err(e) => self.message = e,
            }
        }
        if !self.message.is_empty() {
            ui.colored_label(RED, &self.message);
        }
        ui.colored_label(
            MUTED,
            t(
                "Vyžaduje nftables a souhlas správce.",
                "Requires nftables and admin approval.",
            ),
        );
        ui.horizontal(|ui| {
            ui.add(
                TextEdit::singleline(&mut self.search)
                    .margin(eframe::egui::Margin::symmetric(9, 7))
                    .desired_width(240.)
                    .hint_text(t("Hledat program", "Find a program")),
            );
            if ui.button(t("Obnovit", "Refresh")).clicked() {
                self.list = None;
            }
        });
        let query = self.search.to_lowercase();
        ScrollArea::vertical().id_salt("processes").show(ui, |ui| {
            for (p, n) in self.list.iter().flatten() {
                if !p.name.to_lowercase().contains(&query) {
                    continue;
                }
                let text = if *n > 1 {
                    format!("{}  ×{n}", p.name)
                } else {
                    p.name.clone()
                };
                if ui
                    .selectable_label(self.chosen.as_ref() == Some(p), text)
                    .on_hover_text(&p.exe)
                    .clicked()
                {
                    self.chosen = Some(p.clone());
                }
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn units_and_old_preferences() {
        let mut s = Settings::default();
        assert_eq!(s.rates(), [3_125_000, 0]);
        s.megabytes = true;
        assert_eq!(s.kbps as f64 / s.divisor(), 3.125);
        // As saved before uploads could be limited.
        let old: Settings = serde_json::from_str(r#"{"kbps":8000,"megabytes":true}"#).unwrap();
        assert_eq!(old.rates(), [1_000_000, 0]);
        assert_eq!((old.megabytes, old.upload_kbps), (true, 5000));
        let new = Settings {
            download: false,
            upload: true,
            ..old
        };
        assert_eq!(new.rates(), [0, 625_000]);
        let text = serde_json::to_string(&new).unwrap();
        assert_eq!(serde_json::from_str::<Settings>(&text).unwrap(), new);
    }

    #[test]
    fn reads_limits_strictly() {
        assert_eq!(parse_rates("3125000 0"), Some([3_125_000, 0]));
        assert_eq!(parse_rates("0 0"), Some([0, 0]));
        for bad in [
            "",
            "3125000",
            "3125000 ",
            "3125000 0 0",
            "12499 0",
            "0 1250000001",
            "-1 0",
            "99999999999999999999 0",
            "3125000 0;flush",
        ] {
            assert_eq!(parse_rates(bad), None, "{bad}");
        }
        let mut pending = b"20000 0\n30000 40000\nx\n500".to_vec();
        assert_eq!(newest(&mut pending), Some([30_000, 40_000]));
        assert_eq!(pending, b"500");
        assert_eq!(newest(&mut pending), None);
        assert_eq!(pending, b"500");
        assert_eq!(parse_bytes("7 12"), Some([7, 12]));
        assert_eq!(parse_bytes("7"), None);
    }

    #[test]
    fn reads_socket_rows() {
        let row = "  sl  local\n   0: 0100007F:1F9B 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 98765 1\n";
        assert_eq!(sockets(row).collect::<Vec<_>>(), [(98765, 8091)]);
    }

    #[test]
    fn finds_own_process_and_rejects_bad_arguments() {
        let uid = unsafe { libc::getuid() };
        assert!(processes(uid).iter().any(|p| p.0 == std::process::id()));
        for bad in [
            &["1", "0", "/x", "x"][..],
            &["0", "0", "/x", "x"],
            &["3125000", "/x", "x"],
            &[],
        ] {
            assert!(serve(&bad.iter().map(|s| s.to_string()).collect::<Vec<_>>()).is_err());
        }
    }

    fn run(line: &str) -> String {
        let mut words = line.split(' ');
        let out = Command::new(words.next().unwrap())
            .args(words)
            .output()
            .unwrap();
        let text = String::from_utf8_lossy(&out.stderr);
        assert!(out.status.success(), "{line}: {text}");
        String::from_utf8(out.stdout).unwrap()
    }
    /// Two network namespaces joined by a virtual cable.
    struct Net([String; 2]);
    impl Net {
        fn new() -> Self {
            let names = ["a", "b"].map(|n| format!("quant-{n}-{}", std::process::id()));
            for n in &names {
                run(&format!("ip netns add {n}"));
            }
            let net = Self(names);
            let [a, b] = &net.0;
            run(&format!(
                "ip -n {a} link add v0 type veth peer name v0 netns {b}"
            ));
            for (n, host) in [(a, 1), (b, 2)] {
                run(&format!("ip -n {n} addr add 10.99.7.{host}/24 dev v0"));
                run(&format!("ip -n {n} link set v0 up"));
            }
            net
        }
        fn spawn(&self, side: usize, line: &str) -> Child {
            Command::new("ip")
                .args(["netns", "exec", &self.0[side]])
                .args(line.split(' '))
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap()
        }
        /// The real helper, for a program of the user `nobody`.
        fn helper(&self, uid: u32, rates: Rates, exe: &str) -> Child {
            let test = std::env::current_exe().unwrap();
            let quant = test.ancestors().nth(2).unwrap().join("quant-linux");
            let quant = quant.display();
            let [down, up] = rates;
            self.spawn(
                0,
                &format!(
                    "env -u PKEXEC_UID SUDO_UID={uid} {quant} {ARGUMENT} {down} {up} {exe} iperf3"
                ),
            )
        }
        /// Number of tables the helper has in place.
        fn tables(&self, helper: &Child) -> usize {
            let list = run(&format!("ip netns exec {} nft list tables", self.0[0]));
            let name = format!("quant_limiter_{}", helper.id());
            list.lines().filter(|l| l.ends_with(&name)).count()
        }
        fn wait_tables(&self, helper: &Child, count: usize) {
            wait(&format!("{count} tables"), || self.tables(helper) == count);
        }
    }
    impl Drop for Net {
        fn drop(&mut self) {
            for n in &self.0 {
                let _ = Command::new("ip").args(["netns", "del", n]).status();
            }
        }
    }
    fn wait(what: &str, done: impl Fn() -> bool) {
        let start = Instant::now();
        while !done() {
            assert!(start.elapsed() < Duration::from_secs(5), "{what}");
            thread::sleep(Duration::from_millis(50));
        }
    }
    fn guard(helper: &Child) -> Option<i32> {
        let id = helper.id();
        let list = fs::read_to_string(format!("/proc/{id}/task/{id}/children")).ok()?;
        list.split(' ').filter_map(|p| p.parse().ok()).find(|p| {
            fs::read_to_string(format!("/proc/{p}/cmdline")).is_ok_and(|c| c.contains(ARGUMENT))
        })
    }
    fn kill(pid: i32, signal: i32) {
        // SAFETY: only used on processes of this test.
        assert_eq!(unsafe { libc::kill(pid, signal) }, 0);
    }
    /// Mean Mb/s over some seconds of iperf3's report on received data.
    fn mean(report: &str, tag: &str, seconds: std::ops::Range<usize>) -> f64 {
        let rows: Vec<f64> = report
            .lines()
            .filter(|l| l.contains(tag))
            .filter_map(|l| l.split("Bytes ").nth(1))
            .filter_map(|l| l.split_whitespace().next()?.parse().ok())
            .collect();
        let part = &rows[seconds];
        part.iter().sum::<f64>() / part.len() as f64
    }

    // As root, with nftables, iproute2, setpriv and iperf3 installed:
    //   cargo build --bin quant-linux
    //   cargo test --bin quant-linux real_traffic -- --ignored --nocapture
    // Everything happens inside two temporary network namespaces.
    #[test]
    #[ignore = "Needs root and network namespaces"]
    fn limits_real_traffic_and_cleans_up() {
        let net = Net::new();
        let exe = run("which iperf3");
        let exe = fs::canonicalize(exe.trim()).unwrap();
        let exe = exe.to_str().unwrap();
        let nobody = format!("setpriv --reuid=65534 --regid=65534 --clear-groups {exe}");
        let mbit = |n: u64| n * 125_000;

        // Speed: limits start on connections that already run, then change.
        let server = net.spawn(1, &format!("{exe} -s -1 -i 1 -f m"));
        thread::sleep(Duration::from_millis(500));
        let client = net.spawn(0, &format!("{nobody} -c 10.99.7.2 --bidir -t 19 -i 1 -f m"));
        thread::sleep(Duration::from_secs(1));
        let mut helper = net.helper(65534, [mbit(25), mbit(10)], exe);
        let mut input = helper.stdin.take().unwrap();
        thread::sleep(Duration::from_secs(6));
        writeln!(input, "{} {}", mbit(100), mbit(5)).unwrap();
        thread::sleep(Duration::from_secs(6));
        writeln!(input, "0 {}", mbit(5)).unwrap();
        let down = client.wait_with_output().unwrap().stdout;
        let down = String::from_utf8(down).unwrap();
        let up = String::from_utf8(server.wait_with_output().unwrap().stdout).unwrap();
        for (seconds, limits) in [(3..7, [25., 10.]), (9..13, [100., 5.])] {
            let got = [
                mean(&down, "[RX-C]", seconds.clone()),
                mean(&up, "[RX-S]", seconds),
            ];
            println!("limits {limits:?} Mb/s, measured {got:.1?}");
            for (got, limit) in got.into_iter().zip(limits) {
                assert!((got / limit - 1.).abs() < 0.25, "{got} at {limit}");
            }
        }
        let free = mean(&down, "[RX-C]", 15..18);
        let slow = mean(&up, "[RX-S]", 15..18);
        println!("download switched off: {free:.0} Mb/s, upload at 5: {slow:.1}");
        assert!(free > 200. && (3.75..6.25).contains(&slow));
        // The target is gone, which ends the helper as well.
        let said = helper.wait_with_output().unwrap().stdout;
        let said = String::from_utf8(said).unwrap();
        assert!(said.ends_with("error gone\n"), "{said}");
        assert!(
            parse_bytes(said.lines().next().unwrap().strip_prefix("bytes ").unwrap()).is_some()
        );
        drop(input);

        // Clean-up, next to another helper whose tables have to stay.
        let mut target = net.spawn(0, &format!("{nobody} -s"));
        thread::sleep(Duration::from_millis(300));
        let start = || {
            let helper = net.helper(65534, [mbit(25), mbit(10)], exe);
            net.wait_tables(&helper, 2);
            helper
        };
        let mut other = start();
        let _other_open = other.stdin.take();
        let mut helper = start();
        let watcher = guard(&helper).unwrap();
        drop(helper.stdin.take());
        assert!(helper.wait().unwrap().success());
        assert_eq!(net.tables(&helper), 0);
        assert!(!Path::new(&format!("/proc/{watcher}")).exists());
        for signal in [libc::SIGKILL, libc::SIGABRT] {
            let mut helper = start();
            let watcher = guard(&helper).unwrap();
            kill(helper.id() as i32, signal);
            helper.wait().unwrap();
            net.wait_tables(&helper, 0);
            // Whoever adopts it may take a moment to reap it.
            wait("guard", || {
                fs::read(format!("/proc/{watcher}/cmdline")).map_or(true, |c| c.is_empty())
            });
        }
        // Without its guard the helper cleans up itself, and when both are
        // killed the next helper does.
        for both in [false, true] {
            let mut helper = start();
            kill(guard(&helper).unwrap(), libc::SIGKILL);
            if both {
                kill(helper.id() as i32, libc::SIGKILL);
            }
            drop(helper.stdin.take());
            helper.wait().unwrap();
            if both {
                assert_eq!(net.tables(&helper), 2);
                let mut next = start();
                drop(next.stdin.take());
                next.wait().unwrap();
            }
            assert_eq!(net.tables(&helper), 0);
        }
        // Another user's program is off limits.
        let mut foreign = net.helper(65533, [mbit(25), 0], exe);
        let _open = foreign.stdin.take();
        let said = foreign.wait_with_output().unwrap().stdout;
        assert_eq!(said, b"error gone\n");

        assert_eq!(net.tables(&other), 2);
        target.kill().unwrap();
        target.wait().unwrap();
        let said = other.wait_with_output().unwrap().stdout;
        assert!(said.ends_with(b"error gone\n"));
        let left = run(&format!("ip netns exec {} nft list tables", net.0[0]));
        assert_eq!(left, "");
    }
}
