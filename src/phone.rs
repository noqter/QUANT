use super::*;
use controls::{button, choice, font};
use layout::{green, MUTED, RED, TEXT, tr};
use percent_encoding::{NON_ALPHANUMERIC, percent_decode_str, utf8_percent_encode};
use std::{
    io::{self, BufRead, BufReader, Read, Write},
    net::{IpAddr, Ipv4Addr, TcpListener, TcpStream},
    sync::atomic::AtomicUsize,
    thread,
};

const TTL: Duration = Duration::from_secs(900);
/// How long a transfer that has already started may continue after that.
const LONGEST: Duration = Duration::from_secs(7200);
const LIMIT: u64 = 2 * 1024 * 1024 * 1024;
const PAGE: &str = include_str!("../ui/phone.html");
#[cfg(target_os = "macos")]
fn page() -> String {
    mac_words(PAGE)
}
#[cfg(not(target_os = "macos"))]
fn page() -> &'static str {
    PAGE
}

fn safe_name(name: &str) -> String {
    // A cut extension would leave a file that nothing opens.
    let dot = name.rfind('.').filter(|i| name[*i..].chars().count() <= 17);
    let (stem, ext) = name.split_at(dot.unwrap_or(name.len()));
    let mut new: String = stem
        .chars()
        .take(120 - ext.chars().count())
        .chain(ext.chars())
        .map(|c| {
            if c.is_control() || r#"\/:*?"<>|"#.contains(c) {
                '_'
            } else {
                c
            }
        })
        .collect();
    new = new.trim_matches([' ', '.']).to_string();
    if new.is_empty() {
        return "file".into();
    }
    if engine::reserved(&new) {
        new.insert(0, '_');
    }
    let lower = new.to_ascii_lowercase();
    if lower == "desktop.ini"
        || if cfg!(target_os = "macos") {
            [".lnk", ".url", ".webloc", ".inetloc", ".fileloc", ".terminal", ".command", ".tool"].as_slice()
        } else {
            [".lnk", ".scf", ".url", ".library-ms", ".search-ms"].as_slice()
        }
            .iter()
            .any(|e| lower.ends_with(e))
    {
        new.push_str(".download");
    }
    new
}
fn commit(file: tempfile::NamedTempFile, folder: &Path, name: &str) -> io::Result<String> {
    let path = Path::new(name);
    let stem = path.file_stem().unwrap().to_string_lossy();
    let ext = path
        .extension()
        .map(|e| format!(".{}", e.to_string_lossy()))
        .unwrap_or_default();
    let mut temp = file;
    for i in 0..1000 {
        let next = if i == 0 {
            name.to_owned()
        } else {
            format!("{stem} ({i}){ext}")
        };
        match temp.persist_noclobber(folder.join(&next)) {
            Ok(_) => return Ok(next),
            Err(e) if e.error.kind() == io::ErrorKind::AlreadyExists => temp = e.file,
            Err(e) => return Err(e.error),
        }
    }
    Err(io::ErrorKind::AlreadyExists.into())
}

#[derive(Default)]
struct Activity {
    received: usize,
    sent: usize,
    last: String,
    failed: bool,
    used: u64,
    pending: usize,
}
// A link already visible on a phone must never start serving a different file.
#[derive(Default)]
struct Catalog {
    next: usize,
    revision: usize,
    files: Vec<(usize, PathBuf)>,
}
impl Catalog {
    fn replace(&mut self, files: &[PathBuf]) {
        let mut old: HashMap<_, _> = self.files.drain(..).map(|(id, p)| (p, id)).collect();
        for path in files {
            let id = old.remove(path).unwrap_or_else(|| {
                self.next += 1;
                self.next - 1
            });
            self.files.push((id, path.clone()));
        }
        self.revision += 1;
    }
}
#[derive(Clone, Default)]
pub struct Progress(Arc<Mutex<(u128, u128)>>);
impl Progress {
    #[cfg_attr(target_os = "macos", allow(dead_code))] // For the Island, which is off.
    pub fn percent(&self) -> Option<u8> {
        let (done, total) = *self.0.lock().unwrap();
        (total != 0).then(|| (done * 100 / total) as u8)
    }
}
struct State {
    host: String,
    prefix: String,
    folder: PathBuf,
    catalog: Mutex<Catalog>,
    text: Mutex<(String, String)>,
    expires: Mutex<Instant>,
    stop: AtomicBool,
    clients: AtomicUsize,
    transfers: AtomicUsize,
    activity: Mutex<Activity>,
    progress: Progress,
}
/// A file on its way. It may finish even after the session expires.
struct Transfer<'a>(&'a State);
impl<'a> Transfer<'a> {
    fn new(s: &'a State) -> Self {
        s.transfers.fetch_add(1, SeqCst);
        Self(s)
    }
}
impl Drop for Transfer<'_> {
    fn drop(&mut self) {
        self.0.transfers.fetch_sub(1, SeqCst);
    }
}
impl State {
    /// New requests are welcome.
    fn open(&self) -> bool {
        !self.stop.load(SeqCst) && Instant::now() < *self.expires.lock().unwrap()
    }
    /// Open, or still finishing files that started in time.
    fn running(&self) -> bool {
        self.open()
            || !self.stop.load(SeqCst)
                && self.transfers.load(SeqCst) > 0
                && Instant::now() < *self.expires.lock().unwrap() + LONGEST
    }
    fn seconds(&self) -> u64 {
        self.expires
            .lock()
            .unwrap()
            .saturating_duration_since(Instant::now())
            .as_secs()
    }
    fn check(&self) -> io::Result<()> {
        if self.running() {
            Ok(())
        } else {
            Err(io::ErrorKind::ConnectionAborted.into())
        }
    }
    fn copy(&self, mut read: impl Read, mut write: impl Write, mut len: u64) -> io::Result<()> {
        let total = len;
        self.progress.0.lock().unwrap().1 += total as u128;
        let result = (|| {
            let mut buffer = [0; 65536];
            while len > 0 {
                self.check()?;
                let n = read.read(&mut buffer[..len.min(65536) as usize])?;
                if n == 0 {
                    return Err(io::ErrorKind::UnexpectedEof.into());
                }
                self.check()?;
                write.write_all(&buffer[..n])?;
                len -= n as u64;
                self.progress.0.lock().unwrap().0 += n as u128;
            }
            self.check()
        })();
        let mut p = self.progress.0.lock().unwrap();
        p.0 -= (total - len) as u128;
        p.1 -= total as u128;
        result
    }
}
struct Share {
    state: Arc<State>,
    url: String,
    qr: qrcode::QrCode,
}
impl Drop for Share {
    fn drop(&mut self) {
        self.state.stop.store(true, SeqCst);
    }
}
impl Share {
    fn prepare(host: String, folder: PathBuf, files: Vec<PathBuf>) -> Self {
        let prefix = format!("/{}/", uuid::Uuid::new_v4().simple());
        let url = format!("http://{host}{prefix}");
        let qr = qrcode::QrCode::new(url.as_bytes()).unwrap();
        let mut catalog = Catalog::default();
        catalog.replace(&files);
        let state = Arc::new(State {
            host,
            prefix,
            folder,
            catalog: Mutex::new(catalog),
            text: Default::default(),
            expires: Mutex::new(Instant::now() + TTL),
            stop: AtomicBool::new(false),
            clients: AtomicUsize::new(0),
            transfers: AtomicUsize::new(0),
            activity: Default::default(),
            progress: Default::default(),
        });
        Self { state, url, qr }
    }
    fn start(ip: Ipv4Addr, folder: PathBuf, files: Vec<PathBuf>) -> io::Result<Self> {
        if !ip.is_private() && !ip.is_loopback() {
            return Err(io::ErrorKind::AddrNotAvailable.into());
        }
        fs::create_dir_all(&folder)?;
        let socket = TcpListener::bind((ip, 0))?;
        socket.set_nonblocking(true)?;
        let share = Self::prepare(socket.local_addr()?.to_string(), folder, files);
        let s = share.state.clone();
        thread::Builder::new().name("QUANT LAN".into()).spawn(move || {
            let mut idle = 40;
            while s.running() {
                match socket.accept() {
                    Ok((stream, peer)) => {
                        idle = 2;
                        if !matches!(peer.ip(), IpAddr::V4(v) if v.is_private() || (ip.is_loopback() && v.is_loopback()))
                            || s.clients.load(SeqCst) >= 6
                        {
                            continue;
                        }
                        s.clients.fetch_add(1,SeqCst);
                        let state = s.clone();
                        if thread::Builder::new().spawn(move || {
                            let _ = serve(stream, &state);
                            state.clients.fetch_sub(1,SeqCst);
                        }).is_err() {
                            s.clients.fetch_sub(1,SeqCst);
                        }
                    }
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(idle));
                        idle = (idle + 2).min(40);
                    }
                    Err(_) => break,
                }
            }
            s.stop.store(true,SeqCst);
        })?;
        Ok(share)
    }
}

fn headers(
    s: &mut TcpStream,
    status: &str,
    kind: &str,
    length: u64,
    extra: &str,
) -> io::Result<()> {
    write!(
        s,
        "HTTP/1.1 {status}\r\nConnection: close\r\nContent-Type: {kind}\r\nContent-Length: {length}\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\nContent-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'\r\n{extra}\r\n"
    )
}
fn reply(s: &mut TcpStream, status: &str, kind: &str, body: &str) -> io::Result<()> {
    headers(s, status, kind, body.len() as u64, "")?;
    s.write_all(body.as_bytes())
}
fn error(s: &mut TcpStream, status: &str) -> io::Result<()> {
    reply(s, status, "text/plain", status)
}
fn serve(mut stream: TcpStream, s: &State) -> io::Result<()> {
    stream.set_nonblocking(false)?;
    let timeout = Some(Duration::from_secs(12));
    stream.set_read_timeout(timeout)?;
    stream.set_write_timeout(timeout)?;
    let mut reader = BufReader::new(&stream);
    let mut raw = Vec::new();
    while !raw.ends_with(b"\r\n\r\n") {
        s.check()?;
        if raw.len() >= 16384 {
            return error(&mut stream, "431 Header too large");
        }
        let limit = (16384 - raw.len()) as u64;
        if reader.by_ref().take(limit).read_until(b'\n', &mut raw)? == 0 {
            return Ok(());
        }
    }
    let mut fields = [httparse::EMPTY_HEADER; 64];
    let mut request = httparse::Request::new(&mut fields);
    if !matches!(request.parse(&raw), Ok(httparse::Status::Complete(_))) {
        return error(&mut stream, "400 Bad Request");
    }
    let header = |key: &str| {
        request
            .headers
            .iter()
            .find(|h| h.name.eq_ignore_ascii_case(key))
            .and_then(|h| std::str::from_utf8(h.value).ok())
    };
    let path = request.path.unwrap_or("");
    if header("host") != Some(&s.host) || header("transfer-encoding").is_some() || !s.open() {
        return error(&mut stream, "403 Forbidden");
    }
    let Some(route) = path.strip_prefix(&s.prefix) else {
        return error(&mut stream, "404 Not Found");
    };
    match (request.method.unwrap_or(""), route) {
        ("GET", "") => reply(&mut stream, "200 OK", "text/html; charset=utf-8", &page()),
        ("GET", "files") => {
            let catalog = s.catalog.lock().unwrap();
            let revision = catalog.revision;
            let changed = header("x-revision").and_then(|s| s.parse().ok()) != Some(revision);
            let files = changed.then(|| catalog.files.clone());
            drop(catalog);
            let list = files.map(|files| {
                files.iter().filter_map(|(id, p)| {
                    let meta = p.metadata().ok()?;
                    meta.is_file().then(|| json!({
                        "id": id, "name": p.file_name().unwrap().to_string_lossy(), "size": meta.len()
                    }))
                }).collect::<Vec<_>>()
            });
            let text = s
                .host
                .starts_with("127.0.0.1:")
                .then(|| s.text.lock().unwrap().0.clone());
            let data =
                json!({"files": list, "revision": revision, "seconds": s.seconds(),"portal":text});
            reply(&mut stream, "200 OK", "application/json", &data.to_string())
        }
        ("GET", r) if r.starts_with("file/") => {
            let path = r[5..].parse::<usize>().ok().and_then(|id| {
                s.catalog
                    .lock()
                    .unwrap()
                    .files
                    .iter()
                    .find(|f| f.0 == id)
                    .map(|f| f.1.clone())
            });
            let Some(p) = path else {
                return error(&mut stream, "404 Not Found");
            };
            let Ok(file) = fs::File::open(&p) else {
                return error(&mut stream, "404 Not Found");
            };
            let _transfer = Transfer::new(s);
            let meta = file.metadata()?;
            if !meta.is_file() {
                return error(&mut stream, "404 Not Found");
            }
            let name = p.file_name().unwrap().to_string_lossy();
            let fallback: String = name
                .chars()
                .map(|c| {
                    if c.is_ascii_alphanumeric() || ".-_ ".contains(c) {
                        c
                    } else {
                        '_'
                    }
                })
                .collect();
            let extra = format!(
                "Content-Disposition: attachment; filename=\"{fallback}\"; filename*=UTF-8''{}\r\n",
                utf8_percent_encode(&name, NON_ALPHANUMERIC)
            );
            headers(
                &mut stream,
                "200 OK",
                "application/octet-stream",
                meta.len(),
                &extra,
            )?;
            let result = s.copy(file, &mut stream, meta.len());
            let mut a = s.activity.lock().unwrap();
            a.last = name.to_string();
            a.failed = result.is_err();
            if result.is_ok() {
                a.sent += 1
            }
            result
        }
        ("POST", "note") if s.host.starts_with("127.0.0.1:") && header("x-quant") == Some("1") => {
            let Some(len) = header("content-length")
                .and_then(|n| n.parse::<usize>().ok())
                .filter(|n| *n <= 65536)
            else {
                return error(&mut stream, "413 Too Large");
            };
            let mut data = vec![0; len];
            reader.read_exact(&mut data)?;
            s.text.lock().unwrap().1 = String::from_utf8_lossy(&data).into();
            reply(&mut stream, "200 OK", "text/plain", "ok")
        }
        ("POST", r) if r.starts_with("upload/") => {
            if header("x-quant") != Some("1")
                || header("origin").is_some_and(|o| o != format!("http://{}", s.host))
            {
                return error(&mut stream, "403 Forbidden");
            }
            let Some(len) = header("content-length").and_then(|n| n.parse::<u64>().ok()) else {
                return error(&mut stream, "411 Length Required");
            };
            let Ok(name) = percent_decode_str(&r[7..]).decode_utf8() else {
                return error(&mut stream, "400 Bad Request");
            };
            if name.is_empty() || name.contains(['\\', '/']) || name == ".." || name == "." {
                return error(&mut stream, "400 Bad Request");
            }
            let name = safe_name(&name);
            let _transfer = Transfer::new(s);
            {
                let mut a = s.activity.lock().unwrap();
                if len > LIMIT || a.used + len > 4 * LIMIT || a.received + a.pending >= 1000 {
                    drop(a);
                    return error(&mut stream, "413 Too Large");
                }
                a.used += len;
                a.pending += 1;
            }
            let result = (|| {
                let mut temp = tempfile::NamedTempFile::new_in(&s.folder)?;
                s.copy(&mut reader, &mut temp, len)?;
                temp.flush()?;
                s.check()?;
                commit(temp, &s.folder, &name)
            })();
            let mut a = s.activity.lock().unwrap();
            a.failed = result.is_err();
            a.pending -= 1;
            match result {
                Ok(saved) => {
                    a.received += 1;
                    a.last = saved.clone();
                    drop(a);
                    reply(
                        &mut stream,
                        "201 Created",
                        "application/json",
                        &json!({"name":saved}).to_string(),
                    )
                }
                Err(_) => {
                    a.last = name;
                    a.used -= len;
                    drop(a);
                    error(&mut stream, "500 Transfer failed")
                }
            }
        }
        _ => error(&mut stream, "404 Not Found"),
    }
}

#[derive(Default)]
pub struct Panel {
    pub(super) devices: Vec<(String, String)>,
    pub(super) ip: String,
    pub(super) scanned: bool,
    files: Vec<PathBuf>,
    share: Option<Share>,
    background: bool,
    draft: String,
    published: String,
    message: String,
}
impl Panel {
    pub fn progress(&self) -> Option<Progress> {
        self.share.as_ref().map(|s| s.state.progress.clone())
    }
    pub fn sharing(&self) -> bool {
        self.share.is_some()
    }
    pub fn stop(&mut self) {
        *self = Default::default();
    }
    pub fn leave(&mut self) {
        if !self.background || !self.sharing() {
            self.stop();
        }
    }
    pub fn expire(&mut self, en: bool) {
        if self.share.as_ref().is_some_and(|s| !s.state.running()) {
            self.stop();
            self.message = tr(en, "Přenos skončil.", "Session ended.").into();
        }
    }
    pub fn banner(&mut self, ui: &mut Ui, en: bool) -> bool {
        let Some(share) = &self.share else {
            return false;
        };
        let secs = share.state.seconds();
        ui.ctx().request_repaint_after(Duration::from_secs(1));
        let r = line(ui, ui.available_width(), 31.);
        let title = format!(
            "{} · {}:{:02}",
            tr(en, "Přenos souborů", "File transfer"),
            secs / 60,
            secs % 60
        );
        let open = choice(ui, r.with_max_x(r.right() - 80.), &title, true).clicked();
        if choice(
            ui,
            r.with_min_x(r.right() - 74.),
            tr(en, "Ukončit", "Stop"),
            false,
        )
        .clicked()
        {
            self.stop();
        }
        open
    }
    pub fn portal_start(&mut self, folder: PathBuf) -> Result<String> {
        let s = Share::start(Ipv4Addr::LOCALHOST, folder, self.files.clone()).map_err(err)?;
        *s.state.expires.lock().unwrap() = Instant::now() + Duration::from_secs(7200);
        s.state.text.lock().unwrap().0 = self.published.clone();
        let url = s.url.clone();
        self.share = Some(s);
        Ok(url)
    }
    pub fn portal_text(&mut self, s: &str) {
        self.draft = s.chars().take(16000).collect();
        self.published = self.draft.clone();
        if let Some(share) = &self.share {
            share
                .state
                .text
                .lock()
                .unwrap()
                .0
                .clone_from(&self.published);
        }
    }
    pub fn activity(&self, en: bool) -> String {
        let Some(s) = &self.share else {
            return String::new();
        };
        let a = s.state.activity.lock().unwrap();
        format!(
            "{}  ↓ {}  ↑ {}{}",
            tr(en, "Přenos", "Transfer"),
            a.received,
            a.sent,
            if a.pending > 0 { "  …" } else { "" }
        )
    }
    pub fn portal_ui(&mut self, ui: &mut Ui, en: bool, edge: &mut bool) {
        let t = |a, b| tr(en, a, b);
        suite::toggle(
            ui,
            edge,
            t(
                "Zóna při tažení k okraji monitoru",
                "Drop zone at screen edges",
            ),
        );
        if let Some(s) = &self.share {
            ui.colored_label(green(), self.activity(en));
            if suite::button(
                ui,
                t("Otevřít přijaté soubory", "Open received files"),
                false,
            ) {
                let _ = system::explore(&s.state.folder, false);
            }
            let incoming = s.state.text.lock().unwrap().1.clone();
            if !incoming.is_empty() {
                ui.label(t("Z telefonu", "From phone"));
                ui.add(Label::new(&incoming).wrap().selectable(true));
                if suite::button(ui, t("Kopírovat text", "Copy text"), false) {
                    ui.ctx().copy_text(incoming);
                }
            }
        }
        self.add_ui(ui, en, 34.);
        ui.add(
            TextEdit::singleline(&mut self.draft)
                .hint_text(t("Text nebo odkaz", "Text or link"))
                .char_limit(16000)
                .desired_width(f32::INFINITY),
        );
        if suite::button(
            ui,
            t("Sdílet text s telefonem", "Share text with phone"),
            false,
        ) {
            self.portal_text(&self.draft.clone());
        }
        if !self.published.is_empty() {
            ui.add(Label::new(&self.published).truncate());
            if ui.button(t("Odebrat text", "Remove text")).clicked() {
                self.portal_text("");
            }
        }
        self.list_ui(ui, en, 31.);
    }
    fn sync_files(&self) {
        if let Some(share) = &self.share {
            share.state.catalog.lock().unwrap().replace(&self.files);
        }
    }
    fn add_ui(&mut self, ui: &mut Ui, en: bool, h: f32) {
        let mut files = ui.input(|i| {
            i.raw
                .dropped_files
                .iter()
                .filter_map(|f| f.path.clone())
                .collect::<Vec<_>>()
        });
        let area = line(ui, ui.available_width(), h);
        if choice(
            ui,
            area,
            tr(en, if cfg!(target_os = "macos") { "+ Přidat soubory z Macu" } else { "+ Přidat soubory z PC" }, if cfg!(target_os = "macos") { "+ Add files from Mac" } else { "+ Add files from PC" }),
            false,
        )
        .clicked()
        {
            files.extend(rfd::FileDialog::new().pick_files().unwrap_or_default());
        }
        self.extend(files);
    }
    pub fn extend(&mut self, files: Vec<PathBuf>) {
        if files.is_empty() {
            return;
        }
        let mut seen: HashSet<_> = self.files.iter().cloned().collect();
        let before = self.files.len();
        self.files.extend(
            files
                .into_iter()
                .filter(|f| seen.insert(f.clone()) && f.is_file()),
        );
        if self.files.len() != before {
            self.sync_files();
            self.message.clear();
        }
    }
    fn list_ui(&mut self, ui: &mut Ui, en: bool, h: f32) {
        if self.files.is_empty() {
            return;
        }
        let width = ui.available_width();
        let row = line(ui, width, h);
        label(
            ui,
            row.with_max_x(row.right() - 103.),
            &format!(
                "{} · {}",
                tr(en, "Pro telefon", "For phone"),
                self.files.len()
            ),
            green(),
            true,
        );
        let clear = choice(
            ui,
            row.with_min_x(row.right() - 100.),
            tr(en, "Odebrat vše", "Remove all"),
            false,
        )
        .clicked();
        let mut remove = None;
        for (i, f) in self.files.iter().enumerate() {
            let r = line(ui, width, h);
            if !ui.is_rect_visible(r) {
                continue;
            }
            let name = f.file_name().unwrap_or_default().to_string_lossy();
            let text = r.with_max_x(r.right() - h - 6.);
            label(ui, text, &name, TEXT, false);
            controls::tooltip(
                &ui.interact(text, ui.id().with(("file", i)), Sense::hover()),
                &f.display().to_string(),
            );
            if choice(ui, r.with_min_x(r.right() - h), "×", false).clicked() {
                remove = Some(i);
            }
        }
        if clear {
            self.files.clear();
        } else if let Some(i) = remove {
            self.files.remove(i);
        } else {
            return;
        }
        self.sync_files();
    }
    pub(super) fn scan(&mut self, preferred: &str) {
        self.ip = preferred.into();
        self.scanned = true;
        self.devices.clear();
        for nic in if_addrs::get_if_addrs().unwrap_or_default() {
            if let IpAddr::V4(ip) = nic.ip()
                && ip.is_private()
                && nic.is_oper_up()
            {
                let id = ip.to_string();
                if !self.devices.iter().any(|(i, _)| i == &id) {
                    self.devices
                        .push((id.clone(), format!("{id} · {}", nic.name)));
                }
            }
        }
        self.devices.sort_by_key(|(ip, name)| {
            let name = name.to_ascii_lowercase();
            (
                ["virtual", "vethernet", "vpn", "vmware", "wsl", "hyper-v", "tailscale"]
                    .iter()
                    .any(|s| name.contains(s)),
                !ip.starts_with("192.168."),
            )
        });
        if !self.devices.iter().any(|(ip, _)| ip == &self.ip) {
            self.ip = self
                .devices
                .first()
                .map(|d| d.0.clone())
                .unwrap_or_default();
        }
    }
    #[cfg(test)]
    pub fn demo(&mut self, active: bool) {
        self.stop();
        self.scanned = true;
        self.ip = "192.168.1.40".into();
        self.devices
            .push((self.ip.clone(), format!("{} · Ethernet", self.ip)));
        if active {
            self.share = Some(Share::prepare(
                format!("{}:54321", self.ip),
                PathBuf::new(),
                vec![],
            ));
        }
    }
}

fn line(ui: &mut Ui, w: f32, h: f32) -> Rect {
    ui.allocate_space(vec2(w, h)).1
}
fn label(ui: &Ui, r: Rect, value: &str, ink: Color32, bold: bool) {
    let g = controls::single_line(
        ui,
        value,
        font(if controls::compact(ui) { 13. } else { 15. }, bold),
        ink,
        r.width(),
    );
    ui.painter()
        .galley(pos2(r.left(), r.center().y - g.size().y / 2.), g, ink);
}
pub(super) fn paint_code(ui: &Ui, r: Rect, qr: &qrcode::QrCode) {
    let pixels = ui.ctx().pixels_per_point();
    let n = qr.width();
    let size = (r.width() * pixels / (n + 8) as f32).floor().max(1.) / pixels;
    let offset = (r.left() + (r.width() - (n + 8) as f32 * size) / 2., r.top());
    let start = pos2(
        (offset.0 * pixels).round() / pixels,
        (offset.1 * pixels).round() / pixels,
    );
    ui.painter().rect_filled(
        Rect::from_min_size(start, Vec2::splat((n + 8) as f32 * size)),
        5,
        Color32::WHITE,
    );
    for y in 0..n {
        for x in 0..n {
            if qr[(x, y)] == qrcode::Color::Dark {
                let origin = start + vec2((x + 4) as f32 * size, (y + 4) as f32 * size);
                ui.painter().rect_filled(
                    Rect::from_min_size(origin, Vec2::splat(size)),
                    0,
                    Color32::BLACK,
                );
            }
        }
    }
}

impl App {
    pub fn phone_ui(&mut self, ui: &mut Ui) {
        let en = self.p.en;
        let t = |a, b| tr(en, a, b);
        let p = &mut self.phone;
        let small = ui.available_width() < 440. || ui.ctx().screen_rect().height() < 430.;
        let h = if small { 32. } else { 40. };
        let width = ui.available_width();
        let folder = self.p.folder.join("Phone");
        ui.spacing_mut().item_spacing.y = if small { 6. } else { 10. };
        if let Some(share) = &p.share {
            ui.ctx().request_repaint_after(Duration::from_millis(500));
            let state = &share.state;
            let secs = state.seconds();
            firewall::hint(ui, en, firewall::Listener::Transfer);
            let size = if small {
                (width * 0.49).min(160.)
            } else {
                (width * 0.48).min(255.)
            };
            let area = line(ui, width, size.max(4. * h + 15.));
            let qr = Rect::from_min_size(area.min, Vec2::splat(size));
            paint_code(ui, qr, &share.qr);
            let right = area.with_min_x(qr.right() + if small { 9. } else { 22. });
            let row = |i: f32| {
                Rect::from_min_size(right.min + vec2(0., (h + 5.) * i), vec2(right.width(), h))
            };
            label(
                ui,
                row(0.),
                &format!(
                    "{}  ·  {:02}:{:02}",
                    t("Sdílení", "Sharing"),
                    secs / 60,
                    secs % 60
                ),
                green(),
                true,
            );
            if choice(ui, row(1.), t("Kopírovat odkaz", "Copy link"), false).clicked() {
                ui.ctx().copy_text(share.url.clone());
                p.message = t("Odkaz zkopírován", "Link copied").into();
            }
            if choice(ui, row(2.), t("Přijaté soubory", "Received files"), false).clicked()
                && let Err(e) = system::explore(&state.folder, false)
            {
                self.notice = e;
            }
            let stop = button(ui, row(3.), t("Ukončit", "Stop sharing"), true, false).clicked();
            let a = state.activity.lock().unwrap();
            let stats = format!(
                "{} {}   ·   {} {}",
                t("Přijato", "Received"),
                a.received,
                t("Odesláno", "Sent"),
                a.sent
            );
            ui.colored_label(TEXT, stats);
            if !a.last.is_empty() {
                let r = line(ui, width, 20.);
                label(
                    ui,
                    r,
                    &format!(
                        "{}  {}",
                        if a.failed {
                            t("Chyba", "Failed")
                        } else {
                            "✓"
                        },
                        a.last
                    ),
                    if a.failed { RED } else { green() },
                    false,
                );
            }
            drop(a);
            if stop {
                p.stop();
                return;
            }
            p.add_ui(ui, en, h);
            controls::checkbox(
                ui,
                &mut p.background,
                t(
                    "Přenášet i při přepnutí nebo minimalizaci",
                    "Keep sharing when switching tools or minimizing",
                ),
            );
            controls::hint(
                ui,
                t(
                    "Načti QR na telefonu. Výběr se aktualizuje sám. Odebrání zablokuje nová stažení.",
                    "Scan the QR on your phone. The list updates automatically. Removing a file blocks new downloads.",
                ),
            );
            p.list_ui(ui, en, h);
            let r = line(ui, width, h);
            if choice(
                ui,
                r,
                t("Obnovit čas na 15 minut", "Reset timer to 15 minutes"),
                false,
            )
            .clicked()
                && let Some(s) = &p.share
                && s.state.open()
            {
                *s.state.expires.lock().unwrap() = Instant::now() + TTL;
            }
        } else {
            if !p.scanned && self.a.hwnd != 0 {
                p.scan(&self.p.mobile.ip);
            }
            let top = line(ui, width, h);
            let refresh = top.with_min_x(top.right() - if small { 77. } else { 95. });
            if choice(ui, refresh, t("Obnovit", "Refresh"), false).clicked() {
                p.scan(&self.p.mobile.ip);
                p.message.clear();
            }
            if p.devices.is_empty() {
                label(
                    ui,
                    top.with_max_x(refresh.left() - 6.),
                    t("Chybí místní síť", "No local network"),
                    RED,
                    true,
                );
            } else {
                let before = p.ip.clone();
                controls::combo(
                    ui,
                    top.with_max_x(refresh.left() - 6.),
                    "lan",
                    t("Síť", "LAN"),
                    &mut p.ip,
                    &p.devices,
                );
                if before != p.ip {
                    self.p.mobile.ip = p.ip.clone();
                }
            }
            p.add_ui(ui, en, h + if small { 10. } else { 24. });
            if p.files.is_empty() {
                controls::hint(
                    ui,
                    t(
                        "Pro příjem z telefonu stačí spustit sdílení.",
                        "To receive from your phone, just start sharing.",
                    ),
                );
            }
            let start = ui
                .add_enabled_ui(!p.devices.is_empty(), |ui| {
                    let r = line(ui, width, h + 3.);
                    button(
                        ui,
                        r,
                        t("Spustit sdílení · 15 min", "Start sharing · 15 min"),
                        true,
                        true,
                    )
                    .clicked()
                })
                .inner;
            if start && let Ok(ip) = p.ip.parse() {
                match Share::start(ip, folder.clone(), p.files.clone()) {
                    Ok(s) => {
                        self.p.mobile.ip = p.ip.clone();
                        p.share = Some(s);
                        p.message.clear();
                        ui.ctx().request_repaint();
                    }
                    Err(e) => {
                        self.notice = format!(
                            "{}  {e}",
                            t("Sdílení nelze spustit.", "Could not start sharing.")
                        )
                    }
                }
            }
            controls::hint(
                ui,
                t(
                    if cfg!(target_os = "macos") { "Telefon i Mac připoj ke stejné důvěryhodné síti. Přenos je nešifrovaný. Kdo má odkaz, může posílat soubory a stahovat výběr." } else { "Telefon i PC připoj ke stejné důvěryhodné síti. Přenos je nešifrovaný. Kdo má odkaz, může posílat soubory a stahovat výběr." },
                    "Use the same trusted network. Transfers are unencrypted. Anyone with the link can upload and download selected files.",
                ),
            );
            p.list_ui(ui, en, h);
            if folder.is_dir() {
                let r = line(ui, width, h);
                if choice(
                    ui,
                    r,
                    t("Otevřít přijaté soubory", "Open received files"),
                    false,
                )
                .clicked()
                    && let Err(e) = system::explore(&folder, false)
                {
                    self.notice = e;
                }
            }
            if !small {
                let r = line(ui, width, 22.);
                label(ui, r, &folder.display().to_string(), MUTED, false);
                controls::tooltip(
                    &ui.interact(r, ui.id().with("folder"), Sense::hover()),
                    &folder.display().to_string(),
                );
            }
        }
        if !p.message.is_empty() {
            ui.colored_label(green(), &p.message);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn exchange(host: &str, msg: &str, body: &[u8]) -> Vec<u8> {
        let mut c = TcpStream::connect(host).unwrap();
        c.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        c.write_all(msg.as_bytes()).unwrap();
        c.write_all(body).unwrap();
        c.shutdown(std::net::Shutdown::Write).unwrap();
        let mut bytes = Vec::new();
        c.read_to_end(&mut bytes).unwrap();
        bytes
    }
    fn request(s: &State, method: &str, route: &str, body: &[u8]) -> Vec<u8> {
        exchange(
            &s.host,
            &format!(
                "{method} {}{route} HTTP/1.1\r\nHost: {}\r\nOrigin: http://{}\r\nX-QUANT: 1\r\nContent-Length: {}\r\n\r\n",
                s.prefix,
                s.host,
                s.host,
                body.len()
            ),
            body,
        )
    }
    fn content(data: &[u8]) -> &[u8] {
        &data[data.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4..]
    }
    #[test]
    fn phone_roundtrip() {
        let root = tempfile::tempdir().unwrap();
        let out = root.path().join("Phone");
        let file = root.path().join("Čaj & žluť.png");
        let bytes = (0..179200).map(|k| k as u8).collect::<Vec<_>>();
        fs::write(&file, &bytes).unwrap();
        let share = Share::start(Ipv4Addr::LOCALHOST, out.clone(), vec![file]).unwrap();
        let s = &share.state;
        assert_eq!(content(&request(s, "GET", "", &[])), page().as_bytes());
        let data: V = serde_json::from_slice(content(&request(s, "GET", "files", &[]))).unwrap();
        assert_eq!(data["files"][0]["name"], "Čaj & žluť.png");
        assert_eq!(content(&request(s, "GET", "file/0", &[])), bytes);
        let route = format!(
            "upload/{}",
            utf8_percent_encode("Příjem 🧡.jpg", NON_ALPHANUMERIC)
        );
        assert!(request(s, "POST", &route, &bytes).starts_with(b"HTTP/1.1 201"));
        assert!(request(s, "POST", &route, b"two").starts_with(b"HTTP/1.1 201"));
        assert_eq!(fs::read(out.join("Příjem 🧡.jpg")).unwrap(), bytes);
        assert_eq!(fs::read(out.join("Příjem 🧡 (1).jpg")).unwrap(), b"two");
        assert_eq!(s.activity.lock().unwrap().received, 2);
        assert_eq!(s.activity.lock().unwrap().sent, 1);
        let state = s.clone();
        drop(share);
        assert!(!state.open());
    }
    #[test]
    fn a_running_upload_outlives_the_session() {
        let root = tempfile::tempdir().unwrap();
        let mut panel = Panel::default();
        panel.share = Some(Share::start(Ipv4Addr::LOCALHOST, root.path().into(), vec![]).unwrap());
        let s = panel.share.as_ref().unwrap().state.clone();
        let mut c = TcpStream::connect(&s.host).unwrap();
        c.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        let head = format!(
            "POST {}upload/big.bin HTTP/1.1\r\nHost: {}\r\nX-QUANT: 1\r\nContent-Length: 6\r\n\r\none",
            s.prefix, s.host
        );
        c.write_all(head.as_bytes()).unwrap();
        while s.activity.lock().unwrap().pending == 0 {
            thread::sleep(Duration::from_millis(5));
        }
        *s.expires.lock().unwrap() = Instant::now();
        thread::sleep(Duration::from_millis(150));
        panel.expire(true);
        assert!(panel.sharing());
        // Nothing new may start.
        assert!(request(&s, "GET", "files", &[]).starts_with(b"HTTP/1.1 403"));
        assert!(request(&s, "POST", "upload/new.bin", b"x").starts_with(b"HTTP/1.1 403"));
        c.write_all(b"two").unwrap();
        let mut reply = Vec::new();
        c.read_to_end(&mut reply).unwrap();
        assert!(reply.starts_with(b"HTTP/1.1 201"), "{}", String::from_utf8_lossy(&reply));
        assert_eq!(fs::read(root.path().join("big.bin")).unwrap(), b"onetwo");
        while s.running() {
            thread::sleep(Duration::from_millis(5));
        }
        panel.expire(true);
        assert!(!panel.sharing());
    }
    #[test]
    fn stopping_ends_a_running_upload() {
        let root = tempfile::tempdir().unwrap();
        let share = Share::start(Ipv4Addr::LOCALHOST, root.path().into(), vec![]).unwrap();
        let s = share.state.clone();
        let _transfer = Transfer::new(&s);
        *s.expires.lock().unwrap() = Instant::now();
        assert!(s.running() && !s.open());
        *s.expires.lock().unwrap() = Instant::now() - LONGEST;
        assert!(!s.running());
        *s.expires.lock().unwrap() = Instant::now() + TTL;
        drop(share);
        assert!(!s.running() && s.check().is_err());
    }
    #[test]
    fn parallel_uploads_with_matching_names_do_not_overwrite() {
        let root = tempfile::tempdir().unwrap();
        let share = Share::start(Ipv4Addr::LOCALHOST, root.path().into(), vec![]).unwrap();
        let s = &share.state;
        thread::scope(|scope| {
            for bytes in [b"one", b"two"] {
                scope.spawn(move || {
                    assert!(
                        request(s, "POST", "upload/demo.txt", bytes).starts_with(b"HTTP/1.1 201")
                    );
                });
            }
        });
        let mut results = fs::read_dir(root.path())
            .unwrap()
            .map(|entry| fs::read(entry.unwrap().path()).unwrap())
            .collect::<Vec<_>>();
        results.sort();
        assert_eq!(results, [b"one", b"two"]);
        let a = s.activity.lock().unwrap();
        assert_eq!((a.received, a.pending, a.used), (2, 0, 6));
    }
    #[test]
    fn live_selection_never_reuses_download_links() {
        let root = tempfile::tempdir().unwrap();
        let a = root.path().join("first.txt");
        let b = root.path().join("second.txt");
        fs::write(&a, b"one").unwrap();
        fs::write(&b, b"two").unwrap();
        let mut panel = Panel::default();
        panel.share = Some(Share::start(Ipv4Addr::LOCALHOST, root.path().into(), vec![]).unwrap());
        let s = panel.share.as_ref().unwrap().state.clone();
        let list =
            || serde_json::from_slice::<V>(content(&request(&s, "GET", "files", &[]))).unwrap();
        assert_eq!(list()["files"], json!([]));
        panel.files = vec![a.clone(), b.clone()];
        panel.sync_files();
        let both = list();
        assert_eq!(both["files"].as_array().unwrap().len(), 2);
        let same = exchange(
            &s.host,
            &format!(
                "GET {}files HTTP/1.1\r\nHost: {}\r\nX-Revision: {}\r\n\r\n",
                s.prefix, s.host, both["revision"]
            ),
            &[],
        );
        assert!(serde_json::from_slice::<V>(content(&same)).unwrap()["files"].is_null());
        panel.files.remove(0);
        panel.sync_files();
        assert_ne!(list()["revision"], both["revision"]);
        assert!(request(&s, "GET", "file/0", &[]).starts_with(b"HTTP/1.1 404"));
        assert_eq!(content(&request(&s, "GET", "file/1", &[])), b"two");
        panel.files.push(a);
        panel.sync_files();
        assert_eq!(content(&request(&s, "GET", "file/2", &[])), b"one");
        panel.files.clear();
        panel.sync_files();
        assert!(request(&s, "GET", "file/1", &[]).starts_with(b"HTTP/1.1 404"));
        panel.background = true;
        panel.leave();
        assert!(s.open());
        panel.stop();
        assert!(!s.open());
        assert!(!panel.background);
    }
    #[test]
    fn phone_rejects_bad_requests_and_incomplete_uploads() {
        let root = tempfile::tempdir().unwrap();
        let share = Share::start(Ipv4Addr::LOCALHOST, root.path().to_path_buf(), vec![]).unwrap();
        let s = &share.state;
        let host = &s.host;
        let token = &s.prefix;
        for (req, code) in [
            (format!("GET /invalid/files HTTP/1.1\r\nHost: {host}"), 404),
            (format!("GET {token}files HTTP/1.1\r\nHost: other"), 403),
            (
                format!("POST {token}upload/x HTTP/1.1\r\nHost: {host}\r\nContent-Length: 0"),
                403,
            ),
            (
                format!(
                    "POST {token}upload/x HTTP/1.1\r\nHost: {host}\r\nX-QUANT: 1\r\nContent-Length: 9\r\nOrigin: http://other"
                ),
                403,
            ),
            (
                format!(
                    "POST {token}upload/x HTTP/1.1\r\nHost: {host}\r\nX-QUANT: 1\r\nContent-Length: 99999999999"
                ),
                413,
            ),
            (
                format!(
                    "POST {token}upload/x HTTP/1.1\r\nHost: {host}\r\nX-QUANT: 1\r\nContent-Length: 9"
                ),
                500,
            ),
        ] {
            let reply = exchange(host, &format!("{req}\r\n\r\n"), b"");
            assert!(
                reply.starts_with(format!("HTTP/1.1 {code}").as_bytes()),
                "{}",
                String::from_utf8_lossy(&reply)
            );
        }
        for route in ["upload/..%2Ffile", "upload/%5Cfile", "upload/.."] {
            assert!(request(s, "POST", route, b"").starts_with(b"HTTP/1.1 400"))
        }
        assert!(request(s, "GET", "file/0", &[]).starts_with(b"HTTP/1.1 404"));
        assert_eq!(root.path().read_dir().unwrap().count(), 0);
        assert_eq!(safe_name("NUL.txt"), "_NUL.txt");
        assert_eq!(safe_name("com1.jpg"), "_com1.jpg");
        assert_eq!(safe_name("Comp.jpg"), "Comp.jpg");
        // A long name is cut before the extension.
        let long = safe_name(&format!("{}.jpg", "ž".repeat(200)));
        assert_eq!((long.chars().count(), long.ends_with("ž.jpg")), (120, true));
        assert_eq!(safe_name(&"a".repeat(200)).len(), 120);
        assert_eq!(safe_name(&format!("{}.lnk", "a".repeat(200))).len(), 129);
        assert_eq!(safe_name("A:stream"), "A_stream");
        assert_eq!(safe_name("test.lnk"), "test.lnk.download");
        #[cfg(target_os = "macos")]
        assert_eq!(safe_name("a.Command"), "a.Command.download");
    }
}
