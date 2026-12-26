//! Entry point of the Linux build. The Windows application keeps its own
//! entry point in `main.rs`; there and on macOS this binary is an empty stub so that
//! `cargo check --all-targets` keeps working there.
#[cfg(not(any(windows, target_os = "macos")))]
#[path = "linux_app.rs"]
mod linux_app;
#[cfg(not(any(windows, target_os = "macos")))]
mod symbols;

#[cfg(not(any(windows, target_os = "macos")))]
fn main() -> eframe::Result {
    linux_app::run()
}

#[cfg(any(windows, target_os = "macos"))]
fn main() {}
