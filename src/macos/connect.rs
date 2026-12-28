#[path = "camera.rs"]
mod camera;
use super::*;
use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use layout::{green, MUTED, RED, tr};
use std::{
    io::{BufRead, BufReader, Write},
    process::{Child, Command, Stdio},
    thread,
};
use quant::mac::{self, MediaKey};

#[derive(Debug, PartialEq)]
enum Action {
    Move(i32, i32),
    /// 0 left, 1 right.
    Click(u8),
    Wheel(i32),
    Key(u16),
    Media(MediaKey),
    Char(char),
}
fn actions(msg: &V) -> Vec<Action> {
    let delta = |k: &str| msg[k].as_i64().unwrap_or_default().clamp(-300, 300) as i32;
    let one = match msg["k"].as_str().unwrap_or_default() {
        "move" => Action::Move(delta("x"), delta("y")),
        "left" => Action::Click(0),
        "right" => Action::Click(1),
        // One notch of a wheel is three lines.
        "up" => Action::Wheel(3),
        "down" => Action::Wheel(-3),
        "text" => {
            return msg["text"]
                .as_str()
                .unwrap_or_default()
                .chars()
                .filter(|c| !c.is_control())
                .take(400)
                .map(Action::Char)
                .collect();
        }
        // macOS virtual key codes.
        "erase" => Action::Key(0x33),
        "delete" => Action::Key(0x75),
        "cursorLeft" => Action::Key(0x7B),
        "cursorRight" => Action::Key(0x7C),
        "space" => Action::Key(0x31),
        "back" => Action::Key(0x74),
        "forward" => Action::Key(0x79),
        "play" => Action::Media(MediaKey::Play),
        "prev" => Action::Media(MediaKey::Previous),
        "next" => Action::Media(MediaKey::Next),
        "less" => Action::Media(MediaKey::VolumeDown),
        "more" => Action::Media(MediaKey::VolumeUp),
        _ => return Vec::new(),
    };
    vec![one]
}
fn inject(list: Vec<Action>) {
    for action in list {
        match action {
            Action::Move(x, y) => mac::move_by(x.into(), y.into()),
            Action::Click(button) => mac::click(button, mac::cursor(), 1),
            Action::Wheel(lines) => mac::scroll(lines),
            Action::Key(code) => mac::key(code),
            Action::Media(key) => mac::media_key(key),
            Action::Char(c) => mac::type_text(c.encode_utf8(&mut [0; 4])),
        }
    }
}
pub(super) fn media(key: &str) {
    if matches!(key, "play" | "prev" | "next" | "less" | "more") {
        inject(actions(&json!({"k":key})));
    }
}
enum Event {
    Info(V),

    Closed,
    Error(String),
}
struct Link {
    child: Child,
    live: Arc<AtomicBool>,
    events: mpsc::Receiver<Event>,
    tx: mpsc::SyncSender<V>,
    url: String,
    obs: String,
    qr: Option<qrcode::QrCode>,
    peer: String,
    browser: String,
    code: String,
    ready: bool,
    fingerprint: String,
    latest: Arc<Mutex<Option<camera::Update>>>,
    camera_status: String,
    preview: Option<TextureHandle>,
    player: Option<voice::Player>,
}
impl Drop for Link {
    fn drop(&mut self) {
        self.live.store(false, SeqCst);
        self.player = None;
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
fn mobile_page() -> String {
    include_str!("../../ui/macos/mobile.html")
        .replace("/*__CAMERA__*/", include_str!("../../ui/macos/camera.js"))
        // Inside the page: iOS would load an icon file separately and refuse the certificate.
        .replace(
            "__ICON__",
            &format!("data:image/png;base64,{}", B64.encode(include_bytes!("../../ui/macos/icon.png"))),
        )
}
#[derive(Clone, Copy)]
enum Screen {
    /// Added to macOS for this session only.
    New,
    Existing(u32),
}
/// Longer side of the picture. The last one has all the pixels of a new display.
const SIZES: [u32; 4] = [960, 1440, 1920, 2560];
const SHARP: u32 = SIZES[SIZES.len() - 1];
/// Picks the sharpest picture that still moves smoothly on this Wi-Fi, phone and Mac.
struct Pace {
    level: usize,
    /// Milliseconds the Mac needed for the last picture.
    made: u64,
    count: u32,
    slow: u32,
    fast: u32,
    wait: Duration,
    hold: std::time::Instant,
}
impl Pace {
    fn new(now: std::time::Instant) -> Self {
        Self { level: 1, made: 0, count: 0, slow: 0, fast: 0, wait: Duration::from_secs(2), hold: now }
    }
    /// The phone was ready for another picture `took` milliseconds after one of this size left.
    fn feed(&mut self, size: u32, took: u64, now: std::time::Instant) {
        if size != SIZES[self.level] {
            return;
        }
        let ms = took.max(self.made);
        self.count += 1;
        self.slow += u32::from(ms > 60);
        self.fast += u32::from(ms < 40);
        // Counted and not averaged: a phone that was locked for a while gives one huge number.
        if self.count < 10 {
            return;
        }
        if self.slow >= 5 && self.level > 0 {
            self.level -= 1;
            // Each step down makes the next try upwards wait longer.
            self.hold = now + self.wait;
            self.wait = (self.wait * 2).min(Duration::from_secs(30));
        } else if self.fast >= 8 && self.level + 1 < SIZES.len() && now >= self.hold {
            self.level += 1;
        }
        (self.count, self.slow, self.fast) = (0, 0, 0);
    }
}
fn stream_desktop(
    live: Arc<AtomicBool>,
    tx: mpsc::SyncSender<V>,
    screen: Option<Screen>,
    pace: Arc<Mutex<Pace>>,
    en: bool,
    events: mpsc::SyncSender<Event>,
) {
    thread::spawn(move || {
        let mut last = String::new();
        let mut previous = None;
        let mut copies = None;
        let added = matches!(screen, Some(Screen::New)).then(mac::VirtualDisplay::new);
        let id = match (screen, &added) {
            (Some(Screen::Existing(id)), _) => Some(id),
            (_, Some(Some(display))) => Some(display.id),
            (_, Some(None)) => {
                let _ = events.try_send(Event::Error(
                    tr(
                        en,
                        "macOS nepovolil novou obrazovku. Vyber existující.",
                        "macOS refused a new display. Choose an existing one.",
                    )
                    .into(),
                ));
                return;
            }
            _ => None,
        };
        let mut seen = std::time::Instant::now();
        let mut changed = seen;
        let mut sharp = false;
        while live.load(SeqCst) {
            let begin = std::time::Instant::now();
            if let Some(id) = id {
                // Found again for each picture: the display can move or change its resolution.
                let shot = |size| {
                    let img = mac::displays()
                        .iter()
                        .find(|d| d.id == id)
                        .and_then(|d| mac::grab(id, d.rect, size, true))?;
                    Some(image::DynamicImage::ImageRgba8(img).into_rgb8())
                };
                let size = SIZES[pace.lock().unwrap().level];
                let Some(img) = shot(size) else {
                    // A new display or resolution takes a moment.
                    if seen.elapsed() > Duration::from_secs(5) {
                        let _ = events.try_send(Event::Error("Display unavailable".into()));
                        break;
                    }
                    thread::sleep(Duration::from_millis(100));
                    continue;
                };
                seen = std::time::Instant::now();
                let send = |img: &image::RgbImage, size: u32| {
                    let mut jpeg = Vec::new();
                    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, 72)
                        .encode_image(img)
                        .is_ok()
                        && tx.try_send(json!({"frame":B64.encode(jpeg),"size":size})).is_ok()
                };
                if previous.as_ref() == Some(&img) {
                    // A still picture gets all its pixels, whatever the Wi-Fi. A blinking text
                    // cursor changes it sooner than this, so the sharpness does not pulse.
                    if !sharp && size < SHARP && changed.elapsed() > Duration::from_millis(700) {
                        sharp = shot(SHARP).is_some_and(|img| send(&img, SHARP));
                    }
                    thread::sleep(Duration::from_millis(50));
                    continue;
                }
                if send(&img, size) {
                    previous = Some(img);
                    changed = std::time::Instant::now();
                    sharp = false;
                    pace.lock().unwrap().made = begin.elapsed().as_millis() as _;
                }
                thread::sleep(Duration::from_millis(33).saturating_sub(begin.elapsed()));
            } else {
                thread::sleep(Duration::from_millis(100));
                // Only the number of copies is read all the time, the content just when it changes.
                let count = Some(mac::clipboard_count());
                if copies == count {
                    continue;
                }
                let mut value = arboard::Clipboard::new()
                    .and_then(|mut c| c.get_text())
                    .unwrap_or_default();
                if value.len() > 65536 {
                    value.clear()
                }
                if value == last || tx.try_send(json!({"text":value})).is_ok() {
                    last = value;
                    copies = count
                }
            }
        }
    });
}
/// The certificate and its key. A page that the phone opens again keeps both for each
/// address, so the browser knows it from the last time.
fn identity(dir: &Path, ip: &str, keep: bool) -> Result<(String, String)> {
    use std::os::unix::fs::OpenOptionsExt;
    let cert = dir.join("mobile-cert.pem");
    let key = dir.join("mobile-key.pem");
    if cert.exists() || key.exists() {
        return Ok((
            fs::read_to_string(cert).map_err(err)?,
            fs::read_to_string(key).map_err(err)?,
        ));
    }
    let path = dir.join(KEPT);
    let mut kept: serde_json::Map<String, V> = fs::read(&path)
        .ok()
        .filter(|_| keep)
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default();
    if let Some([V::String(cert), V::String(key)]) =
        kept.get(ip).and_then(|v| v.as_array()).map(|v| &v[..])
    {
        return Ok((cert.clone(), key.clone()));
    }
    let tls = rcgen::generate_simple_self_signed(vec![ip.into()]).map_err(err)?;
    let (cert, key) = (tls.cert.pem(), tls.key_pair.serialize_pem());
    if keep {
        kept.insert(ip.into(), json!([cert, key]));
        fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(path)
            .and_then(|mut f| f.write_all(V::Object(kept).to_string().as_bytes()))
            .map_err(err)?;
    }
    Ok((cert, key))
}
const KEPT: &str = "phone-certs.json";
impl Link {
    fn start(
        ctx: Context,
        mode: &str,
        ip: &str,
        screen: Option<Screen>,
        en: bool,
        player: Option<voice::Player>,
        bookmark: &str,
        portal: Option<String>,
        deck: Option<(AppHandle, deck::Config)>,
    ) -> Result<Self> {
        if !ip
            .parse::<std::net::Ipv4Addr>()
            .is_ok_and(|a| a.is_private())
        {
            return Err("LAN".into());
        }
        // Without these, macOS drops the input or the picture without an error.
        if mode == "touchpad" && !mac::allowed(mac::Permission::Accessibility, true) {
            return Err(tr(
                en,
                "Povol QUANT v Nastavení systému → Soukromí a zabezpečení → Zpřístupnění.",
                "Allow QUANT in System Settings → Privacy & Security → Accessibility.",
            )
            .into());
        }
        if screen.is_some() && !mac::allowed(mac::Permission::Screen, true) {
            return Err(tr(
                en,
                "Povol QUANT v Nastavení systému → Soukromí a zabezpečení → Nahrávání obrazovky a zvuku systému.",
                "Allow QUANT in System Settings → Privacy & Security → Screen & System Audio Recording.",
            )
            .into());
        }
        let (cert, key) = identity(&dir(), ip, !bookmark.is_empty())?;
        let config = json!({"ip":ip,"bookmark":bookmark,"portal":portal,"mode":mode,"en":en,"cert":cert,"key":key,"html":mobile_page()});
        let mut child = engine::hidden(Command::new(engine::tool("node")))
            .env_remove("NODE_OPTIONS")
            .args(["-e", include_str!("../../ui/macos/bridge.cjs")])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(err)?;
        let mut writer = child.stdin.take().unwrap();
        let reader = child.stdout.take().unwrap();
        // Old pictures are dropped early. Sound comes in many short blocks and must stay whole.
        let (tx, rx) = mpsc::sync_channel::<V>(match mode {
            "speaker" => 24,
            "wificam" => 6, // Five ordered decoder replies and a local OBS snapshot.
            _ => 3,
        });
        let (send, events) = mpsc::sync_channel(8);
        let live = Arc::new(AtomicBool::new(true));
        let active = live.clone();
        thread::spawn(move || {
            for msg in std::iter::once(config).chain(rx) {
                if !active.load(SeqCst) || writeln!(&mut writer, "{msg}").is_err() {
                    break;
                }
            }
        });
        let active = live.clone();
        let latest = Arc::new(Mutex::new(None));
        let slot = latest.clone();
        let to_node = tx.clone();
        let mode = mode.to_owned();
        let pace = Arc::new(Mutex::new(Pace::new(std::time::Instant::now())));
        let audio = player.as_ref().map(|p| p.tx.clone());
        thread::spawn(move || {
            let mut ready = false;
            let mut camera = camera::Receiver::default();
            let (commands, events) = mpsc::sync_channel(3);
            let mut deck = deck.map(|(app, config)| deck::Session {
                app,
                config,
                en,
                events,
            });
            for line in BufReader::new(reader).lines().map_while(|r| r.ok()) {
                if !active.load(SeqCst) {
                    break;
                }
                let Ok(v) = serde_json::from_str::<V>(&line) else {
                    continue;
                };
                if v["ready"] == true && !ready {
                    ready = true;
                    if mode == "deck"
                        && let Some(session) = deck.take()
                    {
                        let running = active.clone();
                        let relay = to_node.clone();
                        thread::spawn(move || session.run(running, relay));
                    }
                    if mode == "speaker" {
                        let running = active.clone();
                        let relay = to_node.clone();
                        let report = send.clone();
                        thread::spawn(move || {
                            if let Err(e) = sound::speaker(&running, |buf| {
                                let _ = relay.try_send(json!({"sound":B64.encode(buf)}));
                            }) {
                                let _ = report.try_send(Event::Error(e.to_string()));
                            }
                        });
                    }
                    if matches!(mode.as_str(), "second" | "clipboard") {
                        stream_desktop(active.clone(), to_node.clone(), screen, pace.clone(), en, send.clone());
                    }
                }
                if ready {
                    if let (Some(took), Some(size)) = (v["took"].as_u64(), v["size"].as_u64()) {
                        pace.lock().unwrap().feed(size as _, took, std::time::Instant::now());
                        continue;
                    }
                    if mode == "deck" && v["deck"].is_object() {
                        let _ = commands.try_send(v["deck"].clone());
                        continue;
                    }
                    if mode == "touchpad" && v["input"].is_object() {
                        if active.load(SeqCst) {
                            inject(actions(&v["input"]));
                        }
                        continue;
                    }
                    if mode == "clipboard"
                        && let Some(s) = v["copy"].as_str()
                    {
                        if s.len() <= 65536 && active.load(SeqCst) {
                            let _ = arboard::Clipboard::new().and_then(|mut c| c.set_text(s));
                        }
                        continue;
                    }
                    if mode == "wifimic"
                        && let Some(p) = &audio
                        && let Some(s) = v["pcm"].as_str()
                    {
                        if let Ok(raw) = B64.decode(s) {
                            let _ = p.try_send(
                                raw.chunks_exact(2)
                                    .map(|p| i16::from_le_bytes([p[0], p[1]]) as f32 / 32768.)
                                    .collect(),
                            );
                        }
                        continue;
                    }
                    if mode == "wificam"
                        && (v["clear"] == true || v["snapshot"] == true
                            || v["jpeg"].is_string() || v["h264"].is_string())
                    {
                        if let Some(update) = camera.receive(&v, &to_node) {
                            *slot.lock().unwrap() = Some(update);
                            ctx.request_repaint();
                        }
                        continue;
                    }
                }
                if send.try_send(Event::Info(v)).is_err() {
                    break;
                }
                ctx.request_repaint();
            }
            active.store(false, SeqCst);
            let _ = send.try_send(Event::Closed);
            ctx.request_repaint();
        });
        Ok(Self {
            child,
            live,
            events,
            tx,
            url: String::new(),
            obs: String::new(),
            fingerprint: String::new(),
            qr: None,
            peer: String::new(),
            browser: String::new(),
            code: String::new(),
            ready: false,
            player,
            latest,
            camera_status: String::new(),
            preview: None,
        })
    }
    fn poll(&mut self, ctx: &Context, en: bool) -> Result<()> {
        if let Some(p) = &self.player
            && let Some(e) = p.error()
        {
            return Err(e);
        }
        let update = self.latest.lock().unwrap().take();
        match update {
            Some(camera::Update::Frame(img, status)) => {
                self.camera_status = status;
                if let Some(tex) = self.preview.as_mut() {
                    tex.set(img, TextureOptions::LINEAR)
                } else {
                    self.preview = Some(ctx.load_texture("camera", img, TextureOptions::LINEAR))
                }
            }
            Some(camera::Update::Clear) => {
                self.preview = None;
                self.camera_status.clear();
            }
            None => {}
        }
        while let Ok(ev) = self.events.try_recv() {
            match ev {
                Event::Error(e) => return Err(e),
                Event::Closed => {
                    return Err(if self.url.is_empty() {
                        tr(en, "Síť není dostupná", "Network unavailable")
                    } else {
                        tr(en, "Relace skončila", "Session ended")
                    }
                    .into());
                }
                Event::Info(v) => {
                    if let Some(url) = v["url"].as_str() {
                        self.url = url.into();
                        self.qr = Some(qrcode::QrCode::new(url).map_err(err)?);
                        self.obs = v["obs"].as_str().unwrap_or_default().into();
                        self.fingerprint = v["fingerprint"].as_str().unwrap_or_default().into();
                    }
                    if let Some(code) = v["pair"].as_str() {
                        self.peer = v["ip"].as_str().unwrap_or_default().into();
                        self.browser = v["browser"].as_str().unwrap_or_default().into();
                        self.code = code.into();
                    }
                    if v["ready"] == true {
                        self.ready = true;
                        self.qr = None
                    }
                }
            }
        }
        Ok(())
    }
}
#[derive(Serialize, Deserialize, Clone, PartialEq, Default)]
#[serde(default)]
pub struct Settings {
    pub ip: String,
    display: String,
    output: String,
    gain: Option<u32>,
    bookmark: String,
    browser: String,
}
#[derive(Default)]
pub struct Panel {
    #[cfg(test)]
    pub demo: bool,
    network: phone::Panel,
    link: Option<Link>,
    message: String,
}
fn pairing(ui: &mut Ui, en: bool, qr: &qrcode::QrCode, url: &str, fingerprint: &str) {
    let t = |cs, en_| tr(en, cs, en_);
    let width = ui.available_width();
    let side = if controls::compact(ui) {
        (width * 0.46).min(146.)
    } else {
        (width * 0.43).min(216.)
    };
    let frame = ui.allocate_space(vec2(width, side.max(144.))).1;
    let square = Rect::from_min_size(frame.min, Vec2::splat(side));
    phone::paint_code(ui, square, qr);
    let col = frame.with_min_x(square.right() + 10.);
    let mut notes = ui.new_child(
        UiBuilder::new()
            .max_rect(col)
            .layout(Layout::top_down(Align::Min)),
    );
    notes.spacing_mut().item_spacing.y = 5.;
    notes.label(t(
        "Na stejné Wi-Fi načti QR a ověř kód.",
        "Scan on the same Wi-Fi and match the code.",
    ));
    notes.colored_label(green(), url.split('/').nth(2).unwrap_or_default());
    if notes
        .add_sized(
            [col.width(), 30.],
            Button::new(t("Kopírovat URL", "Copy URL")),
        )
        .clicked()
    {
        ui.ctx().copy_text(url.to_owned());
    }
    if notes.min_rect().bottom() > frame.bottom() {
        ui.add_space(notes.min_rect().bottom() - frame.bottom());
    }
    ui.add_space(4.);
    ui.colored_label(
        MUTED,
        t(
            "Použij důvěryhodnou Wi-Fi a ověř certifikát.",
            "Use trusted Wi-Fi and verify the certificate.",
        ),
    );
    ui.collapsing("SHA-256", |ui| {
        ui.add(Label::new(fingerprint).wrap());
    });
}
impl Panel {
    pub fn stop(&mut self) {
        self.link = None;
        self.network.scanned = false;
        self.message.clear();
    }
    pub fn ready(&self) -> bool {
        self.link
            .as_ref()
            .is_some_and(|l| l.ready && l.live.load(SeqCst))
    }
    pub fn active(&self) -> bool {
        self.link.is_some()
    }
    pub fn ui(
        &mut self,
        ui: &mut Ui,
        en: bool,
        mode: &str,
        voice: &mut voice::Panel,
        real: bool,
        settings: &mut Settings,
        app: &AppHandle,
        tools: &suite::Settings,
        portal: &mut phone::Panel,
        folder: &Path,
    ) {
        let t = |cs, en_| tr(en, cs, en_);
        let width = ui.available_width();
        let row = |ui: &mut Ui| ui.allocate_space(vec2(width, 32.)).1;
        #[cfg(test)]
        if self.demo {
            let url = "https://192.168.1.12:35444/abcdefghijklmnopqrstuvwxyzi/";
            let r = row(ui);
            let _ = controls::choice(ui, r.with_min_x(r.right() - 84.), "Stop", false);
            ui.painter().text(
                r.left_center(),
                Align2::LEFT_CENTER,
                t("Párování", "Pairing"),
                controls::font(13., true),
                green(),
            );
            pairing(ui, en, &qrcode::QrCode::new(url).unwrap(), url, "TEST");
            return;
        }
        let description = match mode {
            "portal" => t(
                "Sdílí vybrané soubory a text oběma směry. Při přenosu můžeš QUANT minimalizovat.",
                "Shares selected files and text both ways. You can minimize QUANT during transfers.",
            ),
            "deck" => t(
                "Telefon ovládá tlačítka nastavená níže, včetně vybraných programů. Povol jen vlastní zařízení.",
                "The phone controls your configured buttons, including selected apps. Only allow your own device.",
            ),
            "speaker" => t(
                "Posílej veškerý zvuk výchozího výstupu Macu do telefonu. Na telefonu klepni na Přehrát.",
                "Streams all audio from your default Mac output. Tap Play on your phone.",
            ),
            "second" => t(
                "Nová obrazovka přibude v macOS po připojení telefonu a s odpojením zmizí. Polohu a rozlišení změníš v Nastavení systému → Monitory.",
                "The new display appears in macOS once the phone connects and goes away with it. Arrange it in System Settings → Displays.",
            ),
            "wifimic" => t(
                "Mikrofon telefonu → výstup na Macu",
                "Phone microphone → Mac output",
            ),
            "wificam" => t(
                "V OBS přidej zdroj Prohlížeč přes místní URL a spusť virtuální kameru.",
                "Add the local URL as an OBS Browser source and start Virtual Camera.",
            ),
            "touchpad" => t(
                "Telefon bude moci ovládat kurzor, psát do aktivního okna a ovládat média.",
                "Allow this phone to move the mouse, type into the active window and control media.",
            ),
            _ => t(
                "Sdílí veškerý text ze schránky oběma směry včetně hesel. Před spuštěním schránku vyčisti.",
                "Shares clipboard text both ways, including passwords. Clear sensitive text before starting.",
            ),
        };
        if let Some(link) = &mut self.link
            && let Err(e) = link.poll(ui.ctx(), en)
        {
            let unavailable = link.url.is_empty() && !settings.bookmark.is_empty();
            self.stop();
            self.message = if unavailable {
                format!(
                    "{} · {}",
                    e,
                    t(
                        "Ověř síť nebo vypni stejný odkaz a zkus nový QR kód.",
                        "Check the network or turn off link reuse and try a fresh QR code."
                    )
                )
            } else {
                e
            };
        }
        if let Some(link) = &mut self.link {
            ui.ctx().request_repaint_after(Duration::from_millis(450));
            let r = row(ui);
            if controls::choice(ui, r.with_min_x(r.right() - 84.), "Stop", false).clicked() {
                self.stop();
                return;
            }
            ui.painter().text(
                r.left_center(),
                Align2::LEFT_CENTER,
                if link.ready {
                    format!("{} · {}", t("Připojeno", "Connected"), link.peer)
                } else {
                    t("Párování", "Pairing").to_owned()
                },
                controls::font(13., true),
                green(),
            );
            if !link.ready && !link.code.is_empty() {
                ui.heading(format!("{}   ·   {}", link.code, link.peer));
                if !link.browser.is_empty() && settings.browser == link.browser {
                    ui.colored_label(
                        green(),
                        t("Dříve použitý prohlížeč", "Previously used browser"),
                    );
                }
                ui.label(t(
                    "Ověř stejný kód v telefonu.",
                    "Match the code on your phone.",
                ));
                ui.colored_label(MUTED, description);
                let r = row(ui);
                if controls::button(
                    ui,
                    r,
                    t("Povolit připojení", "Allow connection"),
                    true,
                    true,
                )
                .clicked()
                {
                    if link.tx.try_send(json!({"allow":link.code})).is_ok() {
                        settings.browser.clone_from(&link.browser);
                    }
                }
            } else if let Some(qr) = &link.qr {
                if !settings.bookmark.is_empty() {
                    ui.colored_label(
                        green(),
                        t(
                            "Otevři uloženou záložku nebo načti QR.",
                            "Open your bookmark or scan the QR.",
                        ),
                    );
                }
                firewall::hint(ui, en, firewall::Listener::Bridge);
                pairing(ui, en, qr, &link.url, &link.fingerprint);
            } else if link.ready {
                if !link.obs.is_empty() {
                    let r = row(ui);
                    if controls::button(
                        ui,
                        r,
                        t("Kopírovat URL pro OBS", "Copy OBS URL"),
                        true,
                        true,
                    )
                    .clicked()
                    {
                        ui.ctx().copy_text(link.obs.clone());
                    }
                    if let Some(tex) = &link.preview {
                        ui.colored_label(green(), &link.camera_status);
                        let sz = tex.size_vec2();
                        let scale = (width / sz.x).min(360. / sz.y).min(1.);
                        ui.vertical_centered(|ui| ui.image((tex.id(), sz * scale)));
                    }
                }
                ui.label(description);
                ui.colored_label(
                    MUTED,
                    t(
                        "Odchod z nástroje relaci ukončí. Limit 2 hodiny.",
                        "Leaving the tool ends the session. Limit 2 hours.",
                    ),
                );
            } else {
                ui.spinner();
            }
            return;
        }
        if mode == "portal" && !controls::compact(ui) {
            suite::preview(ui, 1, en, "", "", 0);
        }
        let net = &mut self.network;
        if !net.scanned && real {
            net.scan(&settings.ip)
        }
        let r = row(ui);
        let area = r.with_max_x(r.right() - 86.);
        if net.devices.is_empty() {
            ui.painter().text(
                area.left_center(),
                Align2::LEFT_CENTER,
                t("Chybí místní síť", "No local network"),
                controls::font(13., true),
                MUTED,
            );
        } else {
            let before = net.ip.clone();
            controls::combo(ui, area, "local", "", &mut net.ip, &net.devices);
            if before != net.ip {
                settings.ip = net.ip.clone();
            }
        }
        if controls::choice(
            ui,
            r.with_min_x(r.right() - 80.),
            t("Obnovit", "Refresh"),
            false,
        )
        .clicked()
        {
            net.scan(&settings.ip)
        }
        let mut monitor = None;
        if mode == "second" {
            let mut screens = display::monitors();
            screens.insert(0, ("new".into(), t("Nová obrazovka", "New display").into()));
            if !screens.iter().any(|(id, _)| id == &settings.display) {
                settings.display = "new".into();
            }
            let r = row(ui);
            controls::combo(ui, r, "screen", "", &mut settings.display, &screens);
            monitor = if settings.display == "new" {
                Some(Screen::New)
            } else {
                mac::displays()
                    .iter()
                    .find(|d| d.uuid == settings.display)
                    .map(|d| Screen::Existing(d.id))
            };
        }
        let output_ready = mode != "wifimic"
            || voice.mobile_setup(ui, en, real, &mut settings.output, &mut settings.gain);
        ui.label(description);
        let mut remember = !settings.bookmark.is_empty();
        suite::toggle(
            ui,
            &mut remember,
            t(
                "Stejný odkaz pro mobilní nástroje",
                "Reuse link for mobile tools",
            ),
        );
        if remember {
            if settings.bookmark.is_empty() {
                settings.bookmark = uuid::Uuid::new_v4().simple().to_string();
            }
            controls::hint(
                ui,
                t(
                    "Ulož si stránku v telefonu. Příště spusť nástroj a otevři záložku. Kód potvrď vždy. Vypnutím volby odkaz zrušíš.",
                    "Bookmark the page on your phone. Next time start the tool and open the bookmark. Always confirm the code. Uncheck to revoke the link.",
                ),
            );
        } else {
            if !settings.bookmark.is_empty() {
                let _ = fs::remove_file(dir().join(KEPT));
            }
            settings.bookmark.clear();
            settings.browser.clear();
        }
        let enabled = !net.ip.is_empty() && output_ready && (mode != "second" || monitor.is_some());
        ui.add_enabled_ui(enabled, |ui| {
            let r = row(ui);
            if controls::button(
                ui,
                r,
                if remember {
                    t("Spustit párování", "Start pairing")
                } else {
                    t("Vytvořit QR kód", "Create pairing QR")
                },
                true,
                true,
            )
            .clicked()
            {
                self.message.clear();
                let player = (mode == "wifimic").then(|| voice.start(false));
                settings.ip.clone_from(&net.ip);
                let relay = if mode == "portal" {
                    match portal.portal_start(folder.join("Phone")) {
                        Ok(url) => Some(url),
                        Err(e) => {
                            self.message = e;
                            return;
                        }
                    }
                } else {
                    None
                };
                match Link::start(
                    ui.ctx().clone(),
                    mode,
                    &net.ip,
                    monitor,
                    en,
                    player,
                    &settings.bookmark,
                    relay,
                    (mode == "deck").then(|| (app.clone(), tools.deck.clone())),
                ) {
                    Ok(link) => {
                        self.link = Some(link);
                        ui.ctx().request_repaint();
                    }
                    Err(e) => self.message = e,
                }
            }
        });
        if !self.message.is_empty() {
            ui.colored_label(RED, &self.message);
        }
        if matches!(mode, "deck" | "portal") {
            return;
        }
        if mode == "wifimic" {
            voice::routing(ui, en);
        }
        if controls::compact(ui) {
            ui.colored_label(
                MUTED,
                t(
                    "Stejná Wi-Fi • Otevři QR v telefonu a potvrď kód na Macu.",
                    "Same Wi-Fi • Open the QR on your phone and confirm the code on your Mac.",
                ),
            );
        } else {
            ui.add_space(6.);
            ui.separator();
            for (step, heading, hint) in [
                (
                    "01",
                    t("Připojení", "Connect"),
                    t(
                        "Na stejné Wi-Fi otevři QR ve fotoaparátu telefonu. Vyber adresu své domácí sítě.",
                        "Use the same Wi-Fi and scan the QR with your phone camera. Choose your home network address.",
                    ),
                ),
                (
                    "02",
                    t("Ověření", "Verify"),
                    t(
                        "Ověř adresu a šestimístný kód. Povol jen svůj telefon. Relace se ukončí při odchodu z nástroje.",
                        "Match the address and six-digit code. Allow only your own phone. Leaving this tool stops the session.",
                    ),
                ),
                (
                    "03",
                    t("Použití", "Use"),
                    match mode {
                        "wifimic" | "wificam" => t(
                            "Klepni na Spustit a povol přístup v telefonu. Prohlížeč může vyžadovat důvěryhodný certifikát HTTPS.",
                            "Tap Start and grant access on your phone. The browser may require a trusted HTTPS certificate.",
                        ),
                        "touchpad" => t(
                            "Klepnutí je levé tlačítko, podržení pravé. Page Up a Page Down ovládají prezentaci.",
                            "Tap to left click or hold to right click. Use Page Up and Page Down to present slides.",
                        ),
                        "clipboard" => t(
                            "Po zkopírování na Macu klepni v telefonu na Kopírovat. Pro opačný směr použij spodní pole.",
                            "After copying on Mac, tap Copy on the phone. Use the lower field for the other direction.",
                        ),
                        "second" => t(
                            "Otoč zařízení na šířku a klepni na Celá obrazovka.",
                            "Turn your device sideways and tap Full screen.",
                        ),
                        _ => t(
                            "Nech stránku otevřenou. Hlasitost ovládej v telefonu.",
                            "Keep the page open. Adjust the volume on your phone.",
                        ),
                    },
                ),
            ] {
                ui.horizontal(|ui| {
                    ui.colored_label(green(), step);
                    ui.strong(heading);
                });
                ui.colored_label(MUTED, hint);
            }
        }
    }
}
#[test]
fn allowed_controls_only() {
    assert!(actions(&json!({"k":"unknown"})).is_empty());
    assert_eq!(actions(&json!({"k":"erase"})), [Action::Key(0x33)]);
    // A key or click is one action. Control characters are dropped.
    assert_eq!(actions(&json!({"k":"text","text":"ž🙂\n"})).len(), 2);
    assert_eq!(actions(&json!({"k":"text","text":"a".repeat(500)})).len(), 400);
    assert_eq!(
        actions(&json!({"k":"move","x":4000,"y":-600})),
        [Action::Move(300, -300)]
    );
}

#[test]
fn the_picture_is_as_sharp_as_the_wifi_allows() {
    let mut now = std::time::Instant::now();
    let mut pace = Pace::new(now);
    // JPEG sizes of a desktop, measured. `speed` is in kB per millisecond. Returns the changes of size.
    let mut run = |pace: &mut Pace, speed: f64, seconds: u64| {
        let (end, mut changes) = (now + Duration::from_secs(seconds), 0);
        while now < end {
            let level = pace.level;
            let took = 8 + ([55., 94., 145., 221.][level] / speed) as u64;
            now += Duration::from_millis(took.max(33));
            pace.feed(SIZES[level], took, now);
            changes += u32::from(pace.level != level);
        }
        changes
    };
    // 160 Mbit/s carries all the pixels, 16 Mbit/s about 25 small pictures a second.
    assert_eq!(run(&mut pace, 20., 5), 2);
    assert_eq!(SIZES[pace.level], 2560);
    run(&mut pace, 2., 5);
    assert_eq!(SIZES[pace.level], 1440);
    // It does not keep jumping between two sizes, and recovers with the Wi-Fi.
    assert!(run(&mut pace, 2., 60) <= 8);
    run(&mut pace, 20., 40);
    assert_eq!(SIZES[pace.level], 2560);
    // One long break of the phone and a sharp still picture change nothing.
    pace.feed(2560, 90_000, std::time::Instant::now());
    run(&mut pace, 20., 2);
    assert_eq!(SIZES[pace.level], 2560);
    // A slow Mac counts too.
    pace.level = 3;
    pace.made = 80;
    run(&mut pace, 20., 2);
    assert!(pace.level < 3);
    pace.level = 0;
    (0..50).for_each(|_| pace.feed(SHARP, 5, now));
    assert_eq!(pace.level, 0);
}

#[test]
#[ignore = "Adds a real display for a few seconds"]
fn a_new_display_reaches_the_phone() {
    assert!(mac::allowed(mac::Permission::Screen, false), "no Screen Recording permission");
    let before = mac::displays().len();
    let live = Arc::new(AtomicBool::new(true));
    let (tx, frames) = mpsc::sync_channel(3);
    let (send, events) = mpsc::sync_channel(8);
    let pace = Arc::new(Mutex::new(Pace::new(std::time::Instant::now())));
    stream_desktop(live.clone(), tx, Some(Screen::New), pace, true, send);
    let frame = frames.recv_timeout(Duration::from_secs(8)).unwrap();
    assert!(events.try_recv().is_err());
    assert_eq!(mac::displays().len(), before + 1);
    let jpeg = B64.decode(frame["frame"].as_str().unwrap()).unwrap();
    let img = image::load_from_memory(&jpeg).unwrap().to_rgb8();
    println!("{:?}", img.dimensions());
    assert!(img.pixels().any(|p| p.0.iter().any(|v| *v > 40)), "black picture");
    live.store(false, SeqCst);
    thread::sleep(Duration::from_secs(2));
    assert_eq!(mac::displays().len(), before);
}

#[test]
fn a_reused_link_keeps_its_certificate() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let get = |ip, keep| identity(dir.path(), ip, keep).unwrap();
    assert_ne!(get("10.0.0.2", false), get("10.0.0.2", false));
    assert!(!dir.path().join(KEPT).exists());
    let (home, work) = (get("10.0.0.2", true), get("10.0.0.3", true));
    assert!(home != work && get("10.0.0.2", true) == home && get("10.0.0.3", true) == work);
    let file = dir.path().join(KEPT);
    assert_eq!(fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
    fs::write(&file, "broken").unwrap();
    let new = get("10.0.0.2", true);
    assert!(new != home && get("10.0.0.2", true) == new);
}

#[test]
fn paired_loopback_only() {
    let tls = rcgen::generate_simple_self_signed(vec!["127.0.0.1".into()]).unwrap();
    let mut jpeg = Vec::new();
    image::codecs::jpeg::JpegEncoder::new(&mut jpeg)
        .encode_image(&image::RgbImage::new(32, 32))
        .unwrap();
    let encoded = B64.encode(jpeg);

    let folder = tempfile::tempdir().unwrap();
    let mut portal = phone::Panel::default();
    let file = folder.path().join("from.txt");
    fs::write(&file, b"from PC").unwrap();
    portal.extend(vec![file]);
    portal.portal_text("Here");
    let relay = portal.portal_start(folder.path().into()).unwrap();
    let cfg = json!({"portal":relay,"ip":"127.0.0.1","en":false,"jpeg":encoded,"cert":tls.cert.pem(),"key":tls.key_pair.serialize_pem(),"html":mobile_page(),"script":include_str!("../../ui/macos/bridge.cjs")});
    let mut child = engine::hidden(Command::new(engine::tool("node")))
        .args(["-e", include_str!("../../ui/macos/bridge.test.cjs")])
        .stdin(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    writeln!(child.stdin.take().unwrap(), "{cfg}").unwrap();
    let result = child.wait_with_output().unwrap();
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert_eq!(fs::read(folder.path().join("phone.txt")).unwrap(), b"hello");
}
