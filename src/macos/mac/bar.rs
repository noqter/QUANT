//! The native panel under the menu bar icon.
use std::{
    ffi::{CStr, c_char, c_int, c_void},
    ptr::null_mut,
    sync::{
        OnceLock,
        atomic::{AtomicPtr, Ordering::SeqCst},
    },
};

unsafe extern "C" {
    fn qm_bar_toggle(
        item: *mut c_void,
        logo: *const u8,
        size: c_int,
        read: extern "C" fn() -> *mut c_char,
        act: extern "C" fn(*const c_char, *const c_char, *const c_char),
    );
    fn strdup(s: *const c_char) -> *mut c_char;
}
type Read = fn() -> String;
type Act = fn(row: &str, action: &str, value: &str);
static ITEM: AtomicPtr<c_void> = AtomicPtr::new(null_mut());
static CALLS: OnceLock<(Read, Act)> = OnceLock::new();

/// The NSStatusItem lives as long as QUANT.
pub fn under(item: *mut c_void) {
    ITEM.store(item, SeqCst)
}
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
/// Shows or hides the panel. `read` describes the page as JSON, `act` gets every change.
pub fn toggle(logo: &[u8], read_page: Read, change: Act) {
    let item = ITEM.load(SeqCst);
    if item.is_null() {
        return;
    }
    let _ = CALLS.set((read_page, change));
    unsafe { qm_bar_toggle(item, logo.as_ptr(), logo.len() as _, read, act) }
}
