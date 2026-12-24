//! Liquid glass: a frosted backdrop behind the window.
//!
//! Windows 11 22H2 and later draw acrylic behind the client area. Older
//! versions fall back to the blur-behind effect of Windows 10. Without either
//! the window stays as it is, so the look never breaks the app.
use windows_sys::Win32::Foundation::HWND;
use windows_sys::Win32::Graphics::Dwm::*;

const DWMSBT_NONE: DWM_SYSTEMBACKDROP_TYPE = 0;

fn set(hwnd: HWND, attribute: DWMWINDOWATTRIBUTE, value: i32) -> bool {
    unsafe {
        DwmSetWindowAttribute(
            hwnd,
            attribute as u32,
            &value as *const i32 as *const std::ffi::c_void,
            std::mem::size_of::<i32>() as u32,
        ) == 0
    }
}

/// Turns the backdrop on or off. Call it once the window exists.
pub fn attach(hwnd: isize, on: bool) {
    let hwnd = hwnd as HWND;
    if !on {
        set(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, DWMSBT_NONE);
        return;
    }
    set(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, 1);
    if set(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, DWMSBT_TRANSIENTWINDOW) {
        return;
    }
    // Windows 10 has no backdrop attribute. Blur the desktop behind instead.
    unsafe {
        let mut blur: DWM_BLURBEHIND = std::mem::zeroed();
        blur.dwFlags = DWM_BB_ENABLE;
        blur.fEnable = 1;
        DwmEnableBlurBehindWindow(hwnd, &blur);
    }
}
