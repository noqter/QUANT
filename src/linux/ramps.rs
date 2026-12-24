//! Gamma ramps that stay on the screen after QUANT ends: RandR on X11 and
//! mutter's D-Bus interface on GNOME. The curves are laid over the ramp found
//! there, so a night light or a calibration keeps working underneath, and the
//! guard puts that ramp back.
use super::{
    colour::{Color, Trouble, tone},
    guard,
};
use base64::{Engine, prelude::BASE64_STANDARD};
use quant::engine::Result;
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, VecDeque},
    time::{Duration, Instant},
};

/// Red, green and blue. Empty when the driver has no ramp set.
pub type Ramp = [Vec<u16>; 3];

/// Enough steps for any panel. Some Intel ramps have 262145 of them.
const LONGEST: usize = 4096;

/// Who owns the ramps. Also written to the guard's journal.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub enum Server {
    X11,
    Gnome,
    #[cfg(test)]
    Fake,
}
impl Server {
    fn open(self) -> Result<Box<dyn Crtcs>> {
        Ok(match self {
            Self::X11 => Box::new(super::colour_x11::X11::connect()?),
            Self::Gnome => Box::new(super::colour_gnome::Mutter::connect()?),
            #[cfg(test)]
            Self::Fake => Box::new(tests::Fake),
        })
    }
}
/// Access to the display controllers, which hold one ramp each.
pub trait Crtcs {
    /// The controller that drives this monitor now.
    fn find(&mut self, output: &str) -> Result<Option<u32>>;
    /// Controllers that drive no monitor.
    fn idle(&mut self) -> Result<Vec<u32>>;
    fn read(&mut self, crtc: u32) -> Result<Ramp>;
    fn write(&mut self, crtc: u32, ramp: &Ramp) -> Result<()>;
}

fn neutral() -> Ramp {
    [0, 1, 2].map(|_| {
        (0..LONGEST)
            .map(|i| (i * 65535 / (LONGEST - 1)) as u16)
            .collect()
    })
}
fn sample(curve: &[u16], x: f64) -> f64 {
    let at = x.clamp(0., 1.) * (curve.len() - 1) as f64;
    let i = (at as usize).min(curve.len().saturating_sub(2));
    let [a, b] = [i, (i + 1).min(curve.len() - 1)].map(|i| curve[i] as f64);
    a + (b - a) * (at - i as f64)
}
/// The ramp as this module works with it: never empty and not too long.
/// mutter divides by the length it gets, so an empty ramp must not reach it.
fn usable(ramp: Ramp) -> Ramp {
    if ramp.iter().any(|c| c.len() < 2) {
        return neutral();
    }
    ramp.map(|c| {
        if c.len() <= LONGEST {
            return c;
        }
        (0..LONGEST)
            .map(|i| sample(&c, i as f64 / (LONGEST - 1) as f64).round() as u16)
            .collect()
    })
}
/// The curves of `color` first, then what `base` did before.
fn compose(base: &Ramp, color: &Color) -> Ramp {
    [0, 1, 2].map(|ch| {
        let last = (base[ch].len() - 1) as f64;
        (0..base[ch].len())
            .map(|i| sample(&base[ch], tone(color, ch, i as f64 / last)).round() as u16)
            .collect()
    })
}
/// Drivers may keep fewer bits than they were given.
fn same(a: &Ramp, b: &Ramp) -> bool {
    a.iter()
        .zip(b)
        .all(|(a, b)| a.len() == b.len() && a.iter().zip(b).all(|(a, b)| a.abs_diff(*b) <= 256))
}

/// The step of the guard. It touches only a ramp that QUANT has set.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Undo {
    server: Server,
    output: String,
    /// The ramp before QUANT, packed.
    base: String,
    /// What is on the screen and what is about to replace it.
    colours: Vec<Color>,
}
impl Undo {
    fn new(server: Server, output: &str, base: &Ramp, colours: Vec<Color>) -> Self {
        let bytes: Vec<u8> = base
            .iter()
            .flatten()
            .flat_map(|v| v.to_le_bytes())
            .collect();
        Self {
            server,
            output: output.to_owned(),
            base: BASE64_STANDARD.encode(bytes),
            colours,
        }
    }
    fn base(&self) -> Option<Ramp> {
        let bytes = BASE64_STANDARD.decode(&self.base).ok()?;
        let all: Vec<u16> = bytes
            .chunks_exact(2)
            .map(|b| u16::from_le_bytes([b[0], b[1]]))
            .collect();
        let size = all.len() / 3;
        (size > 1).then(|| [0, 1, 2].map(|i| all[i * size..(i + 1) * size].to_vec()))
    }
    pub fn run(&self) -> Result<()> {
        let mut crtcs = self.server.open()?;
        let base = self.base().ok_or("ramp")?;
        // An unplugged monitor leaves its ramp on the controller, where the
        // next monitor would get it.
        let places = match crtcs.find(&self.output)? {
            Some(crtc) => vec![crtc],
            None => crtcs.idle()?,
        };
        for crtc in places {
            let now = usable(crtcs.read(crtc)?);
            if self.colours.iter().any(|c| same(&now, &compose(&base, c))) {
                crtcs.write(crtc, &base)?;
            }
        }
        Ok(())
    }
}

struct Held {
    base: Ramp,
    color: Color,
    /// When something else replaced the ramp.
    resets: VecDeque<Instant>,
}
/// The ramps QUANT keeps on the screen.
pub struct Ramps {
    server: Server,
    crtcs: Box<dyn Crtcs>,
    held: BTreeMap<String, Held>,
}
impl Ramps {
    pub fn open(server: Server) -> Result<Self> {
        Ok(Self {
            server,
            crtcs: server.open()?,
            held: BTreeMap::new(),
        })
    }
    fn key(output: &str) -> String {
        format!("ramp {output}")
    }
    pub fn set(&mut self, output: &str, color: Option<&Color>) -> std::result::Result<(), Trouble> {
        let Some(color) = color else {
            if self.held.remove(output).is_some() {
                guard::undo(&Self::key(output))?;
            }
            return Ok(());
        };
        let crtc = self.crtcs.find(output)?.ok_or("monitor")?;
        let now = self.crtcs.read(crtc)?;
        if self.server == Server::X11 && now[0].len() < 2 {
            return Err(Trouble::Unsupported);
        }
        let now = usable(now);
        let (base, before, resets) = match self.held.remove(output) {
            Some(h) if same(&now, &compose(&h.base, &h.color)) => (h.base, h.color, h.resets),
            // The night light moved on, or a game reset the ramp.
            Some(h) => (now, h.color, h.resets),
            None => (now, *color, VecDeque::new()),
        };
        let step = Undo::new(self.server, output, &base, vec![before, *color]);
        let ramp = compose(&base, color);
        let result = guard::change(
            &Self::key(output),
            vec![guard::Step::Ramp(step)],
            false,
            || self.crtcs.write(crtc, &ramp),
        );
        // Also after an error: a slow desktop may still do it, and then this
        // ramp must not count as the one before QUANT.
        let held = Held {
            base,
            color: *color,
            resets,
        };
        self.held.insert(output.to_owned(), held);
        Ok(result??)
    }
    /// Puts back a ramp that something else replaced, but does not keep
    /// fighting with an app that sets its own all the time.
    pub fn check(&mut self, output: &str) -> std::result::Result<(), Trouble> {
        let Some(crtc) = self.crtcs.find(output)? else {
            return Ok(());
        };
        let now = usable(self.crtcs.read(crtc)?);
        let Some(held) = self.held.get_mut(output) else {
            return Ok(());
        };
        if same(&now, &compose(&held.base, &held.color)) {
            return Ok(());
        }
        held.resets
            .retain(|t| t.elapsed() < Duration::from_secs(60));
        held.resets.push_back(Instant::now());
        let color = held.color;
        if held.resets.len() > 10 {
            self.held.remove(output);
            // Finds a foreign ramp, so it only forgets the step.
            guard::undo(&Self::key(output))?;
            return Err(Trouble::Contested);
        }
        self.set(output, Some(&color))
    }
    pub fn holds(&self, output: &str) -> bool {
        self.held.contains_key(output)
    }
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use std::sync::Mutex;

    /// The ramp on the screen, for the tests on a real desktop.
    pub fn shown(server: Server, output: &str) -> Ramp {
        let mut crtcs = server.open().unwrap();
        let crtc = crtcs.find(output).unwrap().unwrap();
        crtcs.read(crtc).unwrap()
    }

    /// One monitor, "A", on controller 0. Controller 1 is idle.
    static RAMPS: Mutex<Vec<Ramp>> = Mutex::new(Vec::new());
    static PLUGGED: Mutex<bool> = Mutex::new(true);
    pub struct Fake;
    impl Crtcs for Fake {
        fn find(&mut self, output: &str) -> Result<Option<u32>> {
            Ok((output == "A" && *PLUGGED.lock().unwrap()).then_some(0))
        }
        fn idle(&mut self) -> Result<Vec<u32>> {
            let plugged = *PLUGGED.lock().unwrap();
            Ok(if plugged { vec![1] } else { vec![0, 1] })
        }
        fn read(&mut self, crtc: u32) -> Result<Ramp> {
            Ok(RAMPS.lock().unwrap()[crtc as usize].clone())
        }
        fn write(&mut self, crtc: u32, ramp: &Ramp) -> Result<()> {
            assert!(
                ramp.iter().all(|c| c.len() > 1),
                "an empty ramp crashes mutter"
            );
            RAMPS.lock().unwrap()[crtc as usize] = ramp.clone();
            Ok(())
        }
    }
    fn vivid() -> Color {
        super::super::colour::preset(1)
    }
    fn warm() -> Ramp {
        let mut r = neutral();
        for v in &mut r[2] {
            *v = (*v as f64 * 0.7) as u16;
        }
        r
    }

    #[test]
    fn the_curves_are_laid_over_the_night_light() {
        let r = compose(&warm(), &vivid());
        assert_eq!(r[2][4095], warm()[2][4095]);
        assert!(r.iter().all(|c| c.windows(2).all(|w| w[0] <= w[1])));
        assert!(same(&compose(&warm(), &Color::default()), &warm()));
        assert!(!same(&r, &warm()));
    }

    #[test]
    fn odd_ramps_become_usable() {
        assert_eq!(usable(Default::default()), neutral());
        let long: Vec<u16> = (0..262145).map(|i| (i / 4).min(65535) as u16).collect();
        let short = usable([long.clone(), long.clone(), long]);
        assert_eq!(short[0].len(), 4096);
        assert!(same(&short, &neutral()));
        let small = [vec![0, 65535], vec![0, 65535], vec![0, 65535]];
        assert_eq!(usable(small.clone()), small);
    }

    // One test, because the pretended display is shared.
    #[test]
    fn a_step_puts_back_only_what_quant_set() {
        let show = |r: Ramp| *RAMPS.lock().unwrap() = vec![r, neutral()];
        let shown = || RAMPS.lock().unwrap()[0].clone();
        let dark = super::super::colour::preset(2);
        let step = Undo::new(Server::Fake, "A", &warm(), vec![vivid(), dark]);
        let text = serde_json::to_string(&step).unwrap();
        assert_eq!(serde_json::from_str::<Undo>(&text).unwrap(), step);
        // Killed before or after the last change, and run twice.
        for color in [vivid(), dark] {
            show(compose(&warm(), &color));
            step.run().unwrap();
            assert_eq!(shown(), warm());
            step.run().unwrap();
            assert_eq!(shown(), warm());
        }
        // Someone else set a ramp in the meantime.
        let mut other = neutral();
        other[0].iter_mut().for_each(|v| *v /= 2);
        show(other.clone());
        step.run().unwrap();
        assert_eq!(shown(), other);
        // The monitor was unplugged.
        show(compose(&warm(), &dark));
        *PLUGGED.lock().unwrap() = false;
        step.run().unwrap();
        *PLUGGED.lock().unwrap() = true;
        assert_eq!(shown(), warm());
    }
}
