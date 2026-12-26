//! What the limit covers. The packet filter of macOS knows ports, not apps, so the open ports of the
//! chosen app are written down for it several times a second.
use super::*;
use std::{
    collections::BTreeSet,
    sync::atomic::{AtomicBool, Ordering::SeqCst},
    thread::JoinHandle,
};

/// The app people know. Helpers inside a bundle and services of the system count as the app they work for.
pub(super) fn app(pid: u32, exe: &Path) -> String {
    let bundle = |exe: &Path| {
        exe.components()
            .find_map(|c| c.as_os_str().to_str()?.strip_suffix(".app").map(str::to_owned))
    };
    let service = exe.components().any(|c| c.as_os_str().to_string_lossy().ends_with(".xpc"));
    bundle(exe)
        .or_else(|| bundle(&quant::mac::exe(service.then(|| quant::mac::responsible(pid))?)?))
        .unwrap_or_else(|| exe.file_name().unwrap_or_default().to_string_lossy().into_owned())
}
#[derive(Clone)]
pub(super) struct Target {
    pub name: String,
    /// 0 for every process of the app.
    pub pid: u32,
    started: u64,
}
impl Target {
    pub fn app(name: String) -> Self {
        Self { name, pid: 0, started: 0 }
    }
    pub fn process(name: String, pid: u32) -> Option<Self> {
        Some(Self { name, pid, started: tools::started(pid)? })
    }
    pub fn alive(&self) -> bool {
        self.pid == 0 || tools::started(self.pid) == Some(self.started)
    }
    fn pids(&self) -> Vec<u32> {
        if self.pid != 0 {
            return if self.alive() { vec![self.pid] } else { vec![] };
        }
        quant::mac::processes()
            .into_iter()
            .filter(|(pid, exe)| app(*pid, exe) == self.name)
            .map(|(pid, _)| pid)
            .collect()
    }
    fn ports(&self) -> String {
        // shortcut: 1000 ports, the packet filter gets two rules for each. Raise it with a table of ports.
        let ports: BTreeSet<u16> = self.pids().into_iter().flat_map(tools::ports).collect();
        let list: Vec<String> = ports.iter().take(1000).map(u16::to_string).collect();
        list.join(" ")
    }
}

/// Writes the ports while the limit is on and counts what the app received.
pub(super) struct Follower {
    stop: Arc<AtomicBool>,
    threads: Vec<JoinHandle<()>>,
    pub received: Arc<Mutex<Vec<(u64, u64)>>>,
}
impl Follower {
    pub fn start(target: Target, folder: &Path) -> Result<Self> {
        let mut last = target.ports();
        replace(folder, "ports", &last)?;
        let (stop, received) = (Arc::new(AtomicBool::new(false)), Arc::<Mutex<Vec<_>>>::default());
        let (folder, done, who) = (folder.to_owned(), stop.clone(), target.clone());
        let ports = std::thread::spawn(move || {
            while !done.load(SeqCst) {
                let now = who.ports();
                if now != last && replace(&folder, "ports", &now).is_ok() {
                    last = now;
                }
                std::thread::park_timeout(Duration::from_millis(200));
            }
        });
        let (done, out) = (stop.clone(), received.clone());
        let bytes = std::thread::spawn(move || {
            while !done.load(SeqCst) {
                if let Some(totals) = picker::measure() {
                    let list = target.pids().into_iter().filter_map(|p| Some((p as u64, *totals.get(&p)?)));
                    *out.lock().unwrap() = list.collect();
                }
                std::thread::park_timeout(Duration::from_millis(500));
            }
        });
        Ok(Self { stop, threads: vec![ports, bytes], received })
    }
}
impl Drop for Follower {
    // The folder goes next and nothing may write into it then: a folder that stays keeps the limit on.
    fn drop(&mut self) {
        self.stop.store(true, SeqCst);
        for t in self.threads.drain(..) {
            t.thread().unpark();
            let _ = t.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::{TcpListener, UdpSocket};
    #[test]
    fn names_follow_the_app() {
        assert_eq!(app(1, Path::new("/Applications/A.app/Contents/Frameworks/B.app/x")), "A");
        assert_eq!(app(1, Path::new("/usr/sbin/mds")), "mds");
        assert_eq!(app(std::process::id(), Path::new("/a/tool")), "tool");
    }
    #[test]
    fn a_restarted_process_is_another_one() {
        let mut t = Target::process("test".into(), std::process::id()).unwrap();
        assert!(t.alive());
        t.started += 1;
        assert!(!t.alive() && t.pids().is_empty());
    }
    #[test]
    fn ports_are_followed_and_the_folder_can_go() {
        let tcp = TcpListener::bind("127.0.0.1:0").unwrap();
        let folder = tempfile::tempdir().unwrap();
        let file = folder.path().join("ports");
        let has = |port: u16| fs::read_to_string(&file).unwrap().split(' ').any(|p| p == port.to_string());
        let me = Target::process("test".into(), std::process::id()).unwrap();
        let follower = Follower::start(me, folder.path()).unwrap();
        assert!(has(tcp.local_addr().unwrap().port()));
        let udp = UdpSocket::bind("[::]:0").unwrap();
        let port = udp.local_addr().unwrap().port();
        let wait = |want: bool| {
            (0..40).any(|_| {
                std::thread::sleep(Duration::from_millis(50));
                has(port) == want
            })
        };
        assert!(wait(true), "a new connection is added");
        drop(udp);
        assert!(wait(false), "a closed one is removed");
        drop(follower);
        folder.close().unwrap();
    }
}
