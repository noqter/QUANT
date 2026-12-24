//! Digital vibrance: one matrix that moves every colour away from its own
//! grey. On Hyprland it runs as the screen shader, which is the only thing
//! there that can raise saturation.
use super::{
    colour::Trouble,
    guard::{self, Step},
};
use quant::engine::{Result, err};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    env, fs,
    io::{BufRead, BufReader, Read, Write},
    os::unix::net::UnixStream,
    path::{Path, PathBuf},
    process, thread,
    time::Duration,
};

/// Rec. 709 luminance of red, green and blue.
pub const WEIGHTS: [f64; 3] = [0.2126, 0.7152, 0.0722];

/// 0 is grey, 50 changes nothing and 100 doubles the saturation.
pub fn saturation(percent: i32) -> f64 {
    percent.clamp(0, 100) as f64 / 50.
}
/// Every row adds up to one, so grey stays as it was.
pub fn matrix(saturation: f64) -> [[f64; 3]; 3] {
    let mut m = [WEIGHTS.map(|w| (1. - saturation) * w); 3];
    for (i, row) in m.iter_mut().enumerate() {
        row[i] += saturation;
    }
    m
}

// ---------------------------------------------------------------------------
// Hyprland

const OPTION: &str = "decoration:screen_shader";

/// The shader runs on every monitor. `wl_output` holds Hyprland's own number
/// of the monitor that is being drawn.
fn shader(levels: &[(i64, f64)]) -> String {
    let cases: String = levels
        .iter()
        .map(|(id, s)| format!("    if (wl_output == {id}) saturation = {s:.4};\n"))
        .collect();
    let [r, g, b] = WEIGHTS;
    format!(
        "#version 300 es
// Digital vibrance of QUANT.
precision highp float;
in vec2 v_texcoord;
uniform sampler2D tex;
uniform int wl_output;
layout(location = 0) out vec4 fragColor;

void main() {{
    vec4 pixel = texture(tex, v_texcoord);
    float saturation = 1.0;
{cases}    vec3 grey = vec3(dot(pixel.rgb, vec3({r:.4}, {g:.4}, {b:.4})));
    fragColor = vec4(max(mix(grey, pixel.rgb, saturation), 0.0), pixel.a);
}}
"
    )
}

fn socket(name: &str) -> Result<UnixStream> {
    let run = env::var_os("XDG_RUNTIME_DIR").ok_or("XDG_RUNTIME_DIR")?;
    let id = env::var_os("HYPRLAND_INSTANCE_SIGNATURE").ok_or("Hyprland")?;
    UnixStream::connect(PathBuf::from(run).join("hypr").join(id).join(name)).map_err(err)
}
/// What `hyprctl` does, without needing the program.
fn request(text: &str) -> Result<String> {
    let mut s = socket(".socket.sock")?;
    for set in [UnixStream::set_read_timeout, UnixStream::set_write_timeout] {
        set(&s, Some(Duration::from_secs(5))).map_err(err)?;
    }
    s.write_all(text.as_bytes()).map_err(err)?;
    let mut answer = Vec::new();
    s.read_to_end(&mut answer).map_err(err)?;
    Ok(String::from_utf8_lossy(&answer).into_owned())
}
/// The value of a text option, from the plain answer of `getoption`.
fn option_text(answer: &str) -> Option<String> {
    let rest = answer.trim_start().strip_prefix("str: ")?;
    let end = rest.rfind("\nset:").unwrap_or(rest.len());
    Some(rest[..end].to_owned())
}
fn is_empty(path: &str) -> bool {
    matches!(path.trim(), "" | "[[EMPTY]]")
}
fn current() -> Result<String> {
    let answer = request(&format!("/getoption {OPTION}"))?;
    option_text(&answer).ok_or(answer)
}
fn lua(path: &str) -> String {
    let path = path.replace('\\', "\\\\").replace('"', "\\\"");
    format!("/eval hl.config({{ decoration = {{ screen_shader = \"{path}\" }} }})")
}
/// Hyprland answers with text only, so anything but "ok" is an error. A Lua
/// configuration takes `eval` and the older one takes `keyword`.
fn apply(path: &str) -> Result<()> {
    let mut answer = request(&lua(path))?;
    if answer.contains("only supported with the lua") || answer.contains("unknown request") {
        answer = request(&format!("/keyword {OPTION} {path}"))?;
    }
    if answer.trim() != "ok" {
        return Err(answer.trim().to_owned());
    }
    if current()?.trim() == path.trim() || is_empty(path) {
        Ok(())
    } else {
        Err(OPTION.into())
    }
}
/// Names and numbers of the monitors, from `monitors` as JSON.
fn monitors(json: &str) -> BTreeMap<String, i64> {
    let list: Vec<serde_json::Value> = serde_json::from_str(json).unwrap_or_default();
    list.iter()
        .filter_map(|m| Some((m["name"].as_str()?.to_owned(), m["id"].as_i64()?)))
        .collect()
}

/// The step of the guard: empties the option if a shader of QUANT is in it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Undo {
    folder: String,
    /// The option as it was, which is some form of "empty".
    before: String,
}
impl Undo {
    pub fn run(&self) -> Result<()> {
        let now = current()?;
        if ours(Path::new(&self.folder), &now) {
            apply(&self.before)?;
        }
        // Only now, because Hyprland shows an error for a missing file.
        clean(Path::new(&self.folder), "");
        Ok(())
    }
}
/// Draws every monitor again. Hyprland drops the ramp of a client that ended
/// only with the next picture, which a still screen can wait long for.
pub fn redraw() -> Result<()> {
    // The kernel closes the pipe to the guard before Hyprland hears of the end.
    thread::sleep(Duration::from_millis(300));
    apply(&current()?)
}
fn ours(folder: &Path, path: &str) -> bool {
    let path = Path::new(path.trim());
    path.parent() == Some(folder)
        && path
            .file_name()
            .is_some_and(|n| n.to_string_lossy().starts_with("vibrance-"))
}
fn clean(folder: &Path, keep: &str) {
    for file in fs::read_dir(folder).into_iter().flatten().flatten() {
        let path = file.path();
        let text = path.to_string_lossy();
        if ours(folder, &text) && text != keep {
            let _ = fs::remove_file(&path);
        }
    }
}

pub struct Shader {
    folder: PathBuf,
    levels: BTreeMap<String, i32>,
    /// The file in use and its text.
    shown: Option<(String, String)>,
    count: u32,
}
impl Shader {
    pub fn new() -> Self {
        let run = env::var_os("XDG_RUNTIME_DIR").map_or_else(env::temp_dir, PathBuf::from);
        Self {
            // A folder of its own for each Hyprland.
            folder: run
                .join("quant")
                .join(env::var_os("HYPRLAND_INSTANCE_SIGNATURE").unwrap_or_default()),
            levels: BTreeMap::new(),
            shown: None,
            count: 0,
        }
    }
    pub fn available(&self) -> std::result::Result<(), Trouble> {
        let now = current()?;
        if is_empty(&now) || ours(&self.folder, &now) {
            Ok(())
        } else {
            Err(Trouble::OwnShader)
        }
    }
    pub fn set(&mut self, output: &str, percent: i32) -> std::result::Result<(), Trouble> {
        if percent == 50 {
            self.levels.remove(output);
        } else {
            self.levels.insert(output.to_owned(), percent);
        }
        self.check()
    }
    /// Also notices a reload of the configuration, which empties the option,
    /// and a monitor that got another number.
    pub fn check(&mut self) -> std::result::Result<(), Trouble> {
        if self.levels.is_empty() {
            if self.shown.take().is_some() {
                guard::undo(OPTION)?;
            }
            return Ok(());
        }
        let now = current()?;
        if !is_empty(&now) && !ours(&self.folder, &now) {
            // The user chose a shader of their own and it stays.
            if self.shown.take().is_some() {
                guard::undo(OPTION)?;
            }
            return Err(Trouble::OwnShader);
        }
        let ids = monitors(&request("j/monitors")?);
        let levels: Vec<(i64, f64)> = self
            .levels
            .iter()
            .filter_map(|(name, p)| Some((*ids.get(name)?, saturation(*p))))
            .collect();
        let text = shader(&levels);
        // Hyprland reads the file again at a later change of its options.
        if self
            .shown
            .as_ref()
            .is_some_and(|(path, old)| *old == text && *path == now && Path::new(path).exists())
        {
            return Ok(());
        }
        // A new name each time, so the option really changes.
        self.count += 1;
        fs::create_dir_all(&self.folder).map_err(err)?;
        let path = self
            .folder
            .join(format!("vibrance-{}-{}.frag", process::id(), self.count))
            .to_string_lossy()
            .into_owned();
        fs::write(&path, &text).map_err(err)?;
        let step = Undo {
            folder: self.folder.to_string_lossy().into_owned(),
            before: if is_empty(&now) { now } else { String::new() },
        };
        guard::change(OPTION, vec![Step::Shader(step)], false, || apply(&path))??;
        clean(&self.folder, &path);
        self.shown = Some((path, text));
        Ok(())
    }
}

/// Calls `f` when the configuration was reloaded or the monitors changed,
/// until it returns false.
pub fn watch(f: impl Fn() -> bool + Send + 'static) {
    let Ok(events) = socket(".socket2.sock") else {
        return;
    };
    thread::spawn(move || {
        for line in BufReader::new(events).lines().map_while(|l| l.ok()) {
            if ["configreloaded>", "monitoradded>", "monitorremoved>"]
                .iter()
                .any(|e| line.starts_with(e))
                && !f()
            {
                break;
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vibrance_keeps_grey() {
        for percent in [0, 20, 50, 80, 100] {
            for row in matrix(saturation(percent)) {
                assert!((row.iter().sum::<f64>() - 1.).abs() < 1e-12);
            }
        }
        assert_eq!(
            matrix(saturation(50)),
            [[1., 0., 0.], [0., 1., 0.], [0., 0., 1.]]
        );
        let strong = matrix(saturation(100));
        assert!(strong[0][0] > 1.7 && strong[0][1] < 0.);
        assert_eq!(matrix(saturation(0)), [WEIGHTS; 3]);
    }

    #[test]
    fn the_shader_names_each_monitor() {
        let text = shader(&[(0, 1.44), (2, 0.5)]);
        assert!(text.starts_with("#version 300 es\n"));
        assert!(text.contains("if (wl_output == 0) saturation = 1.4400;"));
        assert!(text.contains("if (wl_output == 2) saturation = 0.5000;"));
        // Hyprland asks to switch off damage tracking for these.
        assert!(!text.contains("time") && !text.contains("pointer"));
    }

    #[test]
    fn reads_the_answers_of_hyprland() {
        let text = |s| option_text(s).unwrap();
        assert!(is_empty(&text("str: [[EMPTY]]\nset: false")));
        assert!(is_empty(&text("str: \nset: true")));
        assert_eq!(text("str: /a b/c.frag\nset: true"), "/a b/c.frag");
        assert_eq!(option_text("no such option"), None);
        let ids = monitors(r#"[{"id":0,"name":"eDP-1"},{"id":3,"name":"DP-2"}]"#);
        assert_eq!((ids["eDP-1"], ids["DP-2"]), (0, 3));
        assert!(monitors("unknown request").is_empty());
        assert_eq!(
            lua("/a\"b"),
            r#"/eval hl.config({ decoration = { screen_shader = "/a\"b" } })"#
        );
    }

    #[test]
    fn only_shaders_of_quant_are_replaced() {
        let folder = Path::new("/run/user/1/quant/x");
        assert!(ours(folder, "/run/user/1/quant/x/vibrance-1-2.frag"));
        assert!(!ours(folder, "/run/user/1/quant/y/vibrance-1-2.frag"));
        assert!(!ours(folder, "/home/me/crt.frag"));
        assert!(!ours(folder, "[[EMPTY]]"));
    }
}
