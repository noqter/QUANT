//! The native panel under the menu bar icon.
use std::{
    ffi::{CStr, c_char, c_int, c_void},
    sync::OnceLock,
};

unsafe extern "C" {
    fn qm_bar_prepare(
        item: *mut c_void,
        logo: *const u8,
        size: c_int,
        read: extern "C" fn() -> *mut c_char,
        act: extern "C" fn(*const c_char, *const c_char, *const c_char),
    );
    fn qm_bar_toggle();
    fn strdup(s: *const c_char) -> *mut c_char;
}
type Read = fn() -> String;
type Act = fn(row: &str, action: &str, value: &str);
static CALLS: OnceLock<(Read, Act)> = OnceLock::new();

extern "C" fn read() -> *mut c_char {
    let page = CALLS.get().map(|c| c.0()).unwrap_or_default();
    // Native code frees it.
    unsafe { strdup(super::c(&page).as_ptr()) }
}
extern "C" fn act(row: *const c_char, action: *const c_char, value: *const c_char) {
    let text = |s| unsafe { CStr::from_ptr(s) }.to_string_lossy();
    if let Some(c) = CALLS.get() {
        c.1(&text(row), &text(action), &text(value))
    }
}
/// Gets the panel ready. `read` describes the page as JSON, `act` gets every change.
/// # Safety
/// `item` is an NSStatusItem that lives as long as QUANT.
pub unsafe fn under(item: *mut c_void, logo: &[u8], read_page: Read, change: Act) {
    let _ = CALLS.set((read_page, change));
    unsafe { qm_bar_prepare(item, logo.as_ptr(), logo.len() as _, read, act) }
}
/// Shows or hides the panel.
pub fn toggle() {
    unsafe { qm_bar_toggle() }
}
