// A phone reaches QUANT only when Windows Firewall lets it in. Without a rule the
// phone loads forever, while the same address opens fine on this PC.
use super::{
    controls,
    engine::{self, hidden},
    layout::{MUTED, tr},
    system::wide,
};
use eframe::egui::*;
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    process::Command,
    sync::Mutex,
    time::{Duration, Instant},
};
use windows::Win32::{
    NetworkManagement::WindowsFirewall::*,
    System::Com::{
        CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx,
        CoUninitialize,
    },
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
            Self::Bridge => engine::tools().join("node.exe"),
            Self::Transfer => std::env::current_exe().unwrap_or_default(),
        }
    }
}

/// Reads one stored rule. `None` when it does not decide about this program.
fn verdict(rule: &str, program: &str, profile: &str) -> Option<bool> {
    let all = |key: &str| {
        rule.split('|')
            .filter_map(|p| p.split_once('='))
            .filter(|(k, _)| *k == key)
            .map(|(_, v)| v)
            .collect::<Vec<_>>()
    };
    let is = |key: &str, value: &str| all(key).iter().any(|v| v.eq_ignore_ascii_case(value));
    let any = |key: &str, value: &str| all(key).is_empty() || is(key, value);
    let ours = all("App")
        .iter()
        .any(|v| v.to_lowercase() == program.to_lowercase());
    // A rule for chosen ports says nothing about the random port QUANT uses.
    (ours
        && is("Active", "TRUE")
        && is("Dir", "In")
        && any("Protocol", "6")
        && any("Profile", profile)
        && all("LPort").is_empty())
    .then(|| is("Action", "Allow"))
}
/// A blocking rule always wins over an allowing one.
fn open(rules: &[String], program: &str, profile: &str) -> bool {
    let found: Vec<_> = rules
        .iter()
        .filter_map(|r| verdict(r, program, profile))
        .collect();
    !found.is_empty() && found.iter().all(|allow| *allow)
}
fn rules() -> Vec<String> {
    use windows_sys::Win32::{Foundation::ERROR_SUCCESS, System::Registry::*};
    let path = wide(
        r"SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy\FirewallRules",
    );
    let mut list = vec![];
    unsafe {
        let mut key = std::ptr::null_mut();
        if RegOpenKeyExW(HKEY_LOCAL_MACHINE, path.as_ptr(), 0, KEY_READ, &mut key) != ERROR_SUCCESS
        {
            return list;
        }
        let mut data = vec![0u16; 32768];
        for i in 0.. {
            let mut name = [0u16; 512];
            let (mut chars, mut bytes) = (name.len() as u32, data.len() as u32 * 2);
            let status = RegEnumValueW(
                key,
                i,
                name.as_mut_ptr(),
                &mut chars,
                std::ptr::null(),
                std::ptr::null_mut(),
                data.as_mut_ptr() as _,
                &mut bytes,
            );
            if status != ERROR_SUCCESS {
                break;
            }
            let text = String::from_utf16_lossy(&data[..bytes as usize / 2]);
            list.push(text.trim_end_matches('\0').to_owned());
        }
        RegCloseKey(key);
    }
    list
}
/// Names of the active network profiles that have the firewall turned on.
fn profiles() -> windows::core::Result<Vec<&'static str>> {
    unsafe {
        let com = CoInitializeEx(None, COINIT_MULTITHREADED).is_ok();
        let result = (|| {
            let policy: INetFwPolicy2 = CoCreateInstance(&NetFwPolicy2, None, CLSCTX_INPROC_SERVER)?;
            let active = policy.CurrentProfileTypes()?;
            let mut list = vec![];
            for (kind, name) in [
                (NET_FW_PROFILE2_DOMAIN, "Domain"),
                (NET_FW_PROFILE2_PRIVATE, "Private"),
                (NET_FW_PROFILE2_PUBLIC, "Public"),
            ] {
                if active & kind.0 != 0 && policy.get_FirewallEnabled(kind)?.as_bool() {
                    list.push(name);
                }
            }
            Ok(list)
        })();
        if com {
            CoUninitialize();
        }
        result
    }
}
/// True when Windows Firewall would drop a phone. Unknown counts as fine.
fn blocks(listener: Listener) -> bool {
    let Ok(profiles) = profiles() else {
        return false;
    };
    let rules = rules();
    let program = listener.path();
    !rules.is_empty()
        && profiles
            .iter()
            .any(|p| !open(&rules, &program.to_string_lossy(), p))
}

/// Runs in the elevated copy. Replaces a refused prompt with a rule that lets in
/// only devices from the same network.
pub fn allow() -> i32 {
    let netsh = Path::new(&std::env::var_os("SystemRoot").unwrap_or("C:\\Windows".into()))
        .join("System32\\netsh.exe");
    let run = |args: &[String]| {
        hidden(Command::new(&netsh))
            .args(["advfirewall", "firewall"])
            .args(args)
            .status()
            .is_ok_and(|s| s.success())
    };
    let mut done = true;
    for listener in [Listener::Bridge, Listener::Transfer] {
        let program = format!("program={}", listener.path().display());
        // Fails when there is nothing to remove.
        run(&[
            "delete".into(),
            "rule".into(),
            "name=all".into(),
            "dir=in".into(),
            program.clone(),
        ]);
        done &= run(&[
            "add".into(),
            "rule".into(),
            "name=QUANT phone".into(),
            "dir=in".into(),
            "action=allow".into(),
            "protocol=TCP".into(),
            "remoteip=localsubnet".into(),
            "profile=any".into(),
            program,
        ]);
    }
    !done as i32
}
fn ask() {
    use windows_sys::Win32::UI::{Shell::ShellExecuteW, WindowsAndMessaging::SW_HIDE};
    let Ok(exe) = std::env::current_exe() else {
        return;
    };
    unsafe {
        ShellExecuteW(
            std::ptr::null_mut(),
            wide("runas").as_ptr(),
            wide(&exe.to_string_lossy()).as_ptr(),
            wide(ARGUMENT).as_ptr(),
            std::ptr::null(),
            SW_HIDE,
        );
    }
}

static KNOWN: Mutex<Option<HashMap<Listener, (Instant, bool)>>> = Mutex::new(None);
fn blocked(ctx: &Context, listener: Listener) -> bool {
    if cfg!(test) {
        return false;
    }
    let mut known = KNOWN.lock().unwrap();
    let entry = known.get_or_insert_default().get(&listener).copied();
    match entry {
        Some((at, value)) if at.elapsed() < Duration::from_secs(2) => value,
        _ => {
            // Checked away from the UI thread. The previous answer stays until then.
            let old = entry.is_some_and(|e| e.1);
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
    if !blocked(ui.ctx(), listener) {
        return;
    }
    ui.add(
        Label::new(
            RichText::new(tr(
                en,
                "Firewall Windows teď telefon nepustí. Stránka by se jen načítala.",
                "Windows Firewall is blocking phones. The page would load forever.",
            ))
            .color(MUTED),
        )
        .wrap(),
    );
    let row = ui.allocate_space(vec2(ui.available_width(), 32.)).1;
    if controls::button(
        ui,
        row,
        tr(
            en,
            "Povolit telefony v místní síti",
            "Allow phones on this network",
        ),
        true,
        true,
    )
    .clicked()
    {
        std::thread::spawn(ask);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const APP: &str = r"C:\Users\Jan & Eva\QUANT\tools\node.exe";
    fn rule(action: &str, extra: &str) -> String {
        format!("v2.33|Action={action}|Active=TRUE|Dir=In|Protocol=6{extra}|App={APP}|Name=node|")
    }
    #[test]
    fn firewall_rules_decide_like_windows() {
        let app = APP.to_uppercase();
        let check = |rules: &[String]| open(rules, &app, "Public");
        // No rule: Windows drops the phone.
        assert!(!check(&[]));
        assert!(check(&[rule("Allow", "")]));
        assert!(check(&[rule("Allow", "|Profile=Private|Profile=Public")]));
        // Allowed at home only, but the network is marked as public.
        assert!(!check(&[rule("Allow", "|Profile=Private")]));
        // Cancel in the Windows prompt adds a block, which wins.
        assert!(!check(&[rule("Allow", ""), rule("Block", "|Profile=Public")]));
        assert!(!check(&[rule("Allow", "|LPort=80")]));
        assert!(!check(&[rule("Allow", "").replace("TRUE", "FALSE")]));
        assert!(!check(&[rule("Allow", "").replace("Protocol=6", "Protocol=17")]));
        assert!(!check(&[rule("Allow", "").replace("node.exe", "other.exe")]));
    }
    #[test]
    fn firewall_state_is_readable_without_admin() {
        assert!(rules().len() > 20);
        profiles().unwrap();
    }
}
