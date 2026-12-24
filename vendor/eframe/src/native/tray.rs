//! QUANT: keeps the app running without a window, for its Linux tray icon.
//!
//! Wayland has no way to hide a window, so the window and its GL surface are
//! dropped and created again. The GL context, textures and app state stay.

use std::sync::{
    atomic::{AtomicBool, Ordering::SeqCst},
    Mutex,
};

use winit::event_loop::EventLoopProxy;

use super::winit_integration::UserEvent;

static PROXY: Mutex<Option<EventLoopProxy<UserEvent>>> = Mutex::new(None);
static HIDDEN: AtomicBool = AtomicBool::new(false);
static OPEN: AtomicBool = AtomicBool::new(false);
static QUIT: AtomicBool = AtomicBool::new(false);

pub(super) fn attach(proxy: EventLoopProxy<UserEvent>) {
    *PROXY.lock().unwrap() = Some(proxy);
}

fn wake() {
    if let Some(proxy) = &*PROXY.lock().unwrap() {
        proxy.send_event(UserEvent::Wake).ok();
    }
}

/// Close the window but keep the event loop. [`crate::App::background`] is
/// then called about once a second.
pub fn hide() {
    HIDDEN.store(true, SeqCst);
    wake();
}

/// Show the window again, or bring it to the user when it is already open.
pub fn open() {
    HIDDEN.store(false, SeqCst);
    OPEN.store(true, SeqCst);
    wake();
}

/// Save and exit, whether the window is open or not.
pub fn quit() {
    QUIT.store(true, SeqCst);
    wake();
}

/// Whether the window is closed to the tray.
pub fn hidden() -> bool {
    HIDDEN.load(SeqCst)
}

pub(super) fn take_open() -> bool {
    OPEN.swap(false, SeqCst)
}

pub(super) fn take_quit() -> bool {
    QUIT.swap(false, SeqCst)
}
