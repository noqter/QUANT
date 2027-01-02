//! AI accounts of the user for the assistant. Keys and sign-ins stay on this PC,
//! encrypted by Windows for the current user, and go only to their own service.
use super::*;
use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use layout::{MUTED, RED, action_cell, tr};
use std::{
    io::{BufRead as _, BufReader, Write as _},
    process::{Child, Command, Stdio},
    time::{SystemTime, UNIX_EPOCH},
};

const FILE: &str = "accounts";

pub struct Service {
    pub id: &'static str,
    pub name: &'static str,
    /// Request format in `ui/assistant.cjs`.
    pub kind: &'static str,
    pub url: &'static str,
    /// Where to create a key. Empty if the service has a sign-in for apps.
    page: &'static str,
}
const fn service(id: &'static str, name: &'static str, kind: &'static str, url: &'static str, page: &'static str) -> Service {
    Service { id, name, kind, url, page }
}
pub const SERVICES: [Service; 7] = [
    service("chatgpt", "ChatGPT", "chatgpt", "", ""),
    service("claude", "Claude", "claude", "", "https://platform.claude.com/settings/keys"),
    service("grok", "Grok", "chat", "https://api.x.ai/v1", "https://console.x.ai"),
    service("gemini", "Gemini", "chat", "https://generativelanguage.googleapis.com/v1beta/openai", "https://aistudio.google.com/apikey"),
    service("openrouter", "OpenRouter", "chat", "https://openrouter.ai/api/v1", ""),
    service("openai", "OpenAI API", "chat", "https://api.openai.com/v1", "https://platform.openai.com/api-keys"),
    service("aiapi", "AI API (aiapi.network)", "chat", "https://api.aiapi.network/v1", "https://aiapi.network/keys"),
];
pub fn find(id: &str) -> Option<&'static Service> {
    SERVICES.iter().find(|s| s.id == id)
}

#[derive(Serialize, Deserialize, Clone, Default, PartialEq)]
#[serde(default)]
pub struct Account {
    /// The API key or the access token. Empty after signing out.
    pub key: String,
    refresh: String,
    identity: String,
    client: String,
    host: String,
    subject: String,
    name: String,
    /// When the access token ends, in Unix seconds. 0 for a key.
    expires: u64,
    models: Vec<String>,
}
impl Account {
    /// The model to use until the user picks one.
    pub fn best(&self) -> &str {
        self.models.first().map_or("", |m| m)
    }
}
type Store = HashMap<String, Account>;
static BOOK: Mutex<Option<Book>> = Mutex::new(None);

/// Encrypts or decrypts for the Windows user who is signed in.
fn protect(data: &[u8], seal: bool) -> Option<Vec<u8>> {
    use windows_sys::Win32::{Foundation::LocalFree, Security::Cryptography::*};
    let input = CRYPT_INTEGER_BLOB { cbData: data.len().try_into().ok()?, pbData: data.as_ptr().cast_mut() };
    let mut out = CRYPT_INTEGER_BLOB::default();
    use std::ptr::null;
    unsafe {
        let done = if seal {
            CryptProtectData(&input, null(), null(), null(), null(), CRYPTPROTECT_UI_FORBIDDEN, &mut out)
        } else {
            CryptUnprotectData(&input, std::ptr::null_mut(), null(), null(), null(), CRYPTPROTECT_UI_FORBIDDEN, &mut out)
        };
        if done == 0 {
            return None;
        }
        let result = std::slice::from_raw_parts(out.pbData, out.cbData as usize).to_vec();
        LocalFree(out.pbData.cast());
        Some(result)
    }
}
/// Why the saved accounts are not there.
enum Unread {
    /// The file is locked or the disk fails. It may work later.
    Blocked,
    /// The content makes no sense, or belongs to another Windows user.
    Damaged,
}
/// The accounts and the folder with their file. Nothing is saved over a file
/// that could not be read.
#[derive(Default)]
struct Book {
    store: Store,
    /// None keeps everything in memory, as in tests.
    folder: Option<PathBuf>,
    /// The file still waits to be read, not before this moment.
    unread: Option<Instant>,
}
impl Book {
    fn open(folder: PathBuf) -> Self {
        Self { folder: Some(folder), unread: Some(Instant::now()), ..Default::default() }
    }
    fn load(folder: &Path) -> std::result::Result<Store, Unread> {
        let data = match fs::read(folder.join(format!("{FILE}.json"))) {
            Ok(data) => data,
            // Only a missing file means that there are no accounts yet.
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Store::new()),
            Err(_) => return Err(Unread::Blocked),
        };
        let open = || {
            let text: String = serde_json::from_slice(&data).ok()?;
            serde_json::from_slice(&protect(&B64.decode(text).ok()?, false)?).ok()
        };
        open().ok_or(Unread::Damaged)
    }
    /// Reads the file if that is still to be done. Newer accounts stay.
    fn catch_up(&mut self) -> std::result::Result<(), Unread> {
        if let (Some(folder), Some(_)) = (&self.folder, self.unread) {
            match Self::load(folder) {
                Ok(saved) => {
                    for (id, account) in saved {
                        self.store.entry(id).or_insert(account);
                    }
                    self.unread = None;
                }
                Err(e) => {
                    self.unread = Some(Instant::now() + Duration::from_secs(5));
                    return Err(e);
                }
            }
        }
        Ok(())
    }
    fn save(&mut self) {
        let Some(folder) = self.folder.clone() else { return };
        match self.catch_up() {
            Ok(()) => {}
            Err(Unread::Blocked) => return,
            Err(Unread::Damaged) => {
                // Kept under another name, in case it can be repaired.
                if fs::rename(folder.join(format!("{FILE}.json")), folder.join(format!("{FILE}.damaged.json"))).is_err() {
                    return;
                }
                self.unread = None;
            }
        }
        if let Some(sealed) = serde_json::to_vec(&self.store).ok().and_then(|data| protect(&data, true)) {
            let _ = write_to(&folder, FILE, &B64.encode(sealed));
        }
    }
}
fn with<T>(work: impl FnOnce(&mut Book) -> T) -> T {
    let mut book = BOOK.lock().unwrap();
    let book = book.get_or_insert_with(|| if cfg!(test) { Book::default() } else { Book::open(dir()) });
    if book.unread.is_some_and(|at| Instant::now() >= at) {
        let _ = book.catch_up();
    }
    work(book)
}
pub fn get(id: &str) -> Option<Account> {
    with(|b| b.store.get(id).filter(|a| !a.key.is_empty()).cloned())
}
/// A failed save keeps the account until QUANT is closed.
fn put(id: &str, account: Account) {
    with(|b| {
        b.store.insert(id.into(), account);
        b.save();
    })
}
/// Signs out here. The registered client stays for the next sign-in.
pub fn forget(id: &str) {
    if let Some(a) = with(|b| b.store.get(id).cloned()) {
        put(id, Account { client: a.client, host: a.host, subject: a.subject, ..Default::default() });
    }
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct Line {
    open: String,
    account: Option<Account>,
    models: Vec<String>,
    error: String,
}
#[derive(Default)]
struct Helper {
    child: Option<Child>,
    /// The user has cancelled, so no further helper may start.
    cancelled: bool,
}
type Running = Arc<Mutex<Helper>>;
/// Runs `ui/account.cjs`. A sign-in first prints the page to open.
fn node(input: V, running: &Running, mut open: impl FnMut(String)) -> Result<Line> {
    let network = |_| "network".to_owned();
    // Held until the child is stored, so a cancel cannot slip in between.
    let mut helper = running.lock().unwrap();
    if helper.cancelled {
        return Err("denied".into());
    }
    let mut child = engine::hidden(Command::new(engine::tools().join("node.exe")))
        .env_remove("NODE_OPTIONS")
        .args(["-e", include_str!("../ui/account.cjs")])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(network)?;
    let (mut stdin, stdout) = (child.stdin.take().unwrap(), child.stdout.take().unwrap());
    helper.child = Some(child);
    drop(helper);
    let sent = write!(stdin, "{input}");
    drop(stdin);
    let mut last = Line { error: "network".into(), ..Default::default() };
    for text in BufReader::new(stdout).lines().map_while(std::io::Result::ok) {
        last = serde_json::from_str(&text).unwrap_or(last);
        if !last.open.is_empty() {
            open(std::mem::take(&mut last.open));
            // Nothing follows if the user cancels.
            last.error = "network".into();
        }
    }
    let child = running.lock().unwrap().child.take();
    if let Some(mut child) = child {
        let _ = child.wait();
    }
    sent.map_err(network)?;
    if last.error.is_empty() { Ok(last) } else { Err(last.error) }
}
/// The account with a token that is still valid for a question.
pub fn fresh(id: &str) -> Result<Account> {
    renew(id, |account| node(json!({"do":"refresh","account":account}), &Running::default(), |_| {}))
}
/// Each refresh token works once, so only one renewal runs at a time.
fn renew(id: &str, ask: impl FnOnce(&Account) -> Result<Line>) -> Result<Account> {
    static ONE: Mutex<()> = Mutex::new(());
    let _one = ONE.lock().unwrap_or_else(|e| e.into_inner());
    let account = get(id).ok_or("signin")?;
    let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs());
    if account.expires == 0 || account.expires > now + 120 {
        return Ok(account);
    }
    let answer = ask(&account);
    // The user may have disconnected or signed in again in the meantime.
    let current = get(id).is_some_and(|a| a.refresh == account.refresh);
    match answer {
        Ok(Line { account: Some(new), .. }) if current => {
            put(id, new.clone());
            Ok(new)
        }
        Ok(Line { account: Some(new), .. }) => {
            revoke(new);
            Err("signin".into())
        }
        Ok(_) => Err("signin".into()),
        Err(e) => {
            if e == "signin" && current {
                forget(id);
            }
            Err(e)
        }
    }
}
/// Tells the service that a sign-in is no longer used.
fn revoke(account: Account) {
    if !account.refresh.is_empty() && !cfg!(test) {
        std::thread::spawn(move || node(json!({"do":"logout","account":account}), &Running::default(), |_| {}));
    }
}

enum Step {
    Open(String),
    Done(Result<()>),
}
struct Task {
    steps: mpsc::Receiver<Step>,
    running: Running,
}
impl Drop for Task {
    fn drop(&mut self) {
        let mut helper = self.running.lock().unwrap();
        helper.cancelled = true;
        if let Some(child) = &mut helper.child {
            let _ = child.kill();
        }
    }
}
/// The form that connects one service.
#[derive(Default)]
pub struct Form {
    key: String,
    task: Option<Task>,
    failed: String,
}
impl Form {
    /// `other` signs in with a different account instead of the one used before.
    fn start(&mut self, service: &'static Service, other: bool, ctx: &Context) {
        let key = std::mem::take(&mut self.key).trim().to_owned();
        let mut saved = with(|b| b.store.get(service.id).cloned()).unwrap_or_default();
        if other {
            // The registration belongs to one account. Only the name of this PC stays.
            saved = Account { host: saved.host, ..Default::default() };
        }
        let (tx, steps) = mpsc::channel();
        let running = Running::default();
        let (ctx, child) = (ctx.clone(), running.clone());
        self.failed.clear();
        self.task = Some(Task { steps, running });
        std::thread::spawn(move || {
            let work = || -> Result<()> {
                let mut account = if service.page.is_empty() {
                    let input = json!({"do":"login","service":service.id,"account":saved});
                    let show = |url| {
                        let _ = tx.send(Step::Open(url));
                        ctx.request_repaint();
                    };
                    node(input, &child, show)?.account.ok_or("signin")?
                } else {
                    Account { key, ..Default::default() }
                };
                // Also shows whether the key works.
                account.models = node(json!({"do":"models","service":service.id,"account":account}), &child, |_| {})?.models;
                if child.lock().unwrap().cancelled {
                    revoke(account);
                    return Err("denied".into());
                }
                put(service.id, account);
                Ok(())
            };
            let _ = tx.send(Step::Done(work()));
            ctx.request_repaint();
        });
    }
    /// Returns true right after a new sign-in.
    fn poll(&mut self, ctx: &Context, en: bool) -> bool {
        let Some(task) = &self.task else { return false };
        match task.steps.try_recv() {
            Ok(Step::Open(url)) if ["https://auth.openai.com/", "https://openrouter.ai/"].iter().any(|v| url.starts_with(v)) => {
                ctx.open_url(OpenUrl::new_tab(url));
            }
            Ok(Step::Done(result)) => {
                self.task = None;
                self.failed = result.as_ref().err().map(|e| reason(e, en)).unwrap_or_default();
                return result.is_ok();
            }
            Err(mpsc::TryRecvError::Disconnected) => self.task = None,
            _ => ctx.request_repaint_after(Duration::from_millis(300)),
        }
        false
    }
    /// Shows how to connect the service, or the connected account with its model.
    pub fn ui(&mut self, ui: &mut Ui, service: &'static Service, model: &mut String, en: bool) -> bool {
        let t = |a, b| tr(en, a, b);
        let new = self.poll(ui.ctx(), en);
        if self.task.is_some() {
            ui.label(if service.page.is_empty() {
                t("Dokonči přihlášení v prohlížeči…", "Finish signing in in your browser…")
            } else {
                t("Ověřuji klíč…", "Checking the key…")
            });
            if action_cell(ui, t("Zrušit", "Cancel"), false) {
                self.task = None;
            }
            return false;
        }
        if let Some(account) = get(service.id) {
            if !account.models.contains(model) {
                *model = account.models.first().cloned().unwrap_or_default();
            }
            let models: Vec<_> = account.models.iter().map(|m| (m.clone(), m.clone())).collect();
            layout::choose(ui, "assistant-model", "Model", model, &models);
            let mut label = format!("{} {}", t("Odpojit", "Disconnect"), service.name);
            if !account.name.is_empty() {
                label += &format!(" ({})", account.name);
            }
            if action_cell(ui, &label, false) {
                forget(service.id);
                revoke(account);
            }
            return new;
        }
        controls::hint(ui, about(service.id, en));
        if !self.failed.is_empty() {
            ui.colored_label(RED, &self.failed);
        }
        if service.page.is_empty() {
            if action_cell(ui, &format!("{} {}", t("Pokračovat přes", "Continue with"), service.name), true) {
                self.start(service, false, ui.ctx());
            }
            let known = with(|b| b.store.get(service.id).is_some_and(|a| !a.client.is_empty()));
            if known && action_cell(ui, t("Použít jiný účet", "Use another account"), false) {
                self.start(service, true, ui.ctx());
            }
            return false;
        }
        if action_cell(ui, t("1. Vytvořit klíč na webu", "1. Create a key on the website"), false) {
            ui.ctx().open_url(OpenUrl::new_tab(service.page));
        }
        ui.label(t("2. Vlož klíč sem", "2. Paste the key here"));
        let small = controls::compact(ui);
        let row = ui.allocate_space(vec2(ui.available_width(), if small { 34. } else { 42. })).1;
        let button = row.with_min_x(row.right() - if small { 74. } else { 104. });
        let edit = TextEdit::singleline(&mut self.key).password(true).char_limit(400).vertical_align(Align::Center).margin(Margin::symmetric(10, 6));
        let edit = controls::place(ui, row.with_max_x(button.left() - 6.), edit);
        let enter = edit.lost_focus() && ui.input(|i| i.key_pressed(Key::Enter));
        let ready = self.key.trim().len() > 8;
        if (controls::button(ui, button, t("Připojit", "Connect"), ready, ready).clicked() || enter) && ready {
            self.start(service, false, ui.ctx());
        }
        ui.colored_label(MUTED, t("Klíč zůstane zašifrovaný na tomto počítači.", "The key stays encrypted on this PC."));
        false
    }
}
fn about(id: &str, en: bool) -> &'static str {
    match id {
        "chatgpt" => tr(
            en,
            "Přihlas se účtem ChatGPT. Otázky čerpají tvůj plán Plus nebo Pro, žádný klíč není potřeba.",
            "Sign in with your ChatGPT account. Questions use your Plus or Pro plan, no key needed.",
        ),
        "openrouter" => tr(
            en,
            "Jedno přihlášení pro Claude, GPT, Grok, Gemini a další. Platíš podle spotřeby.",
            "One sign-in for Claude, GPT, Grok, Gemini and more. You pay for what you use.",
        ),
        "claude" => tr(
            en,
            "Anthropic nedovoluje přihlášení účtem Claude.ai v jiných aplikacích. Potřebuješ API klíč, který se platí zvlášť.",
            "Anthropic does not allow signing in with a Claude.ai account in other apps. You need an API key, which is billed separately.",
        ),
        "gemini" => tr(
            en,
            "Potřebuješ klíč z Google AI Studio. Podmínky a ceny určuje Google.",
            "You need a key from Google AI Studio. Google sets the terms and prices.",
        ),
        _ => tr(
            en,
            "Potřebuješ API klíč. Platí se podle spotřeby, odděleně od předplatného.",
            "You need an API key. It is billed by use, separately from a subscription.",
        ),
    }
}
/// Explains an error of an account in words.
pub fn reason(error: &str, en: bool) -> String {
    let t = |a, b| tr(en, a, b);
    match error {
        "signin" => t("Služba účet odmítla. Připoj ho znovu.", "The service refused the account. Connect it again."),
        "denied" => t("Přihlášení bylo zrušeno.", "The sign-in was cancelled."),
        "other" => t("Tohle je jiný účet než minule. Vyber „Použít jiný účet“.", "This is a different account than before. Choose “Use another account”."),
        "identity" => t("Přihlášení se nepodařilo bezpečně ověřit. Zkus to znovu.", "The sign-in could not be verified. Try again."),
        "plan" => t("Tento účet nedovoluje použít plán ChatGPT v jiných aplikacích.", "This account does not allow using the ChatGPT plan in other apps."),
        "credit" => t("Na účtu není kredit.", "The account has no credit left."),
        "limit" => t("Limit účtu je vyčerpaný. Zkus to později.", "The limit of the account is reached. Try again later."),
        "empty" => t("Účet nenabízí žádný vhodný model.", "The account offers no suitable model."),
        "timeout" => t("Trvalo to příliš dlouho.", "It took too long."),
        "network" => t("Služba není dostupná. Zkontroluj připojení.", "The service is unavailable. Check your connection."),
        other => return format!("{} ({other})", t("Služba odmítla požadavek.", "The service refused the request.")),
    }
    .into()
}
#[cfg(test)]
pub fn demo(id: &str) {
    let account = Account { key: "test".into(), name: "you@example.com".into(), models: vec!["model-large".into(), "model-small".into()], ..Default::default() };
    with(|b| b.store.insert(id.into(), account));
}

#[test]
fn windows_encrypts_the_keys() {
    let sealed = protect(b"secret key", true).unwrap();
    assert!(!sealed.windows(6).any(|w| w == b"secret"));
    assert_eq!(protect(&sealed, false).unwrap(), b"secret key");
    assert!(protect(b"broken", false).is_none());
}
#[test]
fn signing_out_keeps_only_the_registration() {
    let account = Account { key: "k".into(), refresh: "r".into(), identity: "i".into(), client: "c".into(), host: "h".into(), ..Default::default() };
    put("signout-test", account);
    forget("signout-test");
    assert!(get("signout-test").is_none());
    let kept = with(|b| b.store["signout-test"].clone());
    assert!(kept == Account { client: "c".into(), host: "h".into(), ..Default::default() });
}
#[test]
fn a_cancelled_sign_in_ends_its_helper() {
    let ctx = Context::default();
    let mut form = Form::default();
    form.start(find("openrouter").unwrap(), false, &ctx);
    let task = form.task.take().unwrap();
    let Ok(Step::Open(url)) = task.steps.recv_timeout(Duration::from_secs(20)) else { panic!() };
    assert!(url.starts_with("https://openrouter.ai/auth?"));
    task.running.lock().unwrap().child.as_mut().unwrap().kill().unwrap();
    let Ok(Step::Done(Err(_))) = task.steps.recv_timeout(Duration::from_secs(20)) else { panic!() };
}
#[test]
fn a_cancel_before_the_helper_starts_counts() {
    let running = Running::default();
    drop(Task { steps: mpsc::channel().1, running: running.clone() });
    let input = json!({"do":"login","service":"openrouter"});
    assert_eq!(node(input, &running, |_| panic!("opened a page")).err().as_deref(), Some("denied"));
}
#[test]
fn a_token_is_renewed_once_and_never_after_signing_out() {
    let old = |id: &str| put(id, Account { key: "a".into(), refresh: "r1".into(), expires: 1, ..Default::default() });
    let new = || Account { key: "b".into(), refresh: "r2".into(), expires: u64::MAX, ..Default::default() };
    old("renew-test");
    let count = std::sync::atomic::AtomicU32::new(0);
    std::thread::scope(|s| {
        for _ in 0..2 {
            s.spawn(|| {
                let account = renew("renew-test", |_| {
                    count.fetch_add(1, SeqCst);
                    std::thread::sleep(Duration::from_millis(50));
                    Ok(Line { account: Some(new()), ..Default::default() })
                });
                assert_eq!(account.unwrap().key, "b");
            });
        }
    });
    assert_eq!(count.load(SeqCst), 1);
    old("renew-test");
    let late = renew("renew-test", |_| {
        forget("renew-test");
        Ok(Line { account: Some(new()), ..Default::default() })
    });
    assert!(late.is_err() && get("renew-test").is_none());
}
#[test]
fn unreadable_accounts_are_never_overwritten() {
    use std::os::windows::fs::OpenOptionsExt;
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join(format!("{FILE}.json"));
    let account = |key: &str| Account { key: key.into(), ..Default::default() };
    let add = |id: &str| {
        let mut book = Book::open(dir.path().into());
        book.store.insert(id.into(), account(id));
        book.save();
        book
    };
    let saved = || Book::load(dir.path()).ok().map(|s| s.len());
    // A missing file is an empty one.
    add("first");
    assert_eq!(saved(), Some(1));
    // Another program holds the file for a moment.
    let before = fs::read(&file).unwrap();
    let lock = fs::OpenOptions::new().read(true).share_mode(0).open(&file).unwrap();
    let mut book = add("second");
    assert!(book.unread.is_some() && book.store.contains_key("second"));
    drop(lock);
    assert_eq!(fs::read(&file).unwrap(), before);
    // The next save has both accounts.
    book.save();
    assert_eq!(saved(), Some(2));
    // Damaged content is put aside.
    fs::write(&file, "broken").unwrap();
    add("third");
    assert_eq!(saved(), Some(1));
    assert_eq!(fs::read(dir.path().join(format!("{FILE}.damaged.json"))).unwrap(), b"broken");
}
