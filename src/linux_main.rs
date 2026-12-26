// Entry point of the Linux build. Other targets skip the Linux modules
// so that `cargo check --all-targets` works everywhere.
#[cfg(target_os = "linux")]
#[path = "linux_app.rs"]
mod linux_app;
#[cfg(target_os = "linux")]
mod symbols;

#[cfg(target_os = "linux")]
fn main() -> eframe::Result {
    linux_app::run()
}

#[cfg(not(target_os = "linux"))]
fn main() {}
