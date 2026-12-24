//! Gamma ramps on GNOME Wayland sessions, through mutter's own D-Bus
//! interface. The ramp stays when the caller disconnects.
use super::ramps::{Crtcs, Ramp};
use quant::engine::{Result, err};
use std::collections::HashMap;
use zbus::{
    blocking::{Connection, Proxy, connection},
    zvariant::OwnedValue,
};

type Properties = HashMap<String, OwnedValue>;
type Crtc = (u32, i64, i32, i32, i32, i32, i32, u32, Vec<u32>, Properties);
type Output = (
    u32,
    i64,
    i32,
    Vec<u32>,
    String,
    Vec<u32>,
    Vec<u32>,
    Properties,
);
type Mode = (u32, i64, u32, u32, f64, u32);
type Resources = (u32, Vec<Crtc>, Vec<Output>, Vec<Mode>, i32, i32);

pub struct Mutter {
    bus: Connection,
    /// Numbers the state of the monitors; mutter refuses an old one.
    serial: u32,
    crtcs: Vec<u32>,
    /// Connector and its controller, -1 without one.
    outputs: Vec<(String, i32)>,
}
impl Mutter {
    pub fn connect() -> Result<Self> {
        let bus = connection::Builder::session()
            .and_then(|b| b.method_timeout(std::time::Duration::from_secs(10)).build())
            .map_err(err)?;
        let mut mutter = Self {
            bus,
            serial: 0,
            crtcs: Vec::new(),
            outputs: Vec::new(),
        };
        mutter.refresh()?;
        Ok(mutter)
    }
    fn proxy(&self) -> Result<Proxy<'static>> {
        Proxy::new(
            &self.bus,
            "org.gnome.Mutter.DisplayConfig",
            "/org/gnome/Mutter/DisplayConfig",
            "org.gnome.Mutter.DisplayConfig",
        )
        .map_err(err)
    }
    fn refresh(&mut self) -> Result<()> {
        let all: Resources = self.proxy()?.call("GetResources", &()).map_err(err)?;
        self.take(all);
        Ok(())
    }
    fn take(&mut self, (serial, crtcs, outputs, ..): Resources) {
        self.serial = serial;
        self.crtcs = crtcs.into_iter().map(|c| c.0).collect();
        self.outputs = outputs.into_iter().map(|o| (o.4, o.2)).collect();
    }
    /// Runs a call again when a monitor was plugged in just before it.
    fn retry<T>(&mut self, call: impl Fn(&Self) -> Result<T>) -> Result<T> {
        call(self).or_else(|_| {
            self.refresh()?;
            call(self)
        })
    }
}
fn driving(outputs: &[(String, i32)], name: &str) -> Option<u32> {
    let output = outputs.iter().find(|o| o.0 == name)?;
    u32::try_from(output.1).ok()
}
impl Crtcs for Mutter {
    fn find(&mut self, output: &str) -> Result<Option<u32>> {
        self.refresh()?;
        Ok(driving(&self.outputs, output))
    }
    fn idle(&mut self) -> Result<Vec<u32>> {
        self.refresh()?;
        let busy = |c: &u32| self.outputs.iter().any(|o| o.1 as i64 == *c as i64);
        Ok(self.crtcs.iter().copied().filter(|c| !busy(c)).collect())
    }
    fn read(&mut self, crtc: u32) -> Result<Ramp> {
        let (r, g, b) = self.retry(|m| {
            m.proxy()?
                .call("GetCrtcGamma", &(m.serial, crtc))
                .map_err(err)
        })?;
        Ok([r, g, b])
    }
    fn write(&mut self, crtc: u32, ramp: &Ramp) -> Result<()> {
        // mutter divides by the length.
        if ramp
            .iter()
            .any(|c| c.is_empty() || c.len() != ramp[0].len())
        {
            return Err("ramp".into());
        }
        let [r, g, b] = ramp;
        self.retry(|m| {
            m.proxy()?
                .call("SetCrtcGamma", &(m.serial, crtc, r, g, b))
                .map_err(err)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use zbus::zvariant::Type;

    #[test]
    fn reads_the_answer_of_mutter() {
        assert_eq!(
            Resources::SIGNATURE.to_string(),
            "(ua(uxiiiiiuaua{sv})a(uxiausauaua{sv})a(uxuudu)ii)"
        );
        let outputs = [("eDP-1".to_owned(), 2), ("DP-1".to_owned(), -1)];
        assert_eq!(driving(&outputs, "eDP-1"), Some(2));
        assert_eq!(driving(&outputs, "DP-1"), None);
        assert_eq!(driving(&outputs, "HDMI-1"), None);
    }
}
