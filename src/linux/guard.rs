//! Puts the display back when QUANT stops, also after a crash or a kill.
//!
//! Some display changes outlive the program that made them. Before such a
//! change a small copy of QUANT is told how to undo it. The copy waits on a
//! pipe that the kernel closes together with QUANT, whatever ended it, and then
//! runs the steps. They are also kept in a journal, so the next start finishes
//! what a power cut or a closed session left behind.
use quant::engine::{Result, err};
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File},
    io::{BufRead, BufReader, Write},
    os::{fd::AsRawFd, unix::process::CommandExt},
    path::{Path, PathBuf},
    process::{Child, ChildStdin, ChildStdout, Command, Stdio},
    sync::Mutex,
    thread,
    time::{Duration, Instant},
};

pub const ARGUMENT: &str = "--display-guard";

/// One way to put something back. A step must be safe to run twice and must
/// leave alone what somebody else changed in the meantime.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub enum Step {
    /// A program with its arguments, started without a shell.
    Run(Vec<String>),
    /// A monitor that Virtual Display added.
    Display(super::extra_display::Ours),
    /// The gamma ramp of a monitor on X11 or GNOME.
    Ramp(super::ramps::Undo),
    /// The saturation that an X11 driver applies.
    Vibrance(super::colour_x11::Undo),
    /// Hyprland's screen shader.
    Shader(super::vibrance::Undo),
    /// A new picture on Hyprland, which ends the gamma ramps with it.
    Redraw,
    /// The colour profile that KWin uses for a monitor.
    Profile(super::colour_kde::Undo),
}
impl Step {
    fn run(&self) -> Result<()> {
        match self {
            Self::Run(argv) => run(argv),
            Self::Display(ours) => ours.remove(),
            Self::Ramp(undo) => undo.run(),
            Self::Vibrance(undo) => undo.run(),
            Self::Shader(undo) => undo.run(),
            Self::Redraw => super::vibrance::redraw(),
            Self::Profile(undo) => undo.run(),
        }
    }
}

/// Runs a program for at most ten seconds.
fn run(argv: &[String]) -> Result<()> {
    let (program, args) = argv.split_first().ok_or("command")?;
    let mut child = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("{program}: {e}"))?;
    let start = Instant::now();
    loop {
        if let Some(status) = child.try_wait().map_err(err)? {
            return if status.success() {
                Ok(())
            } else {
                Err(format!("{program}: {status}"))
            };
        }
        if start.elapsed() > Duration::from_secs(10) {
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!("{program}: timeout"));
        }
        thread::sleep(Duration::from_millis(10));
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct Entry {
    key: String,
    steps: Vec<Step>,
    /// The desktop saves this change, so it also outlives the session.
    lasting: bool,
}
#[derive(Serialize, Deserialize)]
enum Order {
    /// Remember how to undo a change that is about to be made.
    Arm(Entry),
    /// Undo it now and forget it.
    Undo(String),
}
#[derive(Default, Serialize, Deserialize)]
struct Journal {
    session: String,
    entries: Vec<Entry>,
}

fn state_dir() -> PathBuf {
    std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/state")))
        .unwrap_or_else(|| PathBuf::from(".local/state"))
        .join("QUANT")
}
/// Changes that are not lasting are gone when any of these differs.
fn session() -> String {
    let boot = fs::read_to_string("/proc/sys/kernel/random/boot_id").unwrap_or_default();
    let mut id = boot.trim().to_owned();
    for name in [
        "HYPRLAND_INSTANCE_SIGNATURE",
        "SWAYSOCK",
        "WAYLAND_DISPLAY",
        "DISPLAY",
    ] {
        id.push('|');
        id.push_str(&std::env::var(name).unwrap_or_default());
    }
    id
}

/// The journal of one running guard, locked for as long as it lives.
struct Book {
    file: File,
    path: PathBuf,
    journal: Journal,
}
impl Book {
    fn open(path: PathBuf) -> Result<Option<Self>> {
        let file = File::options()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&path)
            .map_err(err)?;
        // SAFETY: the descriptor belongs to `file`.
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            return Ok(None);
        }
        let text = fs::read_to_string(&path).unwrap_or_default();
        Ok(Some(Self {
            file,
            path,
            journal: serde_json::from_str(&text).unwrap_or_default(),
        }))
    }
    fn save(&mut self) -> Result<()> {
        use std::os::unix::fs::FileExt;
        // Written in place, because replacing the file would lose the lock.
        // The spaces keep a shorter text valid until the length is cut.
        let mut text = serde_json::to_vec(&self.journal).map_err(err)?;
        let length = text.len() as u64;
        let old = self.file.metadata().map_err(err)?.len();
        text.resize(old.max(length) as usize, b' ');
        self.file.write_all_at(&text, 0).map_err(err)?;
        self.file.set_len(length).map_err(err)?;
        self.file.sync_data().map_err(err)
    }
    fn arm(&mut self, entry: Entry) -> Result<()> {
        self.journal.entries.retain(|e| e.key != entry.key);
        self.journal.entries.push(entry);
        self.save()
    }
    /// Runs the steps, newest change first. What fails stays in the journal.
    fn undo(&mut self, wanted: impl Fn(&Entry) -> bool) -> Result<()> {
        let mut result = Ok(());
        for i in (0..self.journal.entries.len()).rev() {
            let entry = &self.journal.entries[i];
            if !wanted(entry) {
                continue;
            }
            let mut failed = false;
            for step in &entry.steps {
                if let Err(e) = step.run() {
                    failed = true;
                    result = Err(e);
                }
            }
            if !failed {
                self.journal.entries.remove(i);
                let _ = self.save();
            }
        }
        result
    }
    /// Changes that ended with their session need no second try.
    fn close(mut self) {
        self.journal.entries.retain(|e| e.lasting);
        if self.journal.entries.is_empty() {
            let _ = fs::remove_file(&self.path);
        } else {
            let _ = self.save();
        }
    }
}

/// Finishes what guards that are no longer running left behind.
fn finish_old(dir: &Path, session: &str) {
    for path in fs::read_dir(dir).into_iter().flatten().flatten() {
        let name = path.file_name();
        let name = name.to_string_lossy();
        if !name.starts_with("display-") || !name.ends_with(".json") {
            continue;
        }
        if let Ok(Some(mut book)) = Book::open(path.path()) {
            let same = book.journal.session == session;
            let _ = book.undo(|e| same || e.lasting);
            book.close();
        }
    }
}

fn serve(input: impl BufRead, mut output: impl Write, dir: &Path, name: &str) -> Result<()> {
    fs::create_dir_all(dir).map_err(err)?;
    let session = session();
    finish_old(dir, &session);
    let mut book = Book::open(dir.join(name))?.ok_or("journal")?;
    book.journal.session = session;
    for line in input.lines().map_while(|l| l.ok()) {
        let result = match serde_json::from_str(&line) {
            Ok(Order::Arm(entry)) => book.arm(entry),
            Ok(Order::Undo(key)) => book.undo(|e| e.key == key),
            Err(e) => Err(err(e)),
        };
        let answer = serde_json::to_string(&result.err()).map_err(err)?;
        // QUANT may be gone already; the end of the input follows then.
        let _ = writeln!(output, "{answer}").and_then(|_| output.flush());
    }
    // QUANT ended.
    let result = book.undo(|_| true);
    book.close();
    result
}

/// `--display-guard`, started by QUANT itself.
pub fn worker() -> i32 {
    // Only the end of the input stops the guard, so the steps always run.
    // SAFETY: ignoring signals has no preconditions.
    unsafe {
        for s in [libc::SIGINT, libc::SIGTERM, libc::SIGHUP, libc::SIGPIPE] {
            libc::signal(s, libc::SIG_IGN);
        }
    }
    let name = format!("display-{}.json", std::process::id());
    let stdin = std::io::stdin().lock();
    serve(stdin, std::io::stdout(), &state_dir(), &name).is_err() as i32
}

struct Guard {
    child: Child,
    input: Option<ChildStdin>,
    output: BufReader<ChildStdout>,
}
impl Guard {
    fn start() -> Result<Self> {
        #[cfg(not(test))]
        let program = std::env::current_exe().map_err(err)?;
        // The test program cannot be its own guard.
        #[cfg(test)]
        let program = PathBuf::from(std::env::var_os("QUANT_GUARD").ok_or("QUANT_GUARD")?);
        let mut command = Command::new(program);
        command
            .arg(ARGUMENT)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        // A session of its own keeps Ctrl+C and a closed terminal away.
        // SAFETY: setsid is async-signal-safe.
        unsafe {
            command.pre_exec(|| {
                libc::setsid();
                libc::signal(libc::SIGPIPE, libc::SIG_IGN);
                Ok(())
            })
        };
        let mut child = command.spawn().map_err(err)?;
        let input = child.stdin.take();
        let output = BufReader::new(child.stdout.take().unwrap());
        Ok(Self {
            child,
            input,
            output,
        })
    }
    fn ask(&mut self, order: &Order) -> Result<Result<()>> {
        let line = serde_json::to_string(order).map_err(err)?;
        writeln!(self.input.as_mut().ok_or("guard")?, "{line}").map_err(err)?;
        let mut answer = String::new();
        self.output.read_line(&mut answer).map_err(err)?;
        let problem: Option<String> = serde_json::from_str(&answer).map_err(err)?;
        Ok(problem.map_or(Ok(()), Err))
    }
}
impl Drop for Guard {
    fn drop(&mut self) {
        self.input = None;
        let _ = self.child.wait();
    }
}

struct Shared {
    guard: Option<Guard>,
    armed: Vec<Entry>,
}
static SHARED: Mutex<Shared> = Mutex::new(Shared {
    guard: None,
    armed: Vec::new(),
});
impl Shared {
    fn ask(&mut self, order: Order) -> Result<()> {
        if let Some(guard) = &mut self.guard
            && let Ok(answer) = guard.ask(&order)
        {
            return answer;
        }
        // First use, or somebody killed the guard: its own journal is finished
        // by the new one, so only the order at hand is sent again.
        self.guard = None;
        let mut guard = Guard::start()?;
        let answer = guard.ask(&order)?;
        self.guard = Some(guard);
        answer
    }
}

/// Call before a change that would outlive QUANT, and make the change only
/// after `Ok`. The same key replaces the earlier steps. `lasting` marks a
/// change that the desktop saves in its own settings.
pub fn arm(key: &str, steps: Vec<Step>, lasting: bool) -> Result<()> {
    change(key, steps, lasting, || ())
}
/// Like `arm`, and makes the change itself, so that `finish` in another thread
/// cannot come between the two and leave the change behind.
pub fn change<T>(
    key: &str,
    steps: Vec<Step>,
    lasting: bool,
    make: impl FnOnce() -> T,
) -> Result<T> {
    let entry = Entry {
        key: key.to_owned(),
        steps,
        lasting,
    };
    let mut shared = SHARED.lock().unwrap();
    shared.armed.retain(|e| e.key != key);
    shared.armed.push(entry.clone());
    shared.ask(Order::Arm(entry))?;
    Ok(make())
}
/// Makes another change that the armed steps for this key also undo.
pub fn again<T>(key: &str, make: impl FnOnce() -> T) -> Result<T> {
    let shared = SHARED.lock().unwrap();
    if !shared.armed.iter().any(|e| e.key == key) {
        return Err("guard".into());
    }
    Ok(make())
}
/// Runs the steps for one key now. Nothing happens when it is not armed.
pub fn undo(key: &str) -> Result<()> {
    let mut shared = SHARED.lock().unwrap();
    if !shared.armed.iter().any(|e| e.key == key) {
        return Ok(());
    }
    shared.ask(Order::Undo(key.to_owned()))?;
    shared.armed.retain(|e| e.key != key);
    Ok(())
}
/// Undoes everything and waits for it. The end of the process does the same
/// without waiting.
pub fn finish() {
    let mut shared = SHARED.lock().unwrap();
    shared.armed.clear();
    shared.guard = None;
}
/// At start, before any new change: undo what an earlier run could not.
pub fn recover() {
    if !cfg!(test) {
        finish_old(&state_dir(), &session());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn touch(path: &Path) -> Step {
        Step::Run(vec!["touch".into(), path.to_string_lossy().into_owned()])
    }
    fn arm(key: &str, step: Step, lasting: bool) -> String {
        let order = Order::Arm(Entry {
            key: key.into(),
            steps: vec![step],
            lasting,
        });
        serde_json::to_string(&order).unwrap() + "\n"
    }

    #[test]
    fn undoes_everything_when_the_app_disappears() {
        let dir = tempfile::tempdir().unwrap();
        let [a, b] = ["a", "b"].map(|n| dir.path().join(n));
        let input = arm("a", touch(&a), false) + &arm("b", touch(&b), true);
        let mut out = Vec::new();
        serve(input.as_bytes(), &mut out, dir.path(), "display-1.json").unwrap();
        assert_eq!(out, b"null\nnull\n");
        assert!(a.exists() && b.exists());
        assert!(!dir.path().join("display-1.json").exists());
    }

    #[test]
    fn a_newer_step_replaces_the_older_one() {
        let dir = tempfile::tempdir().unwrap();
        let [a, b] = ["a", "b"].map(|n| dir.path().join(n));
        let undo = serde_json::to_string(&Order::Undo("x".into())).unwrap() + "\n";
        let input = arm("x", touch(&a), false) + &arm("x", touch(&b), false) + &undo;
        serve(input.as_bytes(), Vec::new(), dir.path(), "display-1.json").unwrap();
        assert!(!a.exists() && b.exists());
    }

    #[test]
    fn a_failed_lasting_step_is_tried_again_at_the_next_start() {
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join("later");
        let target = folder.join("done");
        let gone = dir.path().join("missing/never");
        let input = arm("lasting", touch(&target), true) + &arm("other", touch(&gone), false);
        assert!(serve(input.as_bytes(), Vec::new(), dir.path(), "display-1.json").is_err());
        let journal = dir.path().join("display-1.json");
        let text = fs::read_to_string(&journal).unwrap();
        assert!(
            text.contains("lasting") && !text.contains("never"),
            "{text}"
        );
        fs::create_dir(folder).unwrap();
        finish_old(dir.path(), "another session");
        assert!(target.exists());
        assert!(!journal.exists());
    }

    #[test]
    fn a_running_guard_keeps_its_journal() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("a");
        let path = dir.path().join("display-1.json");
        let mut book = Book::open(path.clone()).unwrap().unwrap();
        book.arm(Entry {
            key: "a".into(),
            steps: vec![touch(&target)],
            lasting: true,
        })
        .unwrap();
        finish_old(dir.path(), "");
        assert!(!target.exists() && path.exists());
        drop(book);
        // A program started by another test may hold a copy of the lock until
        // it runs.
        for _ in 0..100 {
            finish_old(dir.path(), "");
            if !path.exists() {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(target.exists() && !path.exists());
    }
}
