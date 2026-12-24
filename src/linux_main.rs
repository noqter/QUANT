//! Entry point of the Linux build. The Windows application keeps its own
//! entry point in `main.rs`; on Windows this binary is an empty stub so that
//! `cargo check --all-targets` keeps working there.
#[cfg(not(windows))]
#[path = "linux_app.rs"]
mod linux_app;
#[cfg(not(windows))]
mod symbols;

#[cfg(not(windows))]
fn main() -> eframe::Result {
    linux_app::run()
}

#[cfg(windows)]
fn main() {}
