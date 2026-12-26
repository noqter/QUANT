//! Anti screen share. A black window over every display that people do not notice:
//! it shows a live picture of the desktop in a layer that macOS keeps out of every
//! capture. Screenshots, recordings and screen sharing get only the black window.
//!
//! Mouse clicks pass through it to the apps below. F6, the QUANT panel or the tray
//! turns it off.
use super::*;
use quant::mac;

#[derive(Default)]
pub struct Panel {
    pub message: String,
}

/// True while the cover is on.
pub fn active() -> bool {
    mac::cover_active()
}

/// Shows the cover on every display. It appears with the first live picture, so a
/// later failure comes as a warning.
pub fn show(app: &AppHandle) -> Result<()> {
    if active() {
        return Ok(());
    }
    if !mac::allowed(mac::Permission::Screen, true) {
        return Err("captureDenied".into());
    }
    let app = app.clone();
    mac::cover_show(move |result| {
        if let Err(e) = result {
            let _ = app.emit("capture-warning", e);
        }
        app.ctx.request_repaint();
    });
    Ok(())
}

/// Closes the cover. F6 does the same.
pub fn hide() {
    mac::cover_hide()
}
