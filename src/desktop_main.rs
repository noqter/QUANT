#![cfg_attr(windows, windows_subsystem = "windows")]

// Keep platform-specific modules at the crate root for their crate:: paths.
// The macOS GUI is built separately by Swift. Cargo builds its CLI helper.
#[cfg(windows)]
include!("main.rs");
#[cfg(target_os = "linux")]
include!("linux_main.rs");
#[cfg(target_os = "macos")]
include!("mac_main.rs");
