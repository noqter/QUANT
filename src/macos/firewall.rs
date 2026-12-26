// A phone reaches QUANT only when the macOS firewall lets it in. Without that the
// phone loads forever, while the same address opens fine on this Mac.
use super::{
    controls, engine,
    layout::{MUTED, tr},
};
use eframe::egui::*;
use quant::mac::tools;
use std::{
    collections::HashMap,
    path::PathBuf,
    process::Command,
    sync::Mutex,
    time::{Duration, Instant},
};

pub const ARGUMENT: &str = "--allow-phone";

/// The program that listens for the phone: Node for most tools, QUANT for Phone transfer.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub enum Listener {
    Bridge,
    Transfer,
}
impl Listener {
    fn path(self) -> PathBuf {
        match self {
            Self::Bridge => engine::tool("node"),
            Self::Transfer => std::env::current_exe().unwrap_or_default(),
        }
    }
}

const FIREWALL: &str = "/usr/libexec/ApplicationFirewall/socketfilterfw";
// Fixed text, the paths arrive as separate arguments.
const ALLOW: &str = "for p in \"$@\"; do /usr/libexec/ApplicationFirewall/socketfilterfw --add \"$p\" && /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp \"$p\" || exit 1; done";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Block {
    No,
    Program,
    Everything,
}
/// What the firewall tool's answers mean for incoming connections. Unknown counts as fine.
fn verdict(state: &str, block_all: &str, program: &str) -> Block {
    let block_all = block_all.to_lowercase();
    if !state.contains("State = 1") && !state.contains("State = 2") {
        Block::No
    } else if state.contains("State = 2")
        || block_all.contains("block all") && !block_all.contains("disabled")
    {
        Block::Everything
    } else if program.to_lowercase().contains("blocked") {
        Block::Program
    } else {
        Block::No
    }
}
fn query(args: &[&std::ffi::OsStr]) -> String {
    Command::new(FIREWALL).args(args).output().map_or_else(
        |_| String::new(),
        |o| String::from_utf8_lossy(&o.stdout).into_owned(),
    )
}
fn blocks(listener: Listener) -> Block {
    // The firewall knows programs by their real file, not by a link to it.
    let program = tools::real(&listener.path());
    let program = std::fs::canonicalize(&program).unwrap_or(program);
    verdict(
        &query(&["--getglobalstate".as_ref()]),
        &query(&["--getblockall".as_ref()]),
        &query(&["--getappblocked".as_ref(), program.as_os_str()]),
    )
}
fn allow_args() -> Vec<String> {
    let mut args = vec!["-c".into(), ALLOW.into(), "sh".into()];
    args.extend(
        [Listener::Bridge, Listener::Transfer]
            .iter()
            .filter_map(|l| std::fs::canonicalize(l.path()).ok())
            .map(|p| p.to_string_lossy().into_owned()),
    );
    args
}
/// Lets phones reach both listeners. One macOS password prompt.
pub fn allow() -> i32 {
    let args = allow_args();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    tools::admin("/bin/sh", &args).is_err() as i32
}

static KNOWN: Mutex<Option<HashMap<Listener, (Instant, Block)>>> = Mutex::new(None);
fn blocked(ctx: &Context, listener: Listener) -> Block {
    if cfg!(test) {
        return Block::No;
    }
    let mut known = KNOWN.lock().unwrap();
    let entry = known.get_or_insert_default().get(&listener).copied();
    match entry {
        Some((at, value)) if at.elapsed() < Duration::from_secs(2) => value,
        _ => {
            // Checked away from the UI thread. The previous answer stays until then.
            let old = entry.map_or(Block::No, |e| e.1);
            known
                .as_mut()
                .unwrap()
                .insert(listener, (Instant::now(), old));
            let ctx = ctx.clone();
            std::thread::spawn(move || {
                let value = blocks(listener);
                KNOWN
                    .lock()
                    .unwrap()
                    .get_or_insert_default()
                    .insert(listener, (Instant::now(), value));
                if value != old {
                    ctx.request_repaint();
                }
            });
            old
        }
    }
}
/// Shown next to the QR code only while the firewall would stop the phone.
pub fn hint(ui: &mut Ui, en: bool, listener: Listener) {
    let state = blocked(ui.ctx(), listener);
    if state == Block::No {
        return;
    }
    let text = if state == Block::Everything {
        tr(
            en,
            "Firewall macOS blokuje všechna příchozí spojení. Vypni to v Nastavení systému → Síť → Firewall → Volby.",
            "The macOS firewall blocks all incoming connections. Turn that off in System Settings → Network → Firewall → Options.",
        )
    } else {
        tr(
            en,
            "Firewall macOS teď telefon nepustí. Povolení platí pro příchozí spojení programu z jakékoli sítě.",
            "The macOS firewall is blocking phones. Allowing lets the program accept incoming connections from any network.",
        )
    };
    ui.add(Label::new(RichText::new(text).color(MUTED)).wrap());
    if state == Block::Everything {
        return;
    }
    let row = ui.allocate_space(vec2(ui.available_width(), 32.)).1;
    if controls::button(
        ui,
        row,
        tr(en, "Povolit příjem z telefonu", "Allow phone connections"),
        true,
        true,
    )
    .clicked()
    {
        std::thread::spawn(allow);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn firewall_answers_decide() {
        let on = "Firewall is enabled. (State = 1)";
        let open = "Firewall has block all state set to disabled.";
        let yes = "Incoming connection to /a b/node is permitted.";
        let no = "Incoming connection to /a b/node is blocked.";
        assert_eq!(verdict(on, open, yes), Block::No);
        assert_eq!(verdict(on, open, no), Block::Program);
        assert_eq!(
            verdict(
                on,
                "Firewall is set to block all non-essential incoming connections.",
                yes
            ),
            Block::Everything
        );
        assert_eq!(
            verdict("Firewall is disabled. (State = 0)", open, no),
            Block::No
        );
        assert_eq!(verdict("", "", ""), Block::No);
    }
    #[test]
    fn allowing_passes_paths_as_arguments_only() {
        let args = allow_args();
        assert_eq!(args[..3], ["-c".to_string(), ALLOW.into(), "sh".into()]);
        for path in &args[3..] {
            assert!(!ALLOW.contains(path.as_str()));
        }
    }
    #[test]
    fn firewall_state_is_readable_without_admin() {
        assert!(query(&["--getglobalstate".as_ref()]).contains("State ="));
    }
}
