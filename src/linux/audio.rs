//! App mixer, Microphone and AI Voice Changer on PipeWire or PulseAudio.
//!
//! Everything goes through `pactl`, `parec` and `pacat`, which talk to both
//! sound servers. Virtual microphones are a null sink plus a remapped source
//! and disappear together with the tool that opened them.
use super::{ACCENT, MUTED, RED, TEXT, tr};
use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use eframe::egui::{
    Button, ComboBox, Context, ProgressBar, RichText, ScrollArea, Slider, Ui, vec2,
};
use quant::engine::{self, Result, err};
use serde::{Deserialize, Serialize};
use serde_json::{Value as V, json};
use std::{
    collections::HashMap,
    io::{Read, Write},
    path::Path,
    process::{Child, Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU32, Ordering::SeqCst},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

const FRAME: usize = nnnoiseless::DenoiseState::FRAME_SIZE;

fn command(name: &str) -> Command {
    let mut cmd = engine::hidden(Command::new(engine::tool(name)));
    // pactl prints its JSON through the C locale; UTF-8 keeps device names.
    cmd.env("LC_ALL", "C.UTF-8");
    cmd
}

pub fn pactl(args: &[&str]) -> Result<String> {
    let out = command("pactl")
        .args(args)
        .stderr(Stdio::piped())
        .output()
        .map_err(|e| format!("pactl: {e}"))?;
    if !out.status.success() {
        return Err(format!(
            "pactl: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

fn list(kind: &str) -> Result<Vec<V>> {
    let text = pactl(&["-f", "json", "list", kind])?;
    if text.is_empty() {
        return Ok(Vec::new());
    }
    serde_json::from_str(&text).map_err(err)
}

#[derive(Clone, Debug, PartialEq)]
pub struct Row {
    /// Stream index or device name, as pactl expects it.
    pub id: String,
    pub name: String,
    pub detail: String,
    pub volume: u32,
    pub muted: bool,
}

fn percent(v: &V) -> u32 {
    v["volume"]
        .as_object()
        .into_iter()
        .flat_map(|m| m.values())
        .filter_map(|c| c["value"].as_u64())
        .max()
        .map_or(0, |v| (v as f64 * 100. / 65536.).round() as u32)
}

fn stream(v: &V) -> Option<Row> {
    let p = &v["properties"];
    let text = |key: &str| p[key].as_str().filter(|s| !s.is_empty() && *s != "(null)");
    let name = text("application.name")
        .or_else(|| text("application.process.binary"))
        .or_else(|| text("node.name"))?;
    Some(Row {
        id: v["index"].as_u64()?.to_string(),
        name: name.to_owned(),
        detail: text("media.name").unwrap_or_default().to_owned(),
        volume: percent(v),
        muted: v["mute"].as_bool().unwrap_or(false),
    })
}

fn device(v: &V) -> Option<Row> {
    let id = v["name"].as_str()?.to_owned();
    let p = &v["properties"];
    let label = [&v["description"], &p["device.description"], &p["node.nick"]]
        .into_iter()
        .filter_map(V::as_str)
        .find(|s| !s.is_empty() && *s != "(null)")
        .unwrap_or(&id)
        .to_owned();
    Some(Row {
        name: label,
        detail: String::new(),
        volume: percent(v),
        muted: v["mute"].as_bool().unwrap_or(false),
        id,
    })
}

pub fn outputs() -> Result<Vec<Row>> {
    Ok(list("sinks")?
        .iter()
        .filter_map(device)
        .filter(|r| !r.id.starts_with("quant_"))
        .collect())
}

/// Real microphones: monitors of outputs and QUANT's own sources are left out.
pub fn inputs() -> Result<Vec<Row>> {
    Ok(list("sources")?
        .iter()
        .filter(|v| {
            v["monitor_source"].as_str().unwrap_or_default().is_empty()
                && v["properties"]["device.class"] != "monitor"
        })
        .filter_map(device)
        .filter(|r| !r.id.starts_with("quant_") && !r.id.ends_with(".monitor"))
        .collect())
}

/// A child process that ends together with its owner.
pub struct Proc(pub Child);
impl Drop for Proc {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn format_args(format: &str, channels: u32, latency: u32) -> [String; 5] {
    [
        "--raw".into(),
        format!("--format={format}"),
        "--rate=48000".into(),
        format!("--channels={channels}"),
        format!("--latency-msec={latency}"),
    ]
}

/// Raw 48 kHz audio from a source, or from the default output's monitor.
pub fn record(source: &str, format: &str, channels: u32) -> Result<(Proc, impl Read + use<>)> {
    let mut child = command("parec")
        .args(format_args(format, channels, 20))
        .arg(format!(
            "--device={}",
            if source.is_empty() {
                "@DEFAULT_SOURCE@"
            } else {
                source
            }
        ))
        .arg("--client-name=QUANT")
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("parec: {e}"))?;
    let out = child.stdout.take().unwrap();
    Ok((Proc(child), out))
}

/// Mono 48 kHz f32 playback into a sink, from a bounded queue.
pub struct Player {
    _proc: Proc,
    pub tx: mpsc::SyncSender<Vec<f32>>,
}
impl Player {
    pub fn open(sink: &str) -> Result<Self> {
        let mut child = command("pacat")
            .arg("--playback")
            .args(format_args("float32le", 1, 40))
            .arg(format!("--device={sink}"))
            .arg("--client-name=QUANT")
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("pacat: {e}"))?;
        let mut pipe = child.stdin.take().unwrap();
        let (tx, rx) = mpsc::sync_channel::<Vec<f32>>(8);
        thread::spawn(move || {
            for block in rx {
                let bytes: Vec<u8> = block
                    .iter()
                    .flat_map(|x| x.clamp(-1., 1.).to_le_bytes())
                    .collect();
                if pipe.write_all(&bytes).is_err() {
                    break;
                }
            }
        });
        Ok(Self {
            _proc: Proc(child),
            tx,
        })
    }
}

struct Module(String);
impl Module {
    fn load(args: &[&str]) -> Result<Self> {
        let mut all = vec!["load-module"];
        all.extend(args);
        Ok(Self(pactl(&all)?))
    }
}
impl Drop for Module {
    fn drop(&mut self) {
        let _ = pactl(&["unload-module", &self.0]);
    }
}

/// A microphone other apps can select. Sound played into `sink` comes out of it.
pub struct VirtualMic {
    // Dropped in order: the source before the sink it reads from.
    _source: Module,
    _sink: Module,
    pub sink: String,
    #[cfg(test)]
    source: String,
}
static SERIAL: AtomicU32 = AtomicU32::new(0);
impl VirtualMic {
    pub fn open(label: &str) -> Result<Self> {
        remove_stale();
        let id = format!("{}_{}", std::process::id(), SERIAL.fetch_add(1, SeqCst));
        let sink = format!("quant_sink_{id}");
        let source = format!("quant_mic_{id}");
        let sink_module = Module::load(&[
            "module-null-sink",
            &format!("sink_name={sink}"),
            "rate=48000",
            &format!("sink_properties=device.description={label}-Bus"),
        ])?;
        let source_module = Module::load(&[
            "module-remap-source",
            &format!("master={sink}.monitor"),
            &format!("source_name={source}"),
            &format!("source_properties=device.description={label}"),
        ])?;
        Ok(Self {
            _source: source_module,
            _sink: sink_module,
            sink,
            #[cfg(test)]
            source,
        })
    }
}

fn stale(line: &str, alive: impl Fn(u32) -> bool) -> Option<&str> {
    let (_, rest) = line
        .split_once("=quant_sink_")
        .or_else(|| line.split_once("=quant_mic_"))?;
    let pid = rest.split('_').next()?.parse().ok()?;
    (!alive(pid))
        .then(|| line.split_whitespace().next())
        .flatten()
}

/// Devices left behind by a QUANT process that was killed.
fn remove_stale() {
    let Ok(text) = pactl(&["list", "short", "modules"]) else {
        return;
    };
    let alive = |pid: u32| Path::new(&format!("/proc/{pid}")).exists();
    // Newest first, so remapped sources go before their sinks.
    for line in text.lines().rev() {
        if let Some(id) = stale(line, alive) {
            let _ = pactl(&["unload-module", id]);
        }
    }
}

// ---------------------------------------------------------------------------
// Background reader for the mixer and microphone screens

#[derive(Default, Clone)]
struct View {
    outputs: Vec<Row>,
    apps: Vec<Row>,
    inputs: Vec<Row>,
    default_input: String,
    error: String,
    ready: bool,
}
impl View {
    fn read() -> Self {
        let load = || -> Result<Self> {
            let mut apps: Vec<_> = list("sink-inputs")?.iter().filter_map(stream).collect();
            apps.sort_by_key(|r| (r.name.to_lowercase(), r.id.clone()));
            Ok(Self {
                outputs: outputs()?,
                apps,
                inputs: inputs()?,
                default_input: pactl(&["get-default-source"])?,
                error: String::new(),
                ready: true,
            })
        };
        load().unwrap_or_else(|e| Self {
            error: e,
            ready: true,
            ..Default::default()
        })
    }
}

struct Worker {
    tx: mpsc::Sender<Vec<String>>,
    view: Arc<Mutex<View>>,
}
impl Worker {
    fn start(ctx: Context) -> Self {
        let (tx, rx) = mpsc::channel::<Vec<String>>();
        let view = Arc::new(Mutex::new(View::default()));
        let out = view.clone();
        thread::spawn(move || {
            loop {
                let next = View::read();
                *out.lock().unwrap() = next;
                ctx.request_repaint();
                match rx.recv_timeout(Duration::from_millis(900)) {
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                    Err(_) => continue,
                    Ok(first) => {
                        // Dragging a slider queues many volumes; keep the last one.
                        let mut latest = vec![first];
                        while let Ok(next) = rx.try_recv() {
                            latest.retain(|c| c[..2] != next[..2]);
                            latest.push(next);
                        }
                        for cmd in latest {
                            let args: Vec<&str> = cmd.iter().map(String::as_str).collect();
                            if let Err(e) = pactl(&args) {
                                out.lock().unwrap().error = e;
                            }
                        }
                    }
                }
            }
        });
        Self { tx, view }
    }
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Debug)]
#[serde(default)]
pub struct Settings {
    pub mic: String,
    pub pitch: f32,
    pub tone: f32,
    pub gain: f32,
    /// w-okada server on this computer instead of the built-in effect.
    pub model: bool,
    pub port: u16,
}
impl Default for Settings {
    fn default() -> Self {
        Self {
            mic: String::new(),
            pitch: 0.,
            tone: 0.,
            gain: 100.,
            model: false,
            port: 18888,
        }
    }
}

#[derive(Default)]
pub struct Panel {
    worker: Option<Worker>,
    edits: HashMap<String, (u32, Instant)>,
    listening: Option<Module>,
    voice: Option<Voice>,
    message: String,
    shown: bool,
}

fn level(ui: &mut Ui, muted: bool, value: &mut u32, max: u32) -> (bool, bool) {
    let mut toggled = false;
    let mut changed = false;
    ui.horizontal(|ui| {
        toggled = ui
            .add_sized([34., 26.], Button::new(if muted { "🔇" } else { "🔊" }))
            .clicked();
        ui.spacing_mut().slider_width = (ui.available_width() - 80.).max(80.);
        changed = ui
            .add_enabled(!muted, Slider::new(value, 0..=max).suffix(" %"))
            .changed();
    });
    (toggled, changed)
}

impl Panel {
    pub fn active(&self) -> bool {
        self.voice.is_some()
    }

    /// Leaving the tool stops live monitoring and polling. The voice changer
    /// keeps running so it can be used while another tool is open.
    pub fn idle(&mut self) {
        if !self.shown {
            self.worker = None;
            self.listening = None;
            self.edits.clear();
        }
        self.shown = false;
    }

    fn view(&mut self, ctx: &Context) -> View {
        self.shown = true;
        self.worker
            .get_or_insert_with(|| Worker::start(ctx.clone()))
            .view
            .lock()
            .unwrap()
            .clone()
    }

    fn send(&self, args: [&str; 3]) {
        if let Some(w) = &self.worker {
            let _ = w.tx.send(args.map(str::to_owned).to_vec());
        }
    }

    fn row(&mut self, ui: &mut Ui, r: &Row, kind: &str, max: u32) {
        let key = format!("{kind}{}", r.id);
        self.edits
            .retain(|_, (_, t)| t.elapsed() < Duration::from_millis(1500));
        let mut value = self.edits.get(&key).map_or(r.volume, |e| e.0);
        ui.push_id(&key, |ui| {
            ui.horizontal(|ui| {
                ui.label(RichText::new(&r.name).strong().color(TEXT));
                if !r.detail.is_empty() {
                    ui.add(
                        eframe::egui::Label::new(RichText::new(&r.detail).size(12.).color(MUTED))
                            .truncate(),
                    );
                }
            });
            let (toggled, changed) = level(ui, r.muted, &mut value, max);
            if toggled {
                self.send([
                    &format!("set-{kind}-mute"),
                    &r.id,
                    if r.muted { "0" } else { "1" },
                ]);
            }
            if changed {
                self.edits.insert(key.clone(), (value, Instant::now()));
                self.send([&format!("set-{kind}-volume"), &r.id, &format!("{value}%")]);
            }
        });
        ui.add_space(6.);
    }

    pub fn mixer(&mut self, ui: &mut Ui, en: bool) {
        let view = self.view(ui.ctx());
        if !view.error.is_empty() {
            ui.colored_label(RED, &view.error);
        }
        if !view.ready {
            ui.spinner();
            return;
        }
        ScrollArea::vertical().id_salt("mixer").show(ui, |ui| {
            ui.label(RichText::new(tr(en, "Aplikace", "Apps")).size(15.).strong());
            if view.apps.is_empty() {
                ui.colored_label(
                    MUTED,
                    tr(
                        en,
                        "Žádná aplikace teď nepřehrává zvuk.",
                        "No app is playing sound right now.",
                    ),
                );
            }
            for r in &view.apps {
                self.row(ui, r, "sink-input", 200);
            }
            ui.separator();
            ui.label(
                RichText::new(tr(en, "Výstupy", "Outputs"))
                    .size(15.)
                    .strong(),
            );
            for r in &view.outputs {
                self.row(ui, r, "sink", 150);
            }
            ui.colored_label(
                MUTED,
                tr(
                    en,
                    "Nad 100 % se zvuk zesiluje a může zkreslovat.",
                    "Above 100% the sound is amplified and may distort.",
                ),
            );
        });
    }

    fn pick_mic(ui: &mut Ui, en: bool, inputs: &[Row], mic: &mut String, fallback: &str) {
        if !inputs.iter().any(|r| r.id == *mic) {
            *mic = inputs
                .iter()
                .find(|r| r.id == fallback)
                .or(inputs.first())
                .map(|r| r.id.clone())
                .unwrap_or_default();
        }
        let name = inputs
            .iter()
            .find(|r| r.id == *mic)
            .map_or(tr(en, "Žádný mikrofon", "No microphone"), |r| &r.name);
        ComboBox::from_id_salt("pulse-mic")
            .width(ui.available_width().min(420.))
            .selected_text(name)
            .show_ui(ui, |ui| {
                for r in inputs {
                    ui.selectable_value(mic, r.id.clone(), &r.name);
                }
            });
    }

    pub fn microphone(&mut self, ui: &mut Ui, en: bool, s: &mut Settings) {
        let view = self.view(ui.ctx());
        if !view.error.is_empty() {
            ui.colored_label(RED, &view.error);
        }
        let before = s.mic.clone();
        Self::pick_mic(ui, en, &view.inputs, &mut s.mic, &view.default_input);
        if before != s.mic {
            self.listening = None;
        }
        let Some(row) = view.inputs.iter().find(|r| r.id == s.mic).cloned() else {
            return;
        };
        ui.add_space(8.);
        self.row(ui, &row, "source", 300);
        let shown = self
            .edits
            .get(&format!("source{}", row.id))
            .map_or(row.volume, |e| e.0);
        // PulseAudio volumes are cubic: 200 % is +18 dB.
        ui.colored_label(
            MUTED,
            if shown == 0 {
                "−∞ dB".into()
            } else {
                format!("{:+.1} dB", 60. * (shown as f32 / 100.).log10())
            },
        );
        ui.add_space(8.);
        let on = self.listening.is_some();
        if ui
            .add(
                Button::new(if on {
                    tr(en, "Vypnout odposlech", "Stop listening")
                } else {
                    tr(en, "Poslechnout se", "Listen to yourself")
                })
                .min_size(vec2(180., 34.)),
            )
            .clicked()
        {
            self.message.clear();
            if on {
                self.listening = None;
            } else {
                match Module::load(&[
                    "module-loopback",
                    &format!("source={}", row.id),
                    "latency_msec=30",
                ]) {
                    Ok(m) => self.listening = Some(m),
                    Err(e) => self.message = e,
                }
            }
        }
        ui.colored_label(
            MUTED,
            tr(
                en,
                "Použij sluchátka, jinak vznikne zpětná vazba. Odchod z nástroje odposlech ukončí.",
                "Use headphones to avoid feedback. Leaving the tool stops listening.",
            ),
        );
        if !self.message.is_empty() {
            ui.colored_label(RED, &self.message);
        }
    }

    pub fn voice(&mut self, ui: &mut Ui, en: bool, s: &mut Settings) {
        let view = self.view(ui.ctx());
        if !view.error.is_empty() {
            ui.colored_label(RED, &view.error);
        }
        if let Some(e) = self
            .voice
            .as_ref()
            .and_then(|v| v.error.lock().unwrap().take())
        {
            self.voice = None;
            self.message = e;
        }
        let on = self.voice.is_some();
        ui.add_enabled_ui(!on, |ui| {
            Self::pick_mic(ui, en, &view.inputs, &mut s.mic, &view.default_input);
            ui.horizontal(|ui| {
                ui.selectable_value(&mut s.model, false, tr(en, "Efekt", "Effect"));
                ui.selectable_value(&mut s.model, true, "w-okada");
            });
        });
        ui.add_space(6.);
        if s.model {
            ui.horizontal(|ui| {
                ui.label(tr(en, "Místní port", "Local port"));
                ui.add_enabled(
                    !on,
                    eframe::egui::DragValue::new(&mut s.port).range(1..=65535),
                );
            });
            ui.colored_label(
                MUTED,
                tr(
                    en,
                    "Spusť server w-okada na tomto počítači a vyber v něm model.",
                    "Run the w-okada server on this computer and choose a model there.",
                ),
            );
        } else {
            ui.horizontal(|ui| {
                for (cs, eng, pitch, tone) in [
                    ("Hluboký", "Deep", -5., 0.),
                    ("Původní", "Natural", 0., 0.),
                    ("Vysoký", "High", 5., 0.2),
                    ("Rádio", "Radio", 0., 0.9),
                ] {
                    let chosen = s.pitch == pitch && s.tone == tone;
                    if ui.selectable_label(chosen, tr(en, cs, eng)).clicked() {
                        (s.pitch, s.tone) = (pitch, tone);
                    }
                }
            });
            ui.add(Slider::new(&mut s.pitch, -12.0..=12.0).text(tr(
                en,
                "Výška (půltóny)",
                "Pitch (semitones)",
            )));
            ui.add(Slider::new(&mut s.tone, 0.0..=1.0).text(tr(en, "Jas", "Brightness")));
        }
        ui.add(Slider::new(&mut s.gain, 0.0..=200.0).suffix(" %").text(tr(
            en,
            "Hlasitost",
            "Volume",
        )));
        ui.add_space(8.);
        if let Some(v) = &self.voice {
            *v.live.lock().unwrap() = (s.pitch, s.tone, s.gain / 100.);
            let peak = f32::from_bits(v.peak.load(SeqCst));
            ui.add(
                ProgressBar::new(peak.min(1.))
                    .desired_height(10.)
                    .fill(ACCENT),
            );
            ui.ctx().request_repaint_after(Duration::from_millis(60));
            ui.label(tr(
                en,
                "V Discordu nebo hře vyber mikrofon „QUANT-Voice“.",
                "Choose the \"QUANT-Voice\" microphone in Discord or your game.",
            ));
            if ui
                .add(Button::new(tr(en, "Vypnout", "Stop")).min_size(vec2(180., 36.)))
                .clicked()
            {
                self.voice = None;
            }
        } else if ui
            .add_enabled(
                !s.mic.is_empty(),
                Button::new(
                    RichText::new(tr(en, "Zapnout měnič hlasu", "Start voice changer")).strong(),
                )
                .min_size(vec2(180., 36.)),
            )
            .clicked()
        {
            match Voice::start(s) {
                Ok(v) => {
                    self.voice = Some(v);
                    self.message.clear();
                }
                Err(e) => self.message = e,
            }
        }
        if !self.message.is_empty() {
            ui.colored_label(RED, &self.message);
        }
    }
}

// ---------------------------------------------------------------------------
// Voice changer. The effect is the same as in the Windows app.

struct Effect {
    net: Box<nnnoiseless::DenoiseState<'static>>,
    delay: [f32; 2048],
    pos: usize,
    phase: f32,
    low: f32,
}
impl Effect {
    fn new() -> Self {
        Self {
            net: nnnoiseless::DenoiseState::new(),
            delay: [0.; 2048],
            pos: 0,
            phase: 0.,
            low: 0.,
        }
    }
    fn sample(&self, phase: f32) -> f32 {
        let d = phase * 1680. + 2.;
        let j = (self.pos + 2048 - d as usize) % 2048;
        let x = self.delay[j] * (1. - d.fract()) + self.delay[(j + 2047) % 2048] * d.fract();
        x * (std::f32::consts::PI * phase).sin().powi(2)
    }
    fn process(&mut self, frame: &mut [f32], semitones: f32, tone: f32) {
        let pitch = 2f32.powf(semitones / 12.);
        let mut clean = [0.; FRAME];
        for v in frame.iter_mut() {
            *v *= 32768.;
        }
        self.net.process_frame(&mut clean, frame);
        for (v, x) in frame.iter_mut().zip(clean) {
            let dry = x / 32768.;
            self.delay[self.pos] = dry;
            let y = if semitones == 0. {
                dry
            } else {
                self.sample(self.phase) + self.sample((self.phase + 0.5).fract())
            };
            self.phase = (self.phase + (1. - pitch) / 1680.).rem_euclid(1.);
            self.pos = (self.pos + 1) % 2048;
            self.low += 0.12 * (y - self.low);
            *v = (y + tone * (y - 1.6 * self.low)).clamp(-1., 1.);
        }
    }
}

/// w-okada REST bridge. The destination is always this computer.
fn convert(port: u16, frame: &[f32], seq: u64) -> Result<Vec<f32>> {
    let data: Vec<u8> = frame
        .iter()
        .flat_map(|x| ((x.clamp(-1., 1.) * 32767.) as i16).to_le_bytes())
        .collect();
    let body = json!({"timestamp":seq,"buffer":B64.encode(data)}).to_string();
    let mut socket = std::net::TcpStream::connect_timeout(
        &([127, 0, 0, 1], port).into(),
        Duration::from_secs(1),
    )
    .map_err(|e| format!("w-okada: {e}"))?;
    let limit = Some(Duration::from_secs(2));
    socket.set_read_timeout(limit).map_err(err)?;
    socket.set_write_timeout(limit).map_err(err)?;
    write!(
        socket,
        "POST /test HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    )
    .map_err(err)?;
    let mut response = String::new();
    socket
        .take(262144)
        .read_to_string(&mut response)
        .map_err(err)?;
    let (headers, json) = response.split_once("\r\n\r\n").ok_or("HTTP")?;
    if !headers.starts_with("HTTP/1.1 200") {
        return Err("w-okada REST /test".into());
    }
    let reply: V = serde_json::from_str(json).map_err(err)?;
    let raw = B64
        .decode(
            reply["changedVoiceBase64"]
                .as_str()
                .ok_or("w-okada model")?,
        )
        .map_err(err)?;
    if raw.is_empty() || raw.len() > frame.len() * 4 || raw.len() % 2 != 0 {
        return Err("Invalid model response".into());
    }
    Ok(raw
        .chunks_exact(2)
        .map(|p| i16::from_le_bytes([p[0], p[1]]) as f32 / 32768.)
        .collect())
}

struct Voice {
    // Closing the recorder ends the worker thread, which owns the player.
    _input: Proc,
    _mic: VirtualMic,
    running: Arc<AtomicBool>,
    live: Arc<Mutex<(f32, f32, f32)>>,
    peak: Arc<AtomicU32>,
    error: Arc<Mutex<Option<String>>>,
}
impl Drop for Voice {
    fn drop(&mut self) {
        self.running.store(false, SeqCst);
    }
}
impl Voice {
    fn start(s: &Settings) -> Result<Self> {
        let mic = VirtualMic::open("QUANT-Voice")?;
        let player = Player::open(&mic.sink)?;
        let (input, mut audio) = record(&s.mic, "float32le", 1)?;
        let running = Arc::new(AtomicBool::new(true));
        let live = Arc::new(Mutex::new((s.pitch, s.tone, s.gain / 100.)));
        let peak = Arc::new(AtomicU32::new(0));
        let error = Arc::new(Mutex::new(None));
        let (active, params, meter, failed) =
            (running.clone(), live.clone(), peak.clone(), error.clone());
        let port = s.model.then_some(s.port);
        thread::spawn(move || {
            let block = if port.is_some() { 6144 } else { FRAME };
            let mut bytes = vec![0u8; block * 4];
            let mut effect = Effect::new();
            let mut seq = 0;
            while active.load(SeqCst) {
                if audio.read_exact(&mut bytes).is_err() {
                    if active.load(SeqCst) {
                        *failed.lock().unwrap() = Some("Microphone disconnected".into());
                    }
                    break;
                }
                let mut frame: Vec<f32> = bytes
                    .chunks_exact(4)
                    .map(|b| f32::from_le_bytes(b.try_into().unwrap()))
                    .collect();
                let (pitch, tone, gain) = *params.lock().unwrap();
                if let Some(port) = port {
                    seq += 1;
                    match convert(port, &frame, seq) {
                        Ok(out) => frame = out,
                        Err(e) => {
                            *failed.lock().unwrap() = Some(e);
                            break;
                        }
                    }
                } else {
                    effect.process(&mut frame, pitch, tone);
                }
                let mut top = 0f32;
                for x in &mut frame {
                    *x = (*x * gain).clamp(-1., 1.);
                    top = top.max(x.abs());
                }
                meter.store(top.to_bits(), SeqCst);
                if let Err(mpsc::TrySendError::Disconnected(_)) = player.tx.try_send(frame) {
                    *failed.lock().unwrap() = Some("Virtual microphone closed".into());
                    break;
                }
            }
        });
        Ok(Self {
            _input: input,
            _mic: mic,
            running,
            live,
            peak,
            error,
        })
    }
}

#[cfg(test)]
pub fn inputs_of_quant() -> Vec<String> {
    let prefix = format!("quant_mic_{}_", std::process::id());
    list("sources")
        .unwrap()
        .iter()
        .filter_map(|v| v["name"].as_str())
        .filter(|n| n.starts_with(&prefix))
        .map(str::to_owned)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_pactl_streams_and_devices() {
        let v = json!({"index":7,"mute":true,"volume":{"front-left":{"value":98304},"front-right":{"value":65536}},
            "properties":{"application.name":"Hra č","media.name":"music"}});
        let r = stream(&v).unwrap();
        assert_eq!((r.id.as_str(), r.volume, r.muted), ("7", 150, true));
        assert_eq!((r.name.as_str(), r.detail.as_str()), ("Hra č", "music"));
        // PipeWire prints "(null)" when a description is missing.
        let d = json!({"name":"alsa_input.x","description":"(null)","volume":{},"properties":{"device.description":"Mic"}});
        assert_eq!(device(&d).unwrap().name, "Mic");
        assert!(stream(&json!({"index":1,"properties":{}})).is_none());
    }

    #[test]
    fn only_dead_processes_lose_their_devices() {
        let line = "42\tmodule-null-sink\tsink_name=quant_sink_123_0 rate=48000";
        assert_eq!(stale(line, |_| false), Some("42"));
        assert_eq!(stale(line, |pid| pid == 123), None);
        assert_eq!(
            stale("43\tmodule-null-sink\tsink_name=other", |_| false),
            None
        );
    }

    #[test]
    fn effect_keeps_blocks_finite() {
        let mut e = Effect::new();
        for semitones in [-12., 0., 12.] {
            for n in 0..40 {
                let mut f: Vec<f32> = (0..FRAME)
                    .map(|i| ((n * FRAME + i) as f32 * 0.05).sin() * 0.4)
                    .collect();
                e.process(&mut f, semitones, 1.);
                assert!(f.iter().all(|x| x.is_finite() && x.abs() <= 1.));
            }
        }
    }

    #[test]
    #[ignore = "Creates a temporary virtual microphone on the running sound server"]
    fn sound_travels_through_the_virtual_microphone() {
        let source;
        {
            let mic = VirtualMic::open("QUANT-Test").unwrap();
            source = mic.source.clone();
            let player = Player::open(&mic.sink).unwrap();
            let (_rec, mut audio) = record(&mic.source, "float32le", 1).unwrap();
            let tx = player.tx.clone();
            thread::spawn(move || {
                for n in 0..300 {
                    let block = (0..FRAME)
                        .map(|i| ((n * FRAME + i) as f32 * 0.0576).sin() * 0.5)
                        .collect();
                    if tx.send(block).is_err() {
                        break;
                    }
                }
            });
            let mut peak = 0f32;
            let mut buf = vec![0u8; 48000 * 4 * 2];
            audio.read_exact(&mut buf).unwrap();
            for b in buf.chunks_exact(4) {
                peak = peak.max(f32::from_le_bytes(b.try_into().unwrap()).abs());
            }
            assert!((0.4..0.6).contains(&peak), "{peak}");
        }
        assert!(
            !pactl(&["list", "short", "sources"])
                .unwrap()
                .contains(&source)
        );
    }
}
