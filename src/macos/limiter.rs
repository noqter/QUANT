use super::*;
mod graph;
mod picker;
mod target;
use layout::{LINE, MUTED, RED, TEXT, green, tr};
use quant::mac::tools;
use std::{collections::VecDeque, process::Command};
use target::{Follower, Target};

// Root part: one dummynet pipe on incoming traffic, removed as soon as QUANT is gone
// or deletes its control folder. A file with ports there narrows the limit to them.
// Arguments: QUANT pid, its start time, control folder.
const SCRIPT: &str = r#"export LC_ALL=C TZ=UTC
parent=$1; born=$2; f=$3/rate; l=$3/ports; token= app= p= nap=1
[ ! -e "$l" ] || app=1 nap=0.3
alive() { [ "$(/bin/ps -o lstart= -p "$parent" 2>/dev/null)" = "$born" ]; }
rate() { [ -f "$f" ] && [ ! -L "$f" ] || return 1; r=$(/usr/bin/head -c 9 "$f"); case $r in ''|*[!0-9]*) return 1;; esac; }
ports() { [ -n "$app" ] || return 0; [ -f "$l" ] && [ ! -L "$l" ] || return 1; p=$(/usr/bin/head -c 8000 "$l"); case $p in *[!0-9\ ]*) return 1;; esac; }
rule() {
  to=
  if [ -n "$app" ]; then
    [ -n "$p" ] || { /sbin/pfctl -q -a com.apple/quant-limiter -F all; return 0; }
    to="port { $p }"
  fi
  echo "dummynet in quick on ! lo0 proto { tcp udp } from any to any $to pipe 4242" | /sbin/pfctl -q -a com.apple/quant-limiter -f -
}
pipe() { /usr/sbin/dnctl pipe 4242 config bw "${r}Kbit/s"; }
cleanup() {
  /sbin/pfctl -q -a com.apple/quant-limiter -F all
  /usr/sbin/dnctl -q pipe delete 4242
  [ -z "$token" ] || /sbin/pfctl -q -X "$token"
}
alive && rate && ports || exit 1
/sbin/pfctl -s dummynet 2>/dev/null | /usr/bin/grep -q 'com\.apple/\*' || exit 3
pipe || exit 4
rule || { cleanup; exit 5; }
token=$(/sbin/pfctl -E 2>&1 | /usr/bin/sed -n 's/^Token : //p')
(
  trap '' HUP
  trap cleanup EXIT
  trap 'exit 0' INT TERM
  last=$r known=$p
  while alive && rate && ports; do
    [ "$r" = "$last" ] || { pipe; last=$r; }
    [ "$p" = "$known" ] || { rule; known=$p; }
    /bin/sleep $nap
  done
) </dev/null >/dev/null 2>&1 &
echo $!
"#;

fn born(pid: u32) -> Option<String> {
    let out = Command::new("/bin/ps")
        .args(["-o", "lstart=", "-p", &pid.to_string()])
        .envs([("LC_ALL", "C"), ("TZ", "UTC")])
        .output()
        .ok()?;
    // Only the newline goes: the shell keeps any padding ps prints.
    let text = String::from_utf8(out.stdout)
        .ok()?
        .trim_end_matches('\n')
        .to_owned();
    (!text.trim().is_empty()).then_some(text)
}
/// Renamed into place so the root side never reads half a file.
fn replace(folder: &Path, name: &str, text: &str) -> Result<()> {
    let next = folder.join(format!("{name}.next"));
    fs::write(&next, text).map_err(err)?;
    fs::rename(next, folder.join(name)).map_err(err)
}
struct Session {
    // Before the folder: fields end in this order.
    follower: Option<Follower>,
    control: tempfile::TempDir,
    watcher: i32,
    kbps: u32,
}
impl Session {
    fn write(folder: &Path, kbps: u32) -> Result<()> {
        replace(folder, "rate", &kbps.to_string())
    }
    fn start(kbps: u32, target: Option<Target>) -> Result<Self> {
        let control = tempfile::tempdir().map_err(err)?;
        Self::write(control.path(), kbps)?;
        let follower = target.map(|t| Follower::start(t, control.path())).transpose()?;
        let pid = std::process::id();
        let born = born(pid).ok_or("ps")?;
        let folder = control.path().to_str().ok_or("path")?;
        let out = tools::admin(
            "/bin/sh",
            &["-c", SCRIPT, "sh", &pid.to_string(), &born, folder],
        )?;
        let watcher = out.trim().parse().map_err(err)?;
        Ok(Self {
            follower,
            control,
            watcher,
            kbps,
        })
    }
    fn alive(&self) -> bool {
        // The watcher is root's, so a live one answers "not permitted".
        (unsafe { libc::kill(self.watcher, 0) } == 0)
            || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
    }
}
// Dropping a session deletes its control folder, which ends the root part within a second.

#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    kbps: u32,
    megabytes: bool,
    /// The chosen app, empty for the whole Mac.
    image: String,
}
impl Default for Settings {
    fn default() -> Self {
        Self {
            kbps: 25000,
            megabytes: false,
            image: String::new(),
        }
    }
}
impl Settings {
    #[cfg(test)]
    fn rate(&self) -> i64 {
        i64::from(self.kbps.clamp(100, 10_000_000)) * 125
    }
    fn divisor(&self) -> f64 {
        if self.megabytes { 8000. } else { 1000. }
    }
    fn unit(&self) -> &'static str {
        if self.megabytes { "MB/s" } else { "Mb/s" }
    }
}
fn gone(en: bool) -> String {
    tr(
        en,
        "Vybraný proces skončil. Vyber jiný.",
        "Selected process exited. Choose another.",
    )
    .into()
}
#[derive(Default)]
pub struct Panel {
    session: Option<Session>,
    preparing: Option<mpsc::Receiver<Result<Session>>>,
    picker: picker::Picker,
    /// One process instead of the app in the settings.
    target: Option<Target>,
    graph: graph::Graph,
    failure: Option<String>,
}
impl Panel {
    fn tick(&mut self, ui: &Ui, en: bool, s: &Settings) {
        if let Some(rx) = &self.preparing {
            ui.ctx().request_repaint_after(Duration::from_millis(150));
            match rx.try_recv() {
                Err(mpsc::TryRecvError::Empty) => {}
                Ok(Ok(session)) => {
                    self.session = Some(session);
                    self.graph = Default::default();
                    self.preparing = None;
                }
                result => {
                    let cancelled = matches!(&result, Ok(Err(e)) if e == "cancelled");
                    self.failure = Some(
                        if cancelled {
                            tr(en, "Spuštění nebylo potvrzeno.", "Launch was not approved.")
                        } else {
                            tr(
                                en,
                                "Limit se nepodařilo zapnout. Filtr paketů pf není dostupný.",
                                "Could not start the limit. The pf packet filter is not available.",
                            )
                        }
                        .into(),
                    );
                    self.preparing = None;
                }
            }
        }
        if let Some(session) = &mut self.session {
            if session.kbps != s.kbps && Session::write(session.control.path(), s.kbps).is_ok() {
                session.kbps = s.kbps;
            }
            if self.target.as_ref().is_some_and(|t| !t.alive()) {
                self.session = None;
                self.graph = Default::default();
                self.failure = Some(gone(en));
            } else if !session.alive() {
                self.session = None;
                self.graph = Default::default();
                self.failure = Some(tr(en, "Omezení skončilo.", "Limiter stopped.").into());
            }
        }
        if !self.picker.open {
            let follower = self.session.as_ref().and_then(|s| s.follower.as_ref());
            self.graph.update(ui, follower.map(|f| f.received.lock().unwrap().clone()));
        }
    }

    pub fn ui(&mut self, ui: &mut Ui, en: bool, s: &mut Settings) {
        s.kbps = s.kbps.clamp(100, 10_000_000);
        self.tick(ui, en, s);
        let small = controls::compact(ui);
        let live = self.session.is_some();
        let pending = self.preparing.is_some();
        let gap = if small { 6. } else { 12. };
        ui.spacing_mut().item_spacing = Vec2::splat(gap);
        if self.picker.open {
            self.picker_ui(ui, en, s, live);
            return;
        }
        self.draw_graph(ui, en, s, small);
        if !small {
            ui.label(
                RichText::new(tr(en, "Cíl omezení", "Limit target"))
                    .font(controls::font(15., true)),
            );
        }
        self.target_row(ui, en, s, live, pending);
        let r = ui
            .allocate_space(vec2(ui.available_width(), if small { 30. } else { 40. }))
            .1;
        let tight = r.width() < 435.;
        let unit_w = if tight { 54. } else { 72. };
        let mb = r.with_min_x(r.right() - unit_w);
        let bit = mb.translate(vec2(-unit_w - 4., 0.));
        let edit = r.with_max_x(bit.left() - gap);
        let edit = edit.with_min_x(edit.right() - if tight { 77. } else { 112. });
        ui.painter().text(
            r.left_center(),
            Align2::LEFT_CENTER,
            if tight {
                "Limit"
            } else {
                tr(en, "Limit stahování", "Download limit")
            },
            controls::font(if small { 13. } else { 15. }, true),
            TEXT,
        );
        for (rect, unit, bytes, tip) in [
            (
                bit,
                "Mb/s",
                false,
                tr(en, "Megabity za sekundu", "Megabits per second"),
            ),
            (
                mb,
                "MB/s",
                true,
                tr(en, "Megabajty za sekundu", "Megabytes per second"),
            ),
        ] {
            if controls::choice(ui, rect, unit, s.megabytes == bytes)
                .on_hover_text(tip)
                .clicked()
            {
                s.megabytes = bytes;
            }
        }
        let k = s.divisor();
        let mut n = f64::from(s.kbps) / k;
        if controls::place(
            ui,
            edit,
            DragValue::new(&mut n)
                .speed(0.1)
                .range(100. / k..=10_000_000. / k)
                .max_decimals(4)
                .update_while_editing(false),
        )
        .changed()
        {
            s.kbps = (n * k).round() as u32;
        }
        let row = ui
            .allocate_space(vec2(ui.available_width(), if small { 30. } else { 40. }))
            .1;
        let w = (row.width() + gap) / 5.;
        for (i, preset) in [5, 10, 25, 50, 100].into_iter().enumerate() {
            let b = Rect::from_min_size(
                row.min + vec2(w * i as f32, 0.),
                vec2(w - gap, row.height()),
            );
            let rate = preset * k as u32;
            let label = if tight {
                preset.to_string()
            } else {
                format!("{preset} {}", s.unit())
            };
            if controls::choice(ui, b, &label, s.kbps == rate).clicked() {
                s.kbps = rate;
            }
        }
        if let Some(msg) = &self.failure {
            ui.colored_label(RED, msg);
        }
        if pending {
            ui.label(tr(
                en,
                "Čekám na heslo správce…",
                "Waiting for the admin password…",
            ));
        } else if live {
            if layout::action_cell(ui, tr(en, "Vypnout limit", "Stop limiting"), false) {
                self.session = None;
                self.graph = Default::default();
                ui.ctx().request_repaint();
            }
        } else if layout::primary(ui, tr(en, "Zapnout limit", "Start limiting")) {
            if self.target.as_ref().is_some_and(|t| !t.alive()) {
                self.failure = Some(gone(en));
                return;
            }
            self.failure = None;
            let app = (!s.image.is_empty()).then(|| Target::app(s.image.clone()));
            let target = self.target.clone().or(app);
            let (tx, rx) = mpsc::channel();
            self.preparing = Some(rx);
            ui.ctx().request_repaint();
            let kbps = s.kbps;
            std::thread::spawn(move || {
                let _ = tx.send(Session::start(kbps, target));
            });
        }
        let note = if live {
            tr(
                en,
                "Limit se vypne při ukončení QUANT.",
                "The limit stops when QUANT exits.",
            )
        } else {
            tr(
                en,
                "Zapnutí limitu vyžaduje heslo správce.",
                "Limiting needs the admin password.",
            )
        };
        ui.label(RichText::new(note).size(12.).color(MUTED));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn units() {
        let mut s = Settings::default();
        assert_eq!(s.rate(), 3_125_000);
        s.megabytes = true;
        assert_eq!(s.kbps as f64 / s.divisor(), 3.125);
        assert_eq!(s.rate(), 3_125_000);
    }
    // Runs the root script with stand-ins for pfctl and dnctl: nothing on this Mac changes.
    #[test]
    fn limit_script_applies_follows_and_cleans_up() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let log = dir.path().join("log");
        let fake = dir.path().join("tool");
        fs::write(
            &fake,
            format!(
                "#!/bin/sh\necho \"$*\" >> '{}'\n[ \"$1\" = -s ] && echo 'dummynet-anchor \"com.apple/*\" all'\n[ \"$1\" = -E ] && echo 'Token : 77' >&2\n[ \"$5\" = - ] && cat >> '{}'\nexit 0\n",
                log.display(),
                log.display()
            ),
        )
        .unwrap();
        fs::set_permissions(&fake, fs::Permissions::from_mode(0o700)).unwrap();
        let script = SCRIPT
            .replace("/sbin/pfctl", fake.to_str().unwrap())
            .replace("/usr/sbin/dnctl", fake.to_str().unwrap());
        let wait = |text: &str| {
            for _ in 0..80 {
                if fs::read_to_string(&log).unwrap_or_default().contains(text) {
                    return true;
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            false
        };
        let run = |parent: u32, born: &str, control: &Path| {
            Command::new("/bin/sh")
                .args(["-c", &script, "sh", &parent.to_string(), born])
                .arg(control)
                .output()
                .unwrap()
        };
        let me = std::process::id();
        let start = born(me).unwrap();

        let control = tempfile::tempdir().unwrap();
        Session::write(control.path(), 1000).unwrap();
        assert!(run(me, &start, control.path()).status.success());
        assert!(wait("pipe 4242 config bw 1000Kbit/s"));
        Session::write(control.path(), 2000).unwrap();
        assert!(wait("config bw 2000Kbit/s"));
        drop(control);
        assert!(wait("-X 77"), "removing the control folder ends the limit");
        assert!(wait("pipe delete 4242"));

        // One app: the rule names its ports and follows them.
        fs::remove_file(&log).unwrap();
        let control = tempfile::tempdir().unwrap();
        Session::write(control.path(), 1000).unwrap();
        replace(control.path(), "ports", "443 5000").unwrap();
        assert!(run(me, &start, control.path()).status.success());
        assert!(wait("to any port { 443 5000 } pipe 4242"));
        replace(control.path(), "ports", "6000").unwrap();
        assert!(wait("to any port { 6000 } pipe 4242"));
        replace(control.path(), "ports", "").unwrap();
        assert!(wait("-F all"), "an app without connections has no rule");
        assert!(!fs::read_to_string(&log).unwrap().contains("to any pipe"), "others stay free");
        replace(control.path(), "ports", "1 } ; reboot").unwrap();
        assert!(wait("-X 77"), "anything but ports ends the limit");

        // The owner dies.
        fs::remove_file(&log).unwrap();
        let mut owner = Command::new("/bin/sleep").arg("30").spawn().unwrap();
        let control = tempfile::tempdir().unwrap();
        Session::write(control.path(), 1000).unwrap();
        let start = born(owner.id()).unwrap();
        assert!(run(owner.id(), &start, control.path()).status.success());
        owner.kill().unwrap();
        owner.wait().unwrap();
        assert!(wait("-X 77"), "a dead owner ends the limit");

        // Anything but a number is refused before pf is touched.
        fs::remove_file(&log).unwrap();
        fs::write(control.path().join("rate"), "1; reboot").unwrap();
        assert!(!run(me, &born(me).unwrap(), control.path()).status.success());
        assert!(!log.exists());
    }
}
