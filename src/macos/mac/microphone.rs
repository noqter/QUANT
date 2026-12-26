//! QUANT Microphone: a microphone that every other app can choose, without a driver.
//!
//! macOS can tap what a process plays, keep it out of the speakers and show it to all
//! apps as an input device. The tap takes everything of that process, so the microphone
//! runs in one of its own: `QUANT --microphone`, which plays what arrives at its input.
//! It ends with QUANT, also after a crash, and takes the device with it.
use super::{
    audio::{self, Stream},
    c, take,
};
use crate::engine::{Result, err};
use std::{
    collections::VecDeque,
    ffi::{c_char, c_int},
    fs::File,
    io::{BufRead, BufReader, ErrorKind, Read, Write},
    os::fd::{AsFd, AsRawFd},
    process::{Child, Command, Stdio},
    ptr::null_mut,
    sync::{
        Mutex, MutexGuard,
        atomic::{AtomicU32, AtomicU64, Ordering::SeqCst},
    },
};

/// Devices with this prefix stay out of the lists of QUANT, so it never listens to itself.
pub const UID: &str = "cz.breakthepattern.quant.audio.microphone";
pub const NAME: &str = "QUANT Microphone";
pub const ARGUMENT: &str = "--microphone";

unsafe extern "C" {
    fn qm_microphone_open(uid: *const c_char, name: *const c_char, error: *mut *mut c_char) -> bool;
    fn qm_microphone_close(uid: *const c_char);
}

// ---- In QUANT ----

static HELPER: Mutex<Option<Child>> = Mutex::new(None);
/// Process of the microphone, 0 while there is none.
static PID: AtomicU32 = AtomicU32::new(0);
static TURN: AtomicU64 = AtomicU64::new(0);

pub fn pid() -> u32 {
    PID.load(SeqCst)
}
/// Shows the microphone to other apps. It stays until QUANT ends.
pub fn open() -> Result<()> {
    ready().map(drop)
}
fn ready() -> Result<MutexGuard<'static, Option<Child>>> {
    let mut helper = HELPER.lock().unwrap_or_else(|e| e.into_inner());
    if helper.as_mut().is_some_and(|h| matches!(h.try_wait(), Ok(None))) {
        return Ok(helper);
    }
    PID.store(0, SeqCst);
    let mut child = Command::new(std::env::current_exe().map_err(err)?)
        .arg(ARGUMENT)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .map_err(err)?;
    let mut answer = String::new();
    let _ = BufReader::new(child.stdout.take().unwrap()).read_line(&mut answer);
    if answer.trim() != "ok" {
        let _ = child.kill();
        let _ = child.wait();
        return Err(format!("{NAME}: {}", answer.trim()));
    }
    PID.store(child.id(), SeqCst);
    *helper = Some(child);
    drop(helper);
    audio::replayed();
    Ok(HELPER.lock().unwrap_or_else(|e| e.into_inner()))
}
/// One tool speaks at a time. The next one takes the microphone over.
pub struct Speaker(u64);
impl Speaker {
    pub fn new() -> Result<Self> {
        open()?;
        Ok(Self(TURN.fetch_add(1, SeqCst) + 1))
    }
    /// Stereo frames at 48 kHz. Does not wait until they are played.
    pub fn speak(&self, stereo: &[f32]) -> Result<()> {
        let mut helper = ready()?;
        if TURN.load(SeqCst) != self.0 {
            return Err(format!("{NAME} · another tool"));
        }
        let bytes: Vec<u8> = stereo.iter().flat_map(|v| v.to_ne_bytes()).collect();
        let input = helper.as_mut().and_then(|h| h.stdin.as_mut()).ok_or(NAME)?;
        input.write_all(&bytes).map_err(err)
    }
}

// ---- The process of the microphone ----

/// `QUANT --microphone`. Returns when QUANT closes the pipe.
pub fn serve() -> i32 {
    let (uid, mut error) = (c(UID), null_mut());
    if !unsafe { qm_microphone_open(uid.as_ptr(), c(NAME).as_ptr(), &mut error) } {
        println!("{}", take(error).unwrap_or_default());
        return 1;
    }
    println!("ok");
    if let Ok(input) = std::io::stdin().as_fd().try_clone_to_owned() {
        play(File::from(input));
    }
    unsafe { qm_microphone_close(uid.as_ptr()) };
    0
}
/// Whether something arrives within the time.
fn arrives(input: &impl AsRawFd, ms: c_int) -> bool {
    let mut wait = libc::pollfd { fd: input.as_raw_fd(), events: libc::POLLIN, revents: 0 };
    unsafe { libc::poll(&mut wait, 1, ms) != 0 }
}
fn play(mut input: impl Read + AsRawFd) {
    const FRAME: usize = 8;
    /// Samples in 1 ms.
    const MS: usize = 96;
    let mut out: Option<Stream> = None;
    let mut queue = VecDeque::new();
    let (mut bytes, mut kept, mut late) = ([0u8; 16384], 0, false);
    loop {
        // The speakers may sleep while nobody speaks.
        if !arrives(&input, 2000) {
            out = None;
            queue.clear();
            continue;
        }
        let n = match input.read(&mut bytes[kept..]) {
            Ok(0) => return,
            Ok(n) => kept + n,
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(_) => return,
        };
        let whole = n / FRAME * FRAME;
        queue.extend(bytes[..whole].chunks_exact(4).map(|b| f32::from_ne_bytes(b.try_into().unwrap())));
        bytes.copy_within(whole..n, 0);
        kept = n - whole;
        // The output only gives the clock, the tap keeps it silent. A lost one is replaced.
        if out.is_none() {
            out = Stream::output("").ok();
            late = true;
        }
        let Some(stream) = &mut out else { continue };
        // What came while the output started would delay the voice for good.
        if late {
            queue.clear();
            late = arrives(&input, 0);
            continue;
        }
        let waiting = stream.queued() as usize * MS;
        // 30 ms at the start cover small gaps of the sender. The two clocks differ a little,
        // so once in a while there is too much and a piece is left out.
        if waiting == 0 && queue.len() < 30 * MS {
            continue;
        }
        if waiting + queue.len() > 90 * MS {
            queue.clear();
        }
        loop {
            match stream.write(queue.make_contiguous()) {
                Ok(0) => break,
                Ok(n) => drop(queue.drain(..n * 2)),
                Err(_) => {
                    out = None;
                    break;
                }
            }
        }
    }
}
