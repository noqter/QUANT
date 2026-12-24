//! Display colour on X11: gamma ramps through RandR, and digital vibrance
//! through the driver, as its "CTM" property or with `nvidia-settings`.
use super::{
    colour::{Output, Trouble, ask},
    guard::{self, Step},
    ramps::{Crtcs, Ramp},
    vibrance::{matrix, saturation},
};
use quant::engine::{Result, err};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use x11rb::{
    connection::Connection as _,
    protocol::{
        randr::ConnectionExt as _,
        xproto::{AtomEnum, ConnectionExt as _, PropMode},
    },
    rust_connection::RustConnection,
};

struct Screen {
    id: u32,
    /// Zero when the output shows nothing.
    crtc: u32,
    output: Output,
}
pub struct X11 {
    conn: RustConnection,
    root: u32,
}
impl X11 {
    pub fn connect() -> Result<Self> {
        let (conn, screen) = x11rb::connect(None).map_err(err)?;
        let root = conn.setup().roots[screen].root;
        Ok(Self { conn, root })
    }
    /// All outputs of the graphics card and all controllers.
    fn screens(&self) -> Result<(Vec<Screen>, Vec<u32>)> {
        let conn = &self.conn;
        let res = conn
            .randr_get_screen_resources_current(self.root)
            .map_err(err)?
            .reply()
            .map_err(err)?;
        let mut screens = Vec::new();
        for id in res.outputs {
            let info = conn
                .randr_get_output_info(id, res.config_timestamp)
                .map_err(err)?
                .reply()
                .map_err(err)?;
            let mut output = Output {
                name: String::from_utf8_lossy(&info.name).into_owned(),
                ..Default::default()
            };
            if info.crtc != 0 {
                let c = conn
                    .randr_get_crtc_info(info.crtc, res.config_timestamp)
                    .map_err(err)?
                    .reply()
                    .map_err(err)?;
                (output.x, output.y) = (c.x as i32, c.y as i32);
                (output.width, output.height) = (c.width as i32, c.height as i32);
            }
            screens.push(Screen {
                id,
                crtc: info.crtc,
                output,
            });
        }
        Ok((screens, res.crtcs))
    }
    pub fn outputs(&self) -> Result<Vec<Output>> {
        let all = self.screens()?.0.into_iter();
        Ok(all.filter(|s| s.crtc != 0).map(|s| s.output).collect())
    }
    fn screen(&self, name: &str) -> Result<Option<Screen>> {
        Ok(self
            .screens()?
            .0
            .into_iter()
            .find(|s| s.output.name == name))
    }

    /// The colour matrix of a driver that has one; empty when it is not set.
    fn matrix(&self, output: u32) -> Result<Option<Vec<u32>>> {
        let atom = self.atom()?;
        let list = self
            .conn
            .randr_list_output_properties(output)
            .map_err(err)?
            .reply()
            .map_err(err)?;
        if atom == 0 || !list.atoms.contains(&atom) {
            return Ok(None);
        }
        let value = self
            .conn
            .randr_get_output_property(output, atom, AtomEnum::ANY, 0, 18, false, false)
            .map_err(err)?
            .reply()
            .map_err(err)?;
        let items: Vec<u32> = match value.format {
            32 => value
                .data
                .chunks_exact(4)
                .map(|b| u32::from_ne_bytes(b.try_into().unwrap()))
                .collect(),
            _ => Vec::new(),
        };
        Ok(Some(if items.len() == 18 { items } else { Vec::new() }))
    }
    fn atom(&self) -> Result<u32> {
        let cookie = self.conn.intern_atom(true, b"CTM").map_err(err)?;
        Ok(cookie.reply().map_err(err)?.atom)
    }
    fn set_matrix(&self, output: u32, items: &[u32]) -> Result<()> {
        let bytes: Vec<u8> = items.iter().flat_map(|v| v.to_ne_bytes()).collect();
        self.conn
            .randr_change_output_property(
                output,
                self.atom()?,
                AtomEnum::INTEGER.into(),
                32,
                PropMode::REPLACE,
                items.len() as u32,
                &bytes,
            )
            .map_err(err)?
            .check()
            .map_err(err)
    }
}
impl Crtcs for X11 {
    fn find(&mut self, output: &str) -> Result<Option<u32>> {
        Ok(self.screen(output)?.map(|s| s.crtc).filter(|c| *c != 0))
    }
    fn idle(&mut self) -> Result<Vec<u32>> {
        let (screens, crtcs) = self.screens()?;
        let idle = |c: &u32| screens.iter().all(|s| s.crtc != *c);
        Ok(crtcs.into_iter().filter(idle).collect())
    }
    fn read(&mut self, crtc: u32) -> Result<Ramp> {
        let r = self
            .conn
            .randr_get_crtc_gamma(crtc)
            .map_err(err)?
            .reply()
            .map_err(err)?;
        Ok([r.red, r.green, r.blue])
    }
    fn write(&mut self, crtc: u32, [r, g, b]: &Ramp) -> Result<()> {
        self.conn
            .randr_set_crtc_gamma(crtc, r, g, b)
            .map_err(err)?
            .check()
            .map_err(err)
    }
}

/// Nine fixed-point numbers with 32 fraction bits and a separate sign, the
/// low half first, as the kernel takes them.
fn fixed(m: [[f64; 3]; 3]) -> Vec<u32> {
    m.iter()
        .flatten()
        .flat_map(|v| {
            let size = (v.abs() * (1u64 << 32) as f64).round() as u64;
            let v = size | ((*v < 0.) as u64) << 63;
            [v as u32, (v >> 32) as u32]
        })
        .collect()
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
enum Way {
    Matrix,
    Nvidia,
}
impl Way {
    fn value(self, percent: i32) -> Vec<u32> {
        match self {
            Self::Matrix => fixed(matrix(saturation(percent))),
            // From -1024 to 1023, where 0 is the usual picture.
            Self::Nvidia => {
                let level = (percent.clamp(0, 100) - 50) as f64 / 50. * 1024.;
                vec![(level.round() as i32).min(1023) as u32]
            }
        }
    }
    fn read(self, x: &X11, screen: &Screen) -> Result<Option<Vec<u32>>> {
        match self {
            Self::Matrix => x.matrix(screen.id),
            Self::Nvidia => {
                let query = format!("[DPY:{}]/DigitalVibrance", screen.output.name);
                let text = ask(&["nvidia-settings", "-t", "-q", &query])?;
                Ok(text.trim().parse::<i32>().ok().map(|v| vec![v as u32]))
            }
        }
    }
    fn write(self, x: &X11, screen: &Screen, value: &[u32]) -> Result<()> {
        match self {
            Self::Matrix if value.is_empty() => x.set_matrix(screen.id, &self.value(50)),
            Self::Matrix => x.set_matrix(screen.id, value),
            Self::Nvidia => {
                let level = *value.first().ok_or("vibrance")? as i32;
                let name = &screen.output.name;
                let order = format!("[DPY:{name}]/DigitalVibrance={level}");
                ask(&["nvidia-settings", "-a", &order]).map(|_| ())
            }
        }
    }
}

/// The step of the guard. It leaves a value that QUANT did not set.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Undo {
    way: Way,
    output: String,
    before: Vec<u32>,
    /// Vibrance on the screen and the one about to replace it.
    set: Vec<i32>,
}
impl Undo {
    pub fn run(&self) -> Result<()> {
        let x = X11::connect()?;
        let Some(screen) = x.screen(&self.output)? else {
            return Err("monitor".into());
        };
        let now = self.way.read(&x, &screen)?.ok_or("vibrance")?;
        if self.set.iter().any(|p| self.way.value(*p) == now) {
            self.way.write(&x, &screen, &self.before)?;
        }
        Ok(())
    }
}

struct Held {
    way: Way,
    before: Vec<u32>,
    percent: i32,
}
#[derive(Default)]
pub struct Vibrance {
    held: BTreeMap<String, Held>,
}
impl Vibrance {
    fn way(x: &X11, screen: &Screen) -> Option<(Way, Vec<u32>)> {
        [Way::Matrix, Way::Nvidia]
            .into_iter()
            .find_map(|way| Some((way, way.read(x, screen).ok()??)))
    }
    pub fn available(output: &str) -> std::result::Result<(), Trouble> {
        let x = X11::connect()?;
        let screen = x.screen(output)?.ok_or("monitor")?;
        Self::way(&x, &screen)
            .map(|_| ())
            .ok_or(Trouble::NoVibrance)
    }
    pub fn set(&mut self, output: &str, percent: i32) -> std::result::Result<(), Trouble> {
        let key = format!("vibrance {output}");
        if percent == 50 {
            if self.held.remove(output).is_some() {
                guard::undo(&key)?;
            }
            return Ok(());
        }
        let x = X11::connect()?;
        let screen = x.screen(output)?.ok_or("monitor")?;
        let (way, now) = Self::way(&x, &screen).ok_or(Trouble::NoVibrance)?;
        let (before, last) = match self.held.remove(output) {
            Some(h) if h.way.value(h.percent) == now => (h.before, h.percent),
            _ => (now, percent),
        };
        let step = Undo {
            way,
            output: output.to_owned(),
            before: before.clone(),
            set: vec![last, percent],
        };
        let result = guard::change(&key, vec![Step::Vibrance(step)], false, || {
            way.write(&x, &screen, &way.value(percent))
        });
        // Also after an error, because the driver may have taken it.
        let held = Held {
            way,
            before,
            percent,
        };
        self.held.insert(output.to_owned(), held);
        Ok(result??)
    }
    /// A new mode or a restarted screen can bring the old value back.
    pub fn check(&mut self, output: &str) -> std::result::Result<(), Trouble> {
        let Some(held) = self.held.get(output) else {
            return Ok(());
        };
        // Asking `nvidia-settings` every few seconds would cost too much.
        if held.way == Way::Nvidia {
            return Ok(());
        }
        let x = X11::connect()?;
        let Some(screen) = x.screen(output)? else {
            return Ok(());
        };
        let now = held.way.read(&x, &screen)?.unwrap_or_default();
        let percent = held.percent;
        if now == held.before || now.is_empty() || now == held.way.value(50) {
            return self.set(output, percent);
        }
        if now != held.way.value(percent) {
            // Another app changed it and keeps it.
            self.held.remove(output);
            guard::undo(&format!("vibrance {output}"))?;
            return Err(Trouble::Contested);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn writes_the_numbers_of_the_driver() {
        let id = Way::Matrix.value(50);
        assert_eq!(id.len(), 18);
        assert_eq!(id[..4], [0, 1, 0, 0]);
        let strong = Way::Matrix.value(100);
        // 1 + 0.2126 * -1 + 1 and a negative neighbour.
        assert_eq!(strong[1], 1);
        assert_eq!(strong[3], 1 << 31);
        assert_eq!(strong[2], (0.7152 * (1u64 << 32) as f64).round() as u32);
        for (percent, level) in [(0, -1024), (50, 0), (75, 512), (100, 1023)] {
            assert_eq!(Way::Nvidia.value(percent), [level as u32]);
        }
    }

    /// `xvfb-run -s "-screen 0 640x480x24"` is enough: the property is created
    /// here, so this shows the protocol and the guard, not a driver.
    #[test]
    #[ignore = "Changes and restores a property of the first X11 monitor"]
    fn matrix_property_is_set_and_put_back() {
        let x = X11::connect().unwrap();
        let name = x.outputs().unwrap().remove(0).name;
        let screen = x.screen(&name).unwrap().unwrap();
        let atom = x.conn.intern_atom(false, b"CTM").unwrap().reply().unwrap();
        let had = x.matrix(screen.id).unwrap().is_some();
        if !had {
            assert_eq!(Vibrance::available(&name), Err(Trouble::NoVibrance));
            x.conn
                .randr_configure_output_property(screen.id, atom.atom, false, false, &[])
                .unwrap()
                .check()
                .unwrap();
            x.set_matrix(screen.id, &Way::Matrix.value(50)).unwrap();
        }
        let before = x.matrix(screen.id).unwrap().unwrap();
        let shown = || x.matrix(screen.id).unwrap().unwrap();
        let mut v = Vibrance::default();
        for percent in [80, 20] {
            v.set(&name, percent).unwrap();
            assert_eq!(shown(), Way::Matrix.value(percent));
        }
        v.set(&name, 50).unwrap();
        assert_eq!(shown(), before);
        // A value of another app is left alone.
        v.set(&name, 80).unwrap();
        x.set_matrix(screen.id, &Way::Matrix.value(33)).unwrap();
        assert_eq!(v.check(&name), Err(Trouble::Contested));
        guard::finish();
        assert_eq!(shown(), Way::Matrix.value(33));
        if had {
            x.set_matrix(screen.id, &before).unwrap();
        } else {
            let _ = x.conn.randr_delete_output_property(screen.id, atom.atom);
            x.conn.flush().unwrap();
        }
    }
}
