//! Liquid glass: a frosted backdrop behind the window.
//!
//! `SetWindowCompositionAttribute` with the acrylic policy blurs the desktop
//! behind the window. It works on Windows 10 and 11, on undecorated windows.
//! With transparency effects off, Windows draws the plain tint instead.
use windows_sys::Win32::Foundation::HWND;

/// The window was created as transparent.
pub static READY: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

#[repr(C)]
struct AccentPolicy {
    state: i32,
    flags: i32,
    /// ABGR with the alpha in the top byte.
    color: u32,
    animation: i32,
}

#[repr(C)]
struct CompositionData {
    attribute: i32,
    data: *mut std::ffi::c_void,
    size: usize,
}

const WCA_ACCENT_POLICY: i32 = 19;
const ACCENT_DISABLED: i32 = 0;
const ACCENT_ENABLE_BLURBEHIND: i32 = 3;
const ACCENT_ENABLE_ACRYLICBLURBEHIND: i32 = 4;
/// Dark tint, then the app draws its own background over it.
pub const TINT: u32 = 0x400E0B0B;
/// The tint at the highest blur strength.
const TINT_DENSE: u32 = 0x9E0E0B0B;

/// The tint for a blur strength, from 0 to 100. Windows keeps the radius of its
/// blur. A stronger setting makes the tint denser, so the desktop behind the
/// window looks more smeared and less readable.
pub fn tint(blur: u8) -> u32 {
    let from = TINT >> 24;
    let to = TINT_DENSE >> 24;
    let a = from + (to - from) * blur.min(100) as u32 / 100;
    (a << 24) | (TINT & 0x00FF_FFFF)
}

type SetComposition = unsafe extern "system" fn(HWND, *mut CompositionData) -> i32;

fn set_composition() -> Option<SetComposition> {
    use windows_sys::Win32::System::LibraryLoader::{GetModuleHandleW, GetProcAddress};
    const DLL: &[u16] = &[117, 115, 101, 114, 51, 50, 46, 100, 108, 108, 0];
    const NAME: &[u8] = b"SetWindowCompositionAttribute\0";
    unsafe {
        let user32 = GetModuleHandleW(DLL.as_ptr());
        if user32.is_null() {
            return None;
        }
        let proc = GetProcAddress(user32, NAME.as_ptr())?;
        Some(std::mem::transmute(proc))
    }
}

fn apply(hwnd: HWND, state: i32, color: u32) -> bool {
    let Some(set) = set_composition() else {
        return false;
    };
    let mut policy = AccentPolicy {
        state,
        flags: 2,
        color,
        animation: if state == ACCENT_DISABLED { 0 } else { 1 },
    };
    let mut data = CompositionData {
        attribute: WCA_ACCENT_POLICY,
        data: &mut policy as *mut AccentPolicy as *mut std::ffi::c_void,
        size: std::mem::size_of::<AccentPolicy>(),
    };
    unsafe { set(hwnd, &mut data) != 0 }
}

/// Turns the frosted backdrop on or off, at a blur strength from 0 to 100.
/// It can run at any time.
pub fn attach(hwnd: isize, on: bool, blur: u8) {
    if hwnd == 0 {
        return;
    }
    let hwnd = hwnd as HWND;
    if !on {
        apply(hwnd, ACCENT_DISABLED, TINT);
        return;
    }
    let color = tint(blur);
    if !apply(hwnd, ACCENT_ENABLE_ACRYLICBLURBEHIND, color) {
        apply(hwnd, ACCENT_ENABLE_BLURBEHIND, color);
    }
}
