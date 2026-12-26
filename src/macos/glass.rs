//! Liquid glass: a frosted backdrop behind the window. With "Reduce transparency"
//! on, macOS draws a plain colour instead.

/// Dark tint, then the app draws its own background over it. ABGR.
pub const TINT: u32 = 0x400E0B0B;

/// A window can change at any time, so nothing waits for a restart.
pub static READY: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(true);

/// Turns the frosted backdrop on or off. It can run at any time.
pub fn attach(hwnd: isize, on: bool) {
    quant::mac::window_glass(hwnd, on, TINT);
}
