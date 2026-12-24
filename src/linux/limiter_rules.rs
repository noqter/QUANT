//! nftables rules of the Limiter's root helper, and their removal.
//!
//! Downloads are policed in an inet input hook. Uploads are policed on the
//! egress hook of the network interfaces: a drop there tells TCP to slow down
//! and looks like ordinary loss to UDP, while a drop in an output hook makes
//! `send` fail with EPERM, which ends calls and QUIC connections. Kernels
//! before 5.16 and old nft versions lack that hook and get the output one.
use super::ARGUMENT;
use quant::engine::{Result, err};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::Write,
    os::{fd::RawFd, unix::fs::MetadataExt},
    process::{Command, Stdio},
    thread,
    time::Duration,
};

/// Protocol number and local port.
pub type Ports = BTreeSet<(u8, u16)>;
/// Name and index: a cable adapter plugged in again is a new interface.
type Links = BTreeSet<(String, u32)>;
/// Bytes per second for download and upload, 0 being unlimited.
pub type Rates = [u64; 2];

const PREFIX: &str = "quant_limiter_";
const DOWN: usize = 0;
const UP: usize = 1;
const CHAINS: [&str; 2] = ["down", "up"];

// ---------------------------------------------------------------------------
// Rule text

fn create(at: &str, chains: &[usize]) -> String {
    let mut text = format!(
        "add table {at}\n\
         add set {at} ports {{ type inet_proto . inet_service; }}\n"
    );
    for name in chains.iter().map(|c| CHAINS[*c]) {
        text += &format!("add counter {at} {name}_seen\nadd counter {at} {name}_dropped\n");
    }
    text
}
fn hook(at: &str, dir: usize) -> String {
    let point = ["input", "output"][dir];
    format!(
        "add chain {at} {} {{ type filter hook {point} priority 0; policy accept; }}\n",
        CHAINS[dir]
    )
}
fn rules(at: &str, dir: usize, rate: u64) -> String {
    let name = CHAINS[dir];
    // Egress hooks are never put on the loopback interface.
    let real = match (at.starts_with("inet"), dir) {
        (false, _) => "",
        (_, DOWN) => "iif != \"lo\" ",
        _ => "oif != \"lo\" ",
    };
    let port = ["dport", "sport"][dir];
    let app = format!("add rule {at} {name} {real}meta l4proto . th {port} @ports");
    let mut text = format!("flush chain {at} {name}\n");
    if dir == UP {
        // Bare acknowledgements. Dropping those would slow downloads down.
        text += &format!("add rule {at} {name} meta l4proto tcp meta length <= 128 return\n");
    }
    text += &format!("{app} counter name {name}_seen\n");
    if rate > 0 {
        // One packet can be 64 KB before the card splits it. The kernel adds
        // a second of traffic to this, so an idle app starts with a burst.
        let burst = (rate / 10).max(70_000);
        text += &format!(
            "{app} limit rate over {rate} bytes/second burst {burst} bytes counter name {name}_dropped drop\n"
        );
    }
    text
}
fn port_update(at: &str, ports: &Ports) -> String {
    let mut text = format!("flush set {at} ports\n");
    if !ports.is_empty() {
        let list: Vec<_> = ports.iter().map(|(l4, p)| format!("{l4} . {p}")).collect();
        text += &format!("add element {at} ports {{ {} }}\n", list.join(", "));
    }
    text
}
fn attach(at: &str, links: &Links) -> String {
    let names: Vec<_> = links.iter().map(|l| format!("\"{}\"", l.0)).collect();
    format!(
        "add chain {at} out {{ type filter hook egress devices = {{ {} }} priority 0; policy accept; }}\n\
         add rule {at} out jump up\n",
        names.join(", ")
    )
}

// ---------------------------------------------------------------------------
// Interfaces

/// The kernel allows almost any byte in a name; nft reads some as syntax.
fn plain(name: &str) -> bool {
    (1..16).contains(&name.len())
        && name != "lo"
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-@+".contains(&b))
}
/// Drops every interface whose packets cross another one of the list as well,
/// so that nothing counts twice: ports of a bridge, and VLANs above a card.
fn outermost(
    all: BTreeSet<String>,
    master: impl Fn(&str) -> Option<String>,
    lower: impl Fn(&str) -> Vec<String>,
) -> BTreeSet<String> {
    let port = |n: &str| master(n).is_some_and(|m| all.contains(&m));
    let above = |name: &str| {
        let mut queue = vec![name.to_owned()];
        // Interfaces nest a few levels at most.
        for _ in 0..64 {
            let Some(n) = queue.pop() else { break };
            for l in lower(&n) {
                if all.contains(&l) && !port(&l) {
                    return true;
                }
                queue.push(l);
            }
        }
        false
    };
    all.iter()
        .filter(|n| !port(n) && !above(n))
        .cloned()
        .collect()
}
fn links() -> Option<Links> {
    let dir = |n: &str| format!("/sys/class/net/{n}");
    let all = if_addrs::get_if_addrs()
        .ok()?
        .into_iter()
        .filter(|i| !i.is_loopback())
        // An address label such as eth0:1 stands in for the name.
        .filter_map(|i| i.name.split(':').next().map(str::to_owned))
        .filter(|n| plain(n))
        .collect();
    let found = outermost(
        all,
        |n| {
            let link = fs::read_link(dir(n) + "/master").ok()?;
            Some(link.file_name()?.to_str()?.to_owned())
        },
        |n| {
            fs::read_dir(dir(n))
                .into_iter()
                .flatten()
                .flatten()
                .filter_map(|e| Some(e.file_name().to_str()?.strip_prefix("lower_")?.to_owned()))
                .collect()
        },
    );
    let index = |n: &str| {
        let text = fs::read_to_string(dir(n) + "/ifindex").ok()?;
        text.trim().parse().ok()
    };
    Some(
        found
            .into_iter()
            .filter_map(|n| index(&n).map(|i| (n, i)))
            .collect(),
    )
}

// ---------------------------------------------------------------------------
// nft

fn nft(script: &str) -> Result<()> {
    let mut child = Command::new("nft")
        .args(["-f", "-"])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("nft: {e}"))?;
    let sent = child.stdin.take().unwrap().write_all(script.as_bytes());
    let out = child.wait_with_output().map_err(err)?;
    if out.status.success() {
        sent.map_err(err)
    } else {
        let text = String::from_utf8_lossy(&out.stderr);
        Err(format!("nft: {}", text.lines().next().unwrap_or_default()))
    }
}
fn list(what: &[&str]) -> Option<Vec<serde_json::Value>> {
    let out = Command::new("nft")
        .args(["-j", "list"])
        .args(what)
        .stderr(Stdio::null())
        .output()
        .ok()?;
    let mut v: serde_json::Value = serde_json::from_slice(&out.stdout).ok()?;
    match v["nftables"].take() {
        serde_json::Value::Array(a) if out.status.success() => Some(a),
        _ => None,
    }
}
/// Family and process id of each Limiter table.
fn tables(list: &[serde_json::Value]) -> Vec<(&'static str, u32)> {
    list.iter()
        .filter_map(|t| {
            let family = t["table"]["family"].as_str()?;
            let family = ["inet", "netdev"].into_iter().find(|f| *f == family)?;
            let pid = t["table"]["name"].as_str()?.strip_prefix(PREFIX)?;
            Some((family, pid.parse().ok()?))
        })
        .collect()
}
fn delete(family: &str, pid: u32) {
    let _ = nft(&format!("delete table {family} {PREFIX}{pid}\n"));
}
/// Whether no table of that helper is left.
fn clean(pid: u32) -> bool {
    for wait in [0, 50, 200, 1000] {
        thread::sleep(Duration::from_millis(wait));
        let Some(found) = list(&["tables"]) else {
            continue;
        };
        let mut left = tables(&found);
        left.retain(|t| t.1 == pid);
        if left.is_empty() {
            return true;
        }
        for (family, pid) in left {
            delete(family, pid);
        }
    }
    false
}
fn helper_running(pid: u32) -> bool {
    let proc = format!("/proc/{pid}");
    fs::metadata(&proc).is_ok_and(|m| m.uid() == 0)
        && fs::read(proc + "/cmdline")
            .is_ok_and(|c| c.split(|b| *b == 0).nth(1) == Some(ARGUMENT.as_bytes()))
}
/// Removes what a helper left behind that was killed together with its guard.
fn sweep() {
    let own = std::process::id();
    for (family, pid) in tables(&list(&["tables"]).unwrap_or_default()) {
        if pid == own || !helper_running(pid) {
            delete(family, pid);
        }
    }
}

// ---------------------------------------------------------------------------
// Guard

/// Child process that removes the tables once the helper is gone, however
/// that came about.
struct Guard {
    pid: i32,
    alive: RawFd,
}
impl Guard {
    /// Call while the process has a single thread.
    fn start() -> Result<Self> {
        let helper = std::process::id();
        let mut ends = [0; 2];
        // SAFETY: the array holds two descriptors; the child only returns
        // through _exit and may allocate, as there is no other thread.
        unsafe {
            if libc::pipe2(ends.as_mut_ptr(), libc::O_CLOEXEC) != 0 {
                return Err(err(std::io::Error::last_os_error()));
            }
            let [wait, alive] = ends;
            // A running nft keeps this end open too, so that the guard never
            // cleans up before a last command of the helper has finished.
            libc::fcntl(alive, libc::F_SETFD, 0);
            match libc::fork() {
                -1 => Err(err(std::io::Error::last_os_error())),
                0 => {
                    libc::close(alive);
                    let clean = std::panic::catch_unwind(|| Self::watch(wait, helper));
                    libc::_exit(i32::from(!clean.unwrap_or(false)))
                }
                pid => {
                    libc::close(wait);
                    Ok(Self { pid, alive })
                }
            }
        }
    }
    /// Signals are ignored already. Other descriptors stay open: one of them
    /// keeps an AppImage mounted, which this code runs from.
    unsafe fn watch(wait: RawFd, helper: u32) -> bool {
        // SAFETY: plain calls on descriptors this process owns.
        unsafe {
            libc::setsid();
            // QUANT reads the helper's output until every copy is closed.
            let null = libc::open(c"/dev/null".as_ptr(), libc::O_RDWR | libc::O_CLOEXEC);
            for fd in 0..3 {
                libc::dup2(null, fd);
            }
            let mut byte = 0u8;
            while libc::read(wait, (&raw mut byte).cast(), 1) < 0
                && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted
            {
            }
        }
        clean(helper)
    }
}
impl Drop for Guard {
    fn drop(&mut self) {
        let mut status = 1;
        // SAFETY: the descriptor and the child belong to this value.
        unsafe {
            libc::close(self.alive);
            while libc::waitpid(self.pid, &mut status, 0) < 0
                && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted
            {
            }
        }
        if status != 0 {
            clean(std::process::id());
        }
    }
}

// ---------------------------------------------------------------------------

/// The rules of this process; dropping them removes everything.
pub struct Rules {
    inet: String,
    netdev: String,
    rates: Rates,
    ports: Ports,
    /// Interfaces with the egress hook, or None with the output hook.
    links: Option<Links>,
    failures: u8,
    _guard: Guard,
}
impl Rules {
    pub fn start(rates: Rates, ports: Ports) -> Result<Self> {
        sweep();
        let table = format!("{PREFIX}{}", std::process::id());
        let mut r = Self {
            inet: format!("inet {table}"),
            netdev: format!("netdev {table}"),
            rates,
            ports,
            links: Some(Links::new()),
            failures: 0,
            _guard: Guard::start()?,
        };
        nft(&(create(&r.inet, &[DOWN])
            + &hook(&r.inet, DOWN)
            + &rules(&r.inet, DOWN, rates[DOWN])
            + &port_update(&r.inet, &r.ports)))?;
        let egress = create(&r.netdev, &[UP])
            + &format!("add chain {} up\n", r.netdev)
            + &rules(&r.netdev, UP, rates[UP])
            + &port_update(&r.netdev, &r.ports);
        if nft(&egress).is_err() {
            r.use_output()?;
        }
        // An interface may vanish in between, so a refusal needs repeating.
        while r.failures < 3 && r.follow_links()? {}
        Ok(r)
    }
    fn use_output(&mut self) -> Result<()> {
        self.links = None;
        nft(&(create(&self.inet, &[UP])
            + &hook(&self.inet, UP)
            + &rules(&self.inet, UP, self.rates[UP])))?;
        // Absent when the kernel has no netdev tables at all.
        let _ = nft(&format!("delete table {}\n", self.netdev));
        Ok(())
    }
    fn upload_table(&self) -> &str {
        if self.links.is_some() {
            &self.netdev
        } else {
            &self.inet
        }
    }
    pub fn set_rates(&mut self, rates: Rates) -> Result<()> {
        let mut text = String::new();
        for (dir, at) in [&self.inet, self.upload_table()].into_iter().enumerate() {
            // Writing a rule again would also allow a new burst.
            if rates[dir] != self.rates[dir] {
                text += &rules(at, dir, rates[dir]);
            }
        }
        self.rates = rates;
        if text.is_empty() { Ok(()) } else { nft(&text) }
    }
    pub fn set_ports(&mut self, ports: Ports) -> Result<()> {
        if ports == self.ports {
            return Ok(());
        }
        let mut text = port_update(&self.inet, &ports);
        if self.links.is_some() {
            text += &port_update(&self.netdev, &ports);
        }
        self.ports = ports;
        nft(&text)
    }
    /// Moves the egress hook when interfaces came or went. Returns whether
    /// that failed and is worth another try.
    pub fn follow_links(&mut self) -> Result<bool> {
        let (Some(now), Some(before)) = (links(), &self.links) else {
            return Ok(false);
        };
        if now == *before {
            return Ok(false);
        }
        let old = format!("delete chain {} out\n", self.netdev);
        let new = if now.is_empty() {
            String::new()
        } else {
            attach(&self.netdev, &now)
        };
        let mut done = !before.is_empty() && nft(&format!("{old}{new}")).is_ok();
        if !done {
            // The kernel removes the chain itself along with its last interface.
            let _ = nft(&old);
            done = nft(&new).is_ok();
        }
        if done {
            self.links = Some(now);
            self.failures = 0;
            return Ok(false);
        }
        self.links = Some(Links::new());
        self.failures += 1;
        if self.failures >= 3 {
            self.use_output()?;
        }
        Ok(true)
    }
    /// Bytes that got through in each direction.
    pub fn passed(&self) -> Option<Rates> {
        let mut counts = BTreeMap::new();
        for at in BTreeSet::from([self.inet.as_str(), self.upload_table()]) {
            let (family, table) = at.split_once(' ')?;
            for c in list(&["counters", "table", family, table])? {
                let c = &c["counter"];
                if let (Some(name), Some(n)) = (c["name"].as_str(), c["bytes"].as_u64()) {
                    counts.insert(name.to_owned(), n);
                }
            }
        }
        let passed = |name: &str| {
            let dropped = *counts.get(&format!("{name}_dropped"))?;
            Some(counts.get(&format!("{name}_seen"))?.saturating_sub(dropped))
        };
        Some([passed(CHAINS[DOWN])?, passed(CHAINS[UP])?])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rule_text() {
        let down = rules("inet t", DOWN, 250_000);
        assert!(down.starts_with("flush chain inet t down\n"));
        assert!(down.contains("down iif != \"lo\" meta l4proto . th dport @ports counter"));
        assert!(down.contains("limit rate over 250000 bytes/second burst 70000 bytes"));
        assert!(rules("inet t", UP, 0).contains("up oif != \"lo\" meta l4proto . th sport"));
        let up = rules("netdev t", UP, 12_500_000);
        assert!(up.contains("up meta l4proto . th sport @ports limit"));
        assert!(up.contains("burst 1250000 bytes counter name up_dropped drop"));
        assert!(!rules("netdev t", UP, 0).contains("limit"));
        let set = port_update("inet t", &Ports::from([(6, 443), (17, 5000)]));
        assert!(set.contains("{ 6 . 443, 17 . 5000 }"));
        assert!(!port_update("inet t", &Ports::new()).contains("add element"));
        let links = Links::from([("eth0".into(), 2), ("wg-home".into(), 5)]);
        assert!(attach("netdev t", &links).contains("devices = { \"eth0\", \"wg-home\" }"));
    }

    #[test]
    fn interface_names() {
        for good in ["eth0", "enp3s0.10", "br-1a2b", "wlan0_ap", "veth12@if3"] {
            assert!(plain(good), "{good}");
        }
        for bad in [
            "",
            "lo",
            "a\"b",
            "a}b",
            "a;b",
            "a*",
            "a b",
            "sixteen-letters1",
        ] {
            assert!(!plain(bad), "{bad}");
        }
    }

    #[test]
    fn counts_packets_on_one_interface() {
        // eth0 and tap0 are ports of br0; wlan0 carries wlan0.5, whose VLAN 6
        // sits on an interface without an address.
        let names = [
            "br0",
            "eth0",
            "tap0",
            "wg0",
            "wlan0",
            "wlan0.5",
            "wlan0.6.1",
        ];
        let found = outermost(
            names.map(str::to_owned).into(),
            |n| ["eth0", "tap0"].contains(&n).then(|| "br0".into()),
            |n| match n {
                "br0" => vec!["eth0".into(), "tap0".into()],
                "wlan0.5" | "wlan0.6" => vec!["wlan0".into()],
                "wlan0.6.1" => vec!["wlan0.6".into()],
                _ => vec![],
            },
        );
        assert_eq!(found, ["br0", "wg0", "wlan0"].map(str::to_owned).into());
    }

    #[test]
    fn finds_its_tables_only() {
        let text = r#"[{"metainfo":{"version":"1.0.9"}},
            {"table":{"family":"inet","name":"filter","handle":1}},
            {"table":{"family":"ip","name":"quant_limiter_7","handle":2}},
            {"table":{"family":"inet","name":"quant_limiter_x","handle":3}},
            {"table":{"family":"inet","name":"quant_limiter_12","handle":4}},
            {"table":{"family":"netdev","name":"quant_limiter_12","handle":5}}]"#;
        let list: Vec<_> = serde_json::from_str(text).unwrap();
        assert_eq!(tables(&list), [("inet", 12), ("netdev", 12)]);
        assert!(!helper_running(std::process::id()));
    }
}
