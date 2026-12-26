use super::*;
use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use layout::{green, MUTED, RED, tr};
use std::{
    collections::VecDeque,
    io::{Read, Write},
    sync::atomic::AtomicU32,
    thread,
};
use quant::mac::{audio, microphone};
type Res<T> = std::result::Result<T, Box<dyn std::error::Error>>;

struct Effect {
    net: Box<nnnoiseless::DenoiseState<'static>>,
    delay: [f32; 2048],
    pos: usize,
    phase: f32,
    low: f32,
    pitch: f32,
    /// Share of the shifted voice. It fades, so passing zero semitones does not click.
    wet: f32,
    tone: f32,
}
impl Effect {
    fn new(semitones: f32, tone: f32) -> Self {
        Self {
            net: nnnoiseless::DenoiseState::new(),
            delay: [0.; 2048],
            pos: 0,
            phase: 0.,
            low: 0.,
            pitch: ratio(semitones),
            wet: if semitones == 0. { 0. } else { 1. },
            tone,
        }
    }
    fn sample(&self, phase: f32) -> f32 {
        let d = phase * 1680. + 2.;
        let j = (self.pos + 2048 - d as usize) % 2048;
        let x = self.delay[j] * (1. - d.fract()) + self.delay[(j + 2047) % 2048] * d.fract();
        x * (std::f32::consts::PI * phase).sin().powi(2)
    }
    /// One frame of 10 ms without its noise.
    fn process(&mut self, frame: &mut [f32], semitones: f32, tone: f32) {
        let mut clean = [0.; 480];
        for v in frame.iter_mut() {
            *v *= 32768.;
        }
        self.net.process_frame(&mut clean, frame);
        for (v, x) in frame.iter_mut().zip(clean) {
            *v = x / 32768.;
        }
        self.shift(frame, semitones, tone);
    }
    /// The tone moves to the wanted one within the frame.
    fn shift(&mut self, frame: &mut [f32], semitones: f32, tone: f32) {
        self.pitch = ratio(semitones);
        let step = 1. / frame.len() as f32;
        let turn = (tone - self.tone) * step;
        for v in frame.iter_mut() {
            let dry = *v;
            self.delay[self.pos] = dry;
            self.wet = (self.wet + if self.pitch == 1. { -step } else { step }).clamp(0., 1.);
            let y = if self.wet == 0. {
                dry
            } else {
                let moved = self.sample(self.phase) + self.sample((self.phase + 0.5).fract());
                dry + self.wet * (moved - dry)
            };
            self.phase = (self.phase + (1. - self.pitch) / 1680.).rem_euclid(1.);
            self.pos = (self.pos + 1) % 2048;
            self.tone += turn;
            self.low += 0.12 * (y - self.low);
            *v = (y + self.tone * (y - 1.6 * self.low)).clamp(-1., 1.);
        }
    }
}
fn ratio(semitones: f32) -> f32 {
    2f32.powf(semitones / 12.)
}
/// Semitones and tone, which can change while the voice runs.
type Tuning = [AtomicU32; 2];
fn tuned(tuning: &Tuning) -> [f32; 2] {
    tuning.each_ref().map(|v| f32::from_bits(v.load(SeqCst)))
}
const NO_SERVER: &str = "w-okada offline";
// w-okada REST bridge.
fn convert(port: u16, frame: &[f32], seq: u64) -> Res<Vec<f32>> {
    let data: Vec<u8> = frame
        .iter()
        .flat_map(|x| ((x.clamp(-1., 1.) * 32767.) as i16).to_le_bytes())
        .collect();
    let body = json!({"timestamp":seq,"buffer":B64.encode(data)}).to_string();
    let mut socket = std::net::TcpStream::connect_timeout(
        &([127, 0, 0, 1], port).into(),
        Duration::from_secs(1),
    )
    .map_err(|_| NO_SERVER)?;
    socket.set_read_timeout(Some(Duration::from_secs(2)))?;
    socket.set_write_timeout(Some(Duration::from_secs(2)))?;
    write!(
        socket,
        "POST /test HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    )?;
    let mut response = String::new();
    socket.take(262144).read_to_string(&mut response)?;
    let (headers, json) = response.split_once("\r\n\r\n").ok_or("HTTP")?;
    if !headers.starts_with("HTTP/1.1 200") {
        return Err("w-okada REST /test".into());
    }
    let reply: V = serde_json::from_str(json)?;
    let raw = B64.decode(
        reply["changedVoiceBase64"]
            .as_str()
            .ok_or("w-okada model")?,
    )?;
    if raw.is_empty() || raw.len() > frame.len() * 4 || raw.len() % 2 != 0 {
        return Err("Invalid model response".into());
    }
    Ok(raw
        .chunks_exact(2)
        .map(|p| i16::from_le_bytes([p[0], p[1]]) as f32 / 32768.)
        .collect())
}
fn capture(
    mic: String,
    tx: mpsc::SyncSender<Vec<f32>>,
    live: &AtomicBool,
    tuning: &Tuning,
    port: u16,
) -> Res<()> {
    if mic.is_empty() {
        return Err("Select a microphone".into());
    }
    let mut input = audio::Stream::microphone(&mic)?;
    let mut queue = VecDeque::new();
    let block = if port == 0 { 480 } else { 6144 };
    let [pitch, tone] = tuned(tuning);
    let mut effect = Effect::new(pitch, tone);
    let mut seq = 0;
    while live.load(SeqCst) {
        thread::sleep(Duration::from_millis(5));
        input.read(&mut queue)?;
        let over = queue.len().saturating_sub((block + 1920) * 2);
        queue.drain(..over);
        while live.load(SeqCst) && queue.len() >= block * 2 {
            let mut chunk = queue.make_contiguous()[..block * 2]
                .chunks_exact(2)
                .map(|v| (v[0] + v[1]) * 0.5)
                .collect::<Vec<_>>();
            queue.drain(..block * 2);
            if port == 0 {
                let [pitch, tone] = tuned(tuning);
                effect.process(&mut chunk, pitch, tone)
            } else {
                seq += 1;
                chunk = convert(port, &chunk, seq)?
            }
            if let Err(mpsc::TrySendError::Disconnected(_)) = tx.try_send(chunk) {
                return Ok(());
            }
        }
    }
    Ok(())
}
fn stereo(mono: &[f32], volume: f32) -> Vec<f32> {
    mono.iter().flat_map(|x| [(x * volume).clamp(-1., 1.); 2]).collect()
}
fn render(
    output: String,
    rx: mpsc::Receiver<Vec<f32>>,
    live: &AtomicBool,
    volume: f32,
    phone: bool,
) -> Res<()> {
    if output.is_empty() {
        return Err("Select an output".into());
    }
    if output == microphone::UID {
        let speaker = microphone::Speaker::new()?;
        while live.load(SeqCst) {
            match rx.recv_timeout(Duration::from_millis(60)) {
                Ok(data) => speaker.speak(&stereo(&data, volume))?,
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
                Err(_) => {}
            }
        }
        return Ok(());
    }
    let mut player = audio::Stream::output(&output)?;
    while live.load(SeqCst) {
        let mut data = match rx.recv_timeout(Duration::from_millis(60)) {
            Ok(data) => data,
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
            Err(_) => continue,
        };
        // A short initial cushion keeps small Wi-Fi scheduling gaps out of the output.
        if phone && player.queued() == 0 && data.len() < 1920 {
            if let Ok(next) = rx.recv_timeout(Duration::from_millis(28)) {
                data.extend(next)
            }
        }
        let data = stereo(&data, volume);
        let mut buf = data.as_slice();
        while !buf.is_empty() && live.load(SeqCst) {
            let n = player.write(buf)?;
            if n == 0 {
                thread::sleep(Duration::from_millis(3));
            }
            buf = &buf[n * 2..];
        }
    }
    Ok(())
}
pub struct Player {
    live: Arc<AtomicBool>,
    tuning: Arc<Tuning>,
    pub tx: mpsc::SyncSender<Vec<f32>>,
    errors: mpsc::Receiver<String>,
}
impl Drop for Player {
    fn drop(&mut self) {
        self.live.store(false, SeqCst);
    }
}
impl Player {
    pub fn error(&self) -> Option<String> {
        self.errors.try_recv().ok()
    }
}
#[derive(Default)]
pub struct Panel {
    devices: Option<mpsc::Receiver<Vec<(String, String, bool)>>>,
    inputs: Vec<(String, String)>,
    outputs: Vec<(String, String)>,
    mic: String,
    pub output: String,
    gain: Option<u32>,
    pitch: f32,
    tone: f32,
    port: Option<u16>,
    mode: usize,
    player: Option<Player>,
    message: String,
}
impl Panel {
    #[cfg(test)]
    pub fn demo(&mut self, live: bool) {
        let (tx, _) = mpsc::sync_channel(1);
        let tuning = Arc::new([0, 0].map(AtomicU32::new));
        self.player = live.then(|| Player { live: Default::default(), tuning, tx, errors: mpsc::channel().1 });
        self.pitch = if live { -4. } else { 0. };
        self.tone = if live { -0.42 } else { 0. };
    }
    pub fn stop(&mut self) {
        self.player = None;
    }
    /// A microphone sends the voice as it is. Speakers start quieter.
    fn volume(&self) -> u32 {
        self.gain.unwrap_or(if self.output == microphone::UID { 100 } else { 45 })
    }
    pub fn start(&self, microphone: bool) -> Player {
        let (tx, rx) = mpsc::sync_channel(5);
        let (error, errors) = mpsc::channel();
        let live = Arc::new(AtomicBool::new(true));
        let tuning = Arc::new([self.pitch, self.tone].map(|v| AtomicU32::new(v.to_bits())));
        let rt = live.clone();
        let err_out = error.clone();
        let out = self.output.clone();
        let volume = self.volume() as f32 / 100.;
        thread::spawn(move || {
            if let Err(e) = render(out, rx, &rt, volume, !microphone) {
                let _ = err_out.send(e.to_string());
                rt.store(false, SeqCst);
            }
        });
        if microphone {
            let mic = self.mic.clone();
            let rt = live.clone();
            let send = tx.clone();
            let tuning = tuning.clone();
            let port = if self.mode == 1 { self.port.unwrap_or(18888) } else { 0 };
            thread::spawn(move || {
                if let Err(e) = capture(mic, send, &rt, &tuning, port) {
                    let _ = error.send(e.to_string());
                    rt.store(false, SeqCst);
                }
            });
        }
        Player { live, tuning, tx, errors }
    }
    pub fn mobile_setup(
        &mut self,
        ui: &mut Ui,
        en: bool,
        real: bool,
        output: &mut String,
        gain: &mut Option<u32>,
    ) -> bool {
        if self.devices.is_none() {
            if self.output.is_empty() {
                self.output.clone_from(output);
            }
            if self.gain.is_none() {
                self.gain = gain.map(|g| g.min(100));
            }
        }
        self.setup(ui, en, false, real);
        *gain = self.gain;
        if !self.outputs.is_empty() {
            output.clone_from(&self.output);
        }
        self.outputs.iter().any(|(id, _)| id == &self.output)
    }
    pub fn setup(&mut self, ui: &mut Ui, en: bool, voice: bool, real: bool) {
        let t = |cs, en_| tr(en, cs, en_);
        if self.devices.is_none() && real {
            let (tx, rx) = mpsc::channel();
            let ctx = ui.ctx().clone();
            self.devices = Some(rx);
            thread::spawn(move || {
                let _ = tx.send(sound::devices());
                ctx.request_repaint();
            });
        }
        if let Some(rx) = &self.devices
            && let Ok(devices) = rx.try_recv()
        {
            self.inputs.clear();
            self.outputs.clear();
            for (id, name, is_mic) in devices {
                if is_mic {
                    &mut self.inputs
                } else {
                    &mut self.outputs
                }
                .push((id, name));
            }
            self.outputs.insert(0, (microphone::UID.into(), microphone::NAME.into()));
            if !self.inputs.iter().any(|(id, _)| id == &self.mic) {
                self.mic = self.inputs.first().map(|x| x.0.clone()).unwrap_or_default()
            }
            if !self.outputs.iter().any(|(id, _)| id == &self.output) {
                self.output = microphone::UID.into()
            }
        }
        let width = ui.available_width();
        if voice {
            if self.mic.is_empty() {
                ui.colored_label(MUTED, t("Mikrofon nenalezen", "No microphone detected"));
            } else {
                let r = ui.allocate_space(vec2(width, 32.)).1;
                controls::combo(ui, r, "mic", "", &mut self.mic, &self.inputs);
            }
        }
        let r = ui.allocate_space(vec2(width, 32.)).1;
        let mut list = vec![("".to_owned(), t("Vybrat výstup", "Choose output").into())];
        list.extend(self.outputs.clone());
        controls::combo(
            ui,
            r.with_max_x(r.right() - 84.),
            "output",
            "",
            &mut self.output,
            &list,
        );
        if controls::choice(
            ui,
            r.with_min_x(r.right() - 78.),
            t("Obnovit", "Refresh"),
            false,
        )
        .clicked()
        {
            self.devices = None;
        }
        ui.horizontal(|ui| {
            ui.label(t("Výstup", "Output"));
            let mut volume = self.volume();
            if ui.add(Slider::new(&mut volume, 0..=100).suffix(" %")).changed() {
                self.gain = Some(volume);
            }
        });
    }
    fn presets(&mut self, ui: &mut Ui, en: bool) {
        let t = |cs, en_| tr(en, cs, en_);
        let width = ui.available_width();
        let r = ui.allocate_space(vec2(width, 30.)).1;
        for (i, (name, p, v)) in [
            (t("Hlubší", "Deep"), -4., -0.42),
            (t("Čistý", "Clean"), 0., 0.),
            (t("Jasný", "Bright"), 3., 0.4),
            (t("Vysoký", "High"), 6., 0.2),
        ]
        .into_iter()
        .enumerate()
        {
            let w = (width + 5.) / 4.;
            let rect =
                Rect::from_min_size(r.min + vec2(i as f32 * w, 0.), vec2(w - 5., r.height()));
            if controls::choice(ui, rect, name, (self.pitch, self.tone) == (p, v)).clicked() {
                self.pitch = p;
                self.tone = v;
            }
        }
    }
    fn sliders(&mut self, ui: &mut Ui, en: bool) {
        let t = |cs, en_| tr(en, cs, en_);
        ui.spacing_mut().slider_width = (ui.available_width() - 160.).max(100.);
        ui.add(
            Slider::new(&mut self.pitch, -9.0..=9.0)
                .step_by(0.5)
                .fixed_decimals(1)
                .text(t("Půltóny", "Semitones")),
        );
        ui.add(
            Slider::new(&mut self.tone, -0.75..=0.75)
                .step_by(0.01)
                .fixed_decimals(2)
                .text(t("Barva", "Tone")),
        );
        ui.colored_label(
            MUTED,
            t(
                "AI potlačuje šum. Výšku a barvu mění zvukové efekty.",
                "AI removes noise. Audio effects change pitch and tone.",
            ),
        );
    }
    pub fn ui(&mut self, ui: &mut Ui, en: bool, real: bool) {
        let t = |cs, en_| tr(en, cs, en_);
        let width = ui.available_width();
        if let Some(player) = &self.player {
            ui.ctx().request_repaint_after(Duration::from_millis(200));
            if let Some(error) = player.error() {
                self.message = if error == NO_SERVER {
                    t(
                        "Server w-okada neběží. Je to samostatný program, který si musíš nainstalovat. Hlas změníš i bez něj na kartě Efekty.",
                        "The w-okada server isn't running. It's a separate program you have to install. The Effects tab changes your voice without it.",
                    )
                    .into()
                } else {
                    error
                };
                self.stop();
            } else {
                ui.colored_label(
                    green(),
                    if self.mode == 0 {
                        t("Živě · hlasové efekty", "Live · Voice effects")
                    } else {
                        "Live · w-okada"
                    },
                );
                if let Some((_, name)) = self.outputs.iter().find(|x| x.0 == self.output) {
                    ui.label(name);
                }
                if self.mode == 0 {
                    self.presets(ui, en);
                }
                let r = ui.allocate_space(vec2(width, 34.)).1;
                let stop = controls::button(ui, r, "Stop", true, true).clicked();
                if self.mode == 0 {
                    self.sliders(ui, en);
                }
                if let Some(player) = &self.player {
                    for (to, v) in player.tuning.iter().zip([self.pitch, self.tone]) {
                        to.store(v.to_bits(), SeqCst);
                    }
                }
                if stop {
                    self.stop();
                }
                return;
            }
        }
        controls::tabs(
            ui,
            "voice-mode",
            &mut self.mode,
            &[t("Efekty", "Effects"), "AI · w-okada"],
        );
        self.setup(ui, en, true, real);
        if self.mode == 1 {
            ui.horizontal(|ui| {
                ui.label("127.0.0.1");
                ui.add(DragValue::new(self.port.get_or_insert(18888)).range(1..=65535));
            });
            ui.label(t(
                "Vyžaduje místní server w-okada s modelem. REST /test, 48 kHz, mono.",
                "Requires a local w-okada server with a loaded model. REST /test, 48 kHz mono.",
            ));
        } else {
            self.presets(ui, en);
        }
        ui.add_enabled_ui(!self.mic.is_empty() && !self.output.is_empty(), |ui| {
            let r = ui.allocate_space(vec2(width, 34.)).1;
            if controls::button(ui, r, t("Spustit", "Start"), true, true).clicked() {
                self.message.clear();
                self.player = Some(self.start(true));
                ui.ctx().request_repaint();
            }
        });
        if !self.message.is_empty() {
            ui.colored_label(RED, &self.message);
        }
        if self.mode == 0 {
            self.sliders(ui, en);
        }
        routing(ui, en);
    }
}
pub fn routing(ui: &mut Ui, en: bool) {
    ui.colored_label(
        MUTED,
        tr(
            en,
            "V Discordu, hře nebo prohlížeči vyber mikrofon QUANT Microphone. Funguje, dokud QUANT běží, a nic se neinstaluje. Když se chceš slyšet, vyber jako výstup sluchátka.",
            "Choose QUANT Microphone as the microphone in Discord, a game or a browser. It works while QUANT runs and installs nothing. To hear yourself, choose headphones as the output.",
        ),
    );
}
#[test]
fn effect_bounded() {
    let mut fx = Effect::new(-4., -0.45);
    let mut peak = 0f32;
    for _ in 0..25 {
        let mut signal = std::array::from_fn::<_, 480, _>(|i| ((i as f32) * 0.1309).sin() * 0.5);
        fx.process(&mut signal, -4., -0.45);
        for v in signal {
            assert!(v.is_finite() && v.abs() <= 1.);
            peak = peak.max(v.abs())
        }
    }
    assert!(peak > 0.00001);
}

#[test]
fn effects_change_while_the_voice_runs() {
    // A steady tone that skips the noise filter: only jumps in the output can click.
    let mut fx = Effect::new(0., 0.);
    let (mut last, mut jump, mut t) = (0f32, 0f32, 0);
    for (frame, (semitones, tone)) in [(0., 0.), (-6., 0.), (5., 0.6), (0., -0.4), (0., 0.)].into_iter().flat_map(|v| [v; 30]).enumerate() {
        let mut signal = std::array::from_fn::<_, 480, _>(|i| ((t + i) as f32 * 0.02).sin() * 0.3);
        t += 480;
        fx.shift(&mut signal, semitones, tone);
        for v in signal {
            if frame > 5 {
                jump = jump.max((v - last).abs());
            }
            last = v;
        }
    }
    assert!((fx.wet, fx.tone.abs() < 0.001) == (0., true));
    assert!(jump < 0.03, "{jump}");
}

// The system speaks into a file, so nothing is heard.
#[test]
fn spoken_sentence_changes_its_pitch() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("voice.wav");
    let said = std::process::Command::new("/usr/bin/say")
        .args(["--data-format=LEF32@48000", "-o"])
        .arg(&path)
        .arg("Hello, this is a longer sentence that tests the voice changer.")
        .status()
        .unwrap();
    assert!(said.success());
    let wav = std::fs::read(&path).unwrap();
    let data = wav.windows(4).position(|w| w == b"data").unwrap() + 8;
    let voice: Vec<f32> = wav[data..].chunks_exact(4).map(|b| f32::from_le_bytes(b.try_into().unwrap())).collect();
    // Middle pitch of the voiced parts, by autocorrelation.
    let pitch = |v: &[f32]| {
        let mut found: Vec<f32> = v
            .chunks_exact(4096)
            .filter_map(|c| {
                let at = |lag: usize| c.iter().zip(&c[lag..]).map(|(a, b)| a * b).sum::<f32>();
                let best = (100..800).max_by(|a, b| at(*a).total_cmp(&at(*b)))?;
                (at(0) > 1. && at(best) > at(0) * 0.5).then_some(48000. / best as f32)
            })
            .collect();
        found.sort_by(f32::total_cmp);
        (found[found.len() / 2], found.len())
    };
    let changed = |semitones| {
        let mut fx = Effect::new(semitones, 0.);
        let mut out = voice.clone();
        out.chunks_exact_mut(480).for_each(|c| fx.process(c, semitones, 0.));
        pitch(&out)
    };
    let (own, clean, low, high) = (pitch(&voice), changed(0.), changed(-4.), changed(5.));
    println!("own {own:?}, clean {clean:?}, -4 {low:?}, +5 {high:?}");
    assert!((clean.0 / own.0 - 1.).abs() < 0.06);
    assert!((low.0 / own.0 - 0.794).abs() < 0.08, "four semitones down");
    assert!((high.0 / own.0 - 1.335).abs() < 0.13, "five semitones up");
}

#[test]
fn mock_voice_model_roundtrip() {
    use std::io::{BufRead, BufReader};
    let socket = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = socket.local_addr().unwrap().port();
    let mock = thread::spawn(move || {
        let (mut s, _) = socket.accept().unwrap();
        let mut reader = BufReader::new(&s);
        let mut len = 0;
        loop {
            let mut line = String::new();
            assert!(reader.read_line(&mut line).unwrap() > 0);
            if line == "\r\n" {
                break;
            }
            if let Some(size) = line.strip_prefix("Content-Length: ") {
                len = size.trim().parse().unwrap();
            }
        }
        let mut data = vec![0; len];
        reader.read_exact(&mut data).unwrap();
        let v: V = serde_json::from_slice(&data).unwrap();
        assert_eq!(v["timestamp"], 7);
        let out = json!({"changedVoiceBase64": v["buffer"]});
        write!(s, "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{out}").unwrap();
    });
    let r = convert(port, &[0.5, -0.5, 0.], 7).unwrap();
    mock.join().unwrap();
    assert_eq!(r.len(), 3);
    assert!((r[0] - 0.5).abs() < 0.001 && r[1] < 0.);
}
