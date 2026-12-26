//! Entry point of the macOS build. The Windows application keeps its own entry
//! point in `main.rs`; elsewhere this binary is an empty stub so that
//! `cargo check --all-targets` keeps working there.
#[cfg(target_os = "macos")]
#[path = "macos/app.rs"]
mod app;

#[cfg(target_os = "macos")]
fn main() -> eframe::Result {
    app::main()
}

#[cfg(not(target_os = "macos"))]
fn main() {}
