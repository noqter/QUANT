//! Safe calls into the Objective-C layer in `src/native`.
use crate::engine::{Result, err};
use std::{
    ffi::{CStr, CString, c_char, c_int, c_void},
    os::unix::ffi::{OsStrExt, OsStringExt},
    path::{Path, PathBuf},
    ptr::{null, null_mut},
};

pub mod audio;
pub mod bar;
pub mod microphone;
pub mod capture;
pub mod player;
pub mod tools;

/// Global coordinates in points, origin at the top left of the main display.
/// `right` and `bottom` are the first points outside.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct RECT {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct POINT {
    pub x: i32,
    pub y: i32,
}
#[repr(C)]
struct RawDisplay {
    rect: RECT,
    work: RECT,
    id: u32,
    width: u32,
    height: u32,
    scale: f32,
    name: [c_char; 128],
    uuid: [c_char; 40],
}
#[repr(C)]
struct RawWindow {
    rect: RECT,
    id: u32,
    pid: i32,
    layer: i32,
    alpha: f32,
    title: [c_char; 256],
    owner: [c_char; 128],
}
#[repr(C)]
struct RawLabel {
    rect: RECT,
    back: u32,
    color: u32,
    size: f32,
    alpha: f32,
    lines: bool,
    captured: bool,
}
#[repr(C)]
struct RawPick {
    area: [f64; 4],
    card: [f64; 2],
    lens: [u8; 900],
    size: [c_char; 48],
    color: [c_char; 48],
}
type Data = *mut c_void;

unsafe extern "C" {
    fn qm_displays(out: *mut RawDisplay, cap: c_int) -> c_int;
    fn qm_windows(out: *mut RawWindow, cap: c_int) -> c_int;
    fn qm_reduce_motion() -> bool;
    fn qm_app_name(pid: c_int) -> *mut c_char;
    fn qm_activate(pid: c_int) -> bool;
    fn qm_allowed(kind: c_int, ask: bool) -> bool;
    fn qm_undecided(kind: c_int) -> bool;
    fn qm_tile(title: *const c_char, note: *const c_char, later: *const c_char);
    fn qm_tile_open() -> bool;
    fn qm_tile_at(x: i32, y: i32);
    fn qm_clipboard_count() -> i64;
    fn qm_window_of(view: Data) -> isize;
    fn qm_responsible(pid: c_int) -> c_int;
    fn qm_window_attach(h: isize, resize: extern "C" fn(Data, bool), data: Data);
    fn qm_on_open(open: extern "C" fn(Data), data: Data);
    fn qm_ask_open();
    fn qm_window_show(h: isize, on: bool);
    fn qm_window_state(h: isize) -> c_int;
    fn qm_window_zoomed(h: isize) -> bool;
    fn qm_window_zoom(h: isize);
    fn qm_window_number(h: isize) -> u32;
    fn qm_window_glass(h: isize, on: bool, tint: u32);
    fn qm_window_drag();
    fn qm_key_char(code: u16) -> u32;
    fn qm_key_down(key: c_int) -> bool;
    fn qm_button_down(button: c_int) -> bool;
    fn qm_modifiers() -> u64;
    fn qm_cursor(x: *mut f64, y: *mut f64) -> bool;
    fn qm_click(button: c_int, x: f64, y: f64, clicks: c_int);
    fn qm_move_by(dx: f64, dy: f64);
    fn qm_warp(x: f64, y: f64);
    fn qm_scroll(lines: c_int);
    fn qm_key(key: c_int);
    fn qm_type(units: *const u16, count: c_int);
    fn qm_media_key(key: c_int);
    fn qm_watch(report: extern "C" fn(Data, c_int, c_int, u64) -> bool, data: Data, swallow: bool) -> bool;
    fn qm_label_new() -> Data;
    fn qm_label_show(h: Data, text: *const c_char, look: RawLabel);
    fn qm_label_hide(h: Data);
    fn qm_label_free(h: Data);
    fn qm_cover_active() -> bool;
    fn qm_cover_hide();
    fn qm_cover_show(done: extern "C" fn(Data, *const c_char), data: Data);
    fn qm_pick_open(ids: *const u32, pixels: *const *const u8, sizes: *const c_int, count: c_int, accent: u32, report: extern "C" fn(Data, c_int, f64, f64, c_int, *mut RawPick), data: Data) -> Data;
    fn qm_pick_close(h: Data);
    fn qm_display_add(id: *mut u32) -> Data;
    fn qm_display_remove(display: Data);
    fn qm_grab(id: u32, area: RECT, limit: c_int, cursor: bool, w: *mut c_int, h: *mut c_int) -> *mut u8;
    fn qm_free(p: *mut c_void);
    fn qm_foreground(rgba: *const u8, w: c_int, h: c_int, error: *mut *mut c_char) -> *mut u8;
    fn qm_ocr(rgba: *const u8, w: c_int, h: c_int, lang: *const c_char, error: *mut *mut c_char) -> *mut c_char;
    fn qm_pdf_pages(path: *const c_char) -> c_int;
    fn qm_pdf_draw(path: *const c_char, page: c_int, limit: c_int, w: *mut c_int, h: *mut c_int) -> *mut u8;
    fn qm_trash(path: *const c_char) -> bool;
    fn qm_copy_files(paths: *const *const c_char, count: c_int) -> bool;
    fn qm_games() -> *mut c_char;
}

/// Text of a fixed size C buffer.
fn text(buffer: &[c_char]) -> String {
    let bytes: Vec<u8> = buffer.iter().take_while(|&&b| b != 0).map(|&b| b as u8).collect();
    String::from_utf8_lossy(&bytes).into_owned()
}
/// Text for the native side. A NUL byte cannot be passed, so the text ends there.
pub fn c(text: &str) -> CString {
    CString::new(text.split('\0').next().unwrap_or_default()).unwrap_or_default()
}
pub fn c_path(path: &Path) -> Result<CString> {
    CString::new(path.as_os_str().as_bytes()).map_err(err)
}
/// Takes over a string allocated by the native side.
pub(crate) fn take(p: *mut c_char) -> Option<String> {
    if p.is_null() {
        return None;
    }
    unsafe {
        let text = CStr::from_ptr(p).to_string_lossy().into_owned();
        qm_free(p.cast());
        Some(text)
    }
}
/// Takes over bytes allocated by the native side.
pub(crate) fn take_bytes(p: *mut u8, len: usize) -> Option<Vec<u8>> {
    if p.is_null() {
        return None;
    }
    unsafe {
        let bytes = std::slice::from_raw_parts(p, len).to_vec();
        qm_free(p.cast());
        Some(bytes)
    }
}

/// Reads text in the picture. `lang` is a language code or "auto".
pub fn ocr(img: &image::RgbaImage, lang: &str) -> Result<String> {
    let mut error = null_mut();
    let text = unsafe { qm_ocr(img.as_ptr(), img.width() as _, img.height() as _, c(lang).as_ptr(), &mut error) };
    take(text).ok_or_else(|| take(error).unwrap_or_else(|| "Vision".into()))
}
/// How much each pixel belongs to the main objects. None when there is nothing in front.
pub fn foreground(img: &image::RgbaImage) -> Result<Option<image::GrayImage>> {
    let (w, h, mut error) = (img.width(), img.height(), null_mut());
    let mask = unsafe { qm_foreground(img.as_ptr(), w as _, h as _, &mut error) };
    match (take_bytes(mask, w as usize * h as usize), take(error)) {
        (Some(mask), _) => Ok(image::GrayImage::from_raw(w, h, mask)),
        (None, Some(reason)) => Err(reason),
        (None, None) => Ok(None),
    }
}
/// Page count of a PDF. None when it cannot be opened or needs a password.
pub fn pdf_pages(path: &Path) -> Option<u32> {
    let path = c_path(path).ok()?;
    u32::try_from(unsafe { qm_pdf_pages(path.as_ptr()) }).ok()
}
/// Draws a page so that its longer side has `limit` pixels.
pub fn pdf_draw(path: &Path, page: u32, limit: u32) -> Option<image::RgbaImage> {
    let path = c_path(path).ok()?;
    let (mut w, mut h) = (0, 0);
    let data = unsafe { qm_pdf_draw(path.as_ptr(), page as _, limit as _, &mut w, &mut h) };
    let bytes = take_bytes(data, w as usize * h as usize * 4)?;
    image::RgbaImage::from_raw(w as _, h as _, bytes)
}
pub(crate) fn trash(path: &Path) -> bool {
    c_path(path).is_ok_and(|p| unsafe { qm_trash(p.as_ptr()) })
}
pub(crate) fn copy_files(paths: &[PathBuf]) -> bool {
    let Ok(names) = paths.iter().map(|p| c_path(p)).collect::<Result<Vec<_>>>() else {
        return false;
    };
    let list: Vec<_> = names.iter().map(|n| n.as_ptr()).collect();
    unsafe { qm_copy_files(list.as_ptr(), list.len() as _) }
}
pub(crate) fn games() -> Vec<String> {
    take(unsafe { qm_games() }).unwrap_or_default().lines().map(str::to_lowercase).collect()
}

// ---- Displays, windows and processes ----

#[derive(Clone, Debug)]
pub struct Display {
    pub rect: RECT,
    /// Without the menu bar and the Dock. The same as `rect` off the main thread.
    pub work: RECT,
    pub id: u32,
    /// Real pixels.
    pub width: u32,
    pub height: u32,
    /// Pixels per point.
    pub scale: f32,
    /// Empty off the main thread.
    pub name: String,
    /// Stays the same after the display is unplugged and plugged in again.
    pub uuid: String,
}
/// Active displays, the main one first.
pub fn displays() -> Vec<Display> {
    let mut raw: Vec<RawDisplay> = Vec::with_capacity(16);
    unsafe {
        let n = qm_displays(raw.as_mut_ptr(), 16);
        raw.set_len(n as _);
    }
    raw.iter()
        .map(|d| Display {
            rect: d.rect,
            work: d.work,
            id: d.id,
            width: d.width,
            height: d.height,
            scale: d.scale,
            name: text(&d.name),
            uuid: text(&d.uuid),
        })
        .collect()
}
#[derive(Clone, Debug)]
pub struct Window {
    pub rect: RECT,
    pub id: u32,
    pub pid: u32,
    /// 0 for ordinary windows. Menus, the Dock and overlays are higher.
    pub layer: i32,
    pub alpha: f32,
    /// Empty without the Screen Recording permission.
    pub title: String,
    pub owner: String,
}
/// Everything on the screen from front to back.
pub fn windows() -> Vec<Window> {
    const CAP: usize = 512;
    let mut raw: Vec<RawWindow> = Vec::with_capacity(CAP);
    unsafe {
        let n = qm_windows(raw.as_mut_ptr(), CAP as _);
        raw.set_len(n as _);
    }
    raw.iter()
        .map(|w| Window {
            rect: w.rect,
            id: w.id,
            pid: w.pid as _,
            layer: w.layer,
            alpha: w.alpha,
            title: text(&w.title),
            owner: text(&w.owner),
        })
        .collect()
}
/// The ordinary window in front, usually of the active app.
pub fn front() -> Option<Window> {
    windows().into_iter().find(|w| w.layer == 0 && w.alpha > 0.)
}
/// Path of the program behind a process.
pub fn exe(pid: u32) -> Option<PathBuf> {
    let mut path = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    let n = unsafe { libc::proc_pidpath(pid as _, path.as_mut_ptr().cast(), path.len() as _) };
    path.truncate(usize::try_from(n).ok().filter(|&n| n > 0)?);
    Some(std::ffi::OsString::from_vec(path).into())
}
/// Running processes that have a readable program path.
pub fn processes() -> Vec<(u32, PathBuf)> {
    let mut pids = vec![0i32; 8192];
    let n = unsafe { libc::proc_listallpids(pids.as_mut_ptr().cast(), (pids.len() * 4) as _) };
    pids.truncate(n.max(0) as _);
    pids.iter().filter_map(|&pid| Some((pid as u32, exe(pid as u32)?))).collect()
}
/// The app that a helper process or a service works for.
pub fn responsible(pid: u32) -> u32 {
    unsafe { qm_responsible(pid as _) as _ }
}
/// The name people know the app by. None for a process without windows.
pub fn app_name(pid: u32) -> Option<String> {
    take(unsafe { qm_app_name(pid as _) })
}
pub fn activate(pid: u32) -> bool {
    unsafe { qm_activate(pid as _) }
}
pub fn reduce_motion() -> bool {
    unsafe { qm_reduce_motion() }
}
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Permission {
    Screen,
    /// Clicks and keys sent to other apps.
    Accessibility,
    /// Keys and buttons pressed in other apps.
    Input,
    Microphone,
    /// The sound of other apps.
    Audio,
}
/// `ask` lets macOS show its own prompt when nobody has decided yet.
pub fn allowed(what: Permission, ask: bool) -> bool {
    unsafe { qm_allowed(what as _, ask) }
}
/// Nobody decided yet and macOS asks in a dialog of its own, not in System Settings.
pub fn undecided(what: Permission) -> bool {
    unsafe { qm_undecided(what as _) }
}
/// Shows the icon of QUANT, to be dragged into a list in System Settings. None hides it.
pub fn tile(words: Option<[&str; 3]>) {
    match words {
        Some(words) => {
            let [title, note, later] = words.map(c);
            unsafe { qm_tile(title.as_ptr(), note.as_ptr(), later.as_ptr()) }
        }
        None => unsafe { qm_tile(null(), null(), null()) },
    }
}
/// False after "Not now".
pub fn tile_open() -> bool {
    unsafe { qm_tile_open() }
}
/// Keeps the tile next to the window of System Settings, so it covers no button there.
pub fn tile_follow() {
    let ours = |w: &Window| w.layer == 0 && exe(w.pid).is_some_and(|p| p.ends_with("System Settings"));
    let Some(settings) = windows().into_iter().find(ours).map(|w| w.rect) else { return };
    let (x, y) = ((settings.left + settings.right) / 2, (settings.top + settings.bottom) / 2);
    let inside = |r: &RECT| (r.left..r.right).contains(&x) && (r.top..r.bottom).contains(&y);
    if let Some(screen) = displays().into_iter().map(|d| d.rect).find(inside) {
        let (x, y) = beside(settings, screen);
        unsafe { qm_tile_at(x, y) }
    }
}
/// The top left corner of the tile (248 x 272) on the side with room.
fn beside(settings: RECT, screen: RECT) -> (i32, i32) {
    const W: i32 = 248;
    // macOS asks for the password in the middle of the screen. That place stays free as well.
    let middle = (screen.left + screen.right) / 2;
    let right = (settings.right + 16).max(middle + 180);
    let left = (settings.left - 16).min(middle - 180) - W;
    let x = if right + W <= screen.right {
        right
    } else if left >= screen.left || settings.left - screen.left > screen.right - settings.right {
        left.max(screen.left)
    } else {
        screen.right - W
    };
    (x, (settings.top + settings.bottom - 272) / 2)
}
/// How many times something was copied. Reading this never asks the user.
pub fn clipboard_count() -> i64 {
    unsafe { qm_clipboard_count() }
}

// ---- The main window. A handle of 0 means that there is none. ----

/// # Safety
/// The view must be a living NSView.
pub unsafe fn window_of(view: Data) -> isize {
    unsafe { qm_window_of(view) }
}
/// Rounds the corners and reports when a drag at the edges starts and ends.
pub fn window_attach(h: isize, resize: impl Fn(bool) + 'static) {
    extern "C" fn call(data: Data, active: bool) {
        unsafe { (*data.cast::<Box<dyn Fn(bool)>>())(active) }
    }
    let f: Box<Box<dyn Fn(bool)>> = Box::new(Box::new(resize));
    unsafe { qm_window_attach(h, call, Box::into_raw(f).cast()) }
}
/// A click in the Dock, or QUANT started again.
pub fn on_open(open: impl Fn() + 'static) {
    extern "C" fn call(data: Data) {
        unsafe { (*data.cast::<Box<dyn Fn()>>())() }
    }
    let f: Box<Box<dyn Fn()>> = Box::new(Box::new(open));
    unsafe { qm_on_open(call, Box::into_raw(f).cast()) }
}
/// Asks the running QUANT to show its window.
pub fn ask_open() {
    unsafe { qm_ask_open() }
}
pub fn window_show(h: isize, on: bool) {
    if h != 0 {
        unsafe { qm_window_show(h, on) }
    }
}
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum WindowState {
    Hidden,
    Minimized,
    Visible,
}
/// Only on the main thread.
pub fn window_state(h: isize) -> WindowState {
    match if h == 0 { 0 } else { unsafe { qm_window_state(h) } } {
        0 => WindowState::Hidden,
        1 => WindowState::Minimized,
        _ => WindowState::Visible,
    }
}
/// Only on the main thread.
pub fn window_maximized(h: isize) -> bool {
    h != 0 && unsafe { qm_window_zoomed(h) }
}
/// Maximizes the window or gives it its size back. Never send
/// `ViewportCommand::Maximized` on macOS, the window would lose its glass.
pub fn window_zoom(h: isize) {
    if h != 0 {
        unsafe { qm_window_zoom(h) }
    }
}
/// The id of the window in `windows()` and in captures.
pub fn window_number(h: isize) -> u32 {
    if h == 0 { 0 } else { unsafe { qm_window_number(h) } }
}
/// `tint` is 0xAABBGGRR.
/// What a key types in the current keyboard layout. Known only on the main thread.
pub fn key_char(code: u16) -> Option<char> {
    char::from_u32(unsafe { qm_key_char(code) }).filter(|c| *c != '\0')
}
/// Moves the window under the mouse until the button is released.
pub fn window_drag() {
    unsafe { qm_window_drag() }
}
pub fn window_glass(h: isize, on: bool, tint: u32) {
    if h != 0 {
        unsafe { qm_window_glass(h, on, tint) }
    }
}

// ---- Keys and mouse ----

/// `key` is a macOS virtual key code (kVK_*).
pub fn key_down(key: u16) -> bool {
    unsafe { qm_key_down(key as _) }
}
/// 0 left, 1 right, 2 middle, 3 and 4 side buttons.
pub fn button_down(button: u8) -> bool {
    unsafe { qm_button_down(button as _) }
}
/// Held modifiers: 1 Control, 2 Option, 4 Shift, 8 Command.
pub fn modifiers() -> u8 {
    modifier_bits(unsafe { qm_modifiers() })
}
fn modifier_bits(flags: u64) -> u8 {
    [(0x40000, 1), (0x80000, 2), (0x20000, 4), (0x100000, 8)]
        .iter()
        .filter(|(mask, _)| flags & mask != 0)
        .map(|(_, bit)| bit)
        .sum()
}
pub fn cursor() -> POINT {
    let (mut x, mut y) = (0., 0.);
    unsafe { qm_cursor(&mut x, &mut y) };
    POINT { x: x.floor() as _, y: y.floor() as _ }
}
/// Clicks `button` (0 left, 1 right, 2 middle) in place, `clicks` times in a row.
pub fn click(button: u8, at: POINT, clicks: u8) {
    unsafe { qm_click(button as _, at.x as _, at.y as _, clicks as _) }
}
pub fn move_by(dx: f64, dy: f64) {
    unsafe { qm_move_by(dx, dy) }
}
pub fn move_to(x: f64, y: f64) {
    unsafe { qm_warp(x, y) }
}
/// Positive scrolls up.
pub fn scroll(lines: i32) {
    unsafe { qm_scroll(lines) }
}
/// Presses and releases a virtual key without modifiers.
pub fn key(key: u16) {
    unsafe { qm_key(key as _) }
}
pub fn type_text(text: &str) {
    // macOS cuts one event after 20 units. Keep surrogate pairs together.
    let mut units = Vec::with_capacity(20);
    for ch in text.chars() {
        if units.len() + ch.len_utf16() > 20 {
            unsafe { qm_type(units.as_ptr(), units.len() as _) };
            units.clear();
        }
        units.extend_from_slice(ch.encode_utf16(&mut [0; 2]));
    }
    if !units.is_empty() {
        unsafe { qm_type(units.as_ptr(), units.len() as _) }
    }
}
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum MediaKey {
    VolumeUp = 0,
    VolumeDown = 1,
    Mute = 7,
    Play = 16,
    Next = 17,
    Previous = 18,
}
pub fn media_key(key: MediaKey) {
    unsafe { qm_media_key(key as _) }
}
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Input {
    Key { code: u16, down: bool },
    /// 0 left, 1 right, 2 middle, 3 and 4 side buttons.
    Button { number: u8, down: bool },
    /// Positive is up.
    Wheel(i32),
}
/// Reports keys and buttons of all apps on this thread for the life of the
/// process. The second value holds the modifiers. True from `report` keeps the
/// event from other apps, only with `swallow`. False when macOS does not allow it.
pub fn watch(swallow: bool, mut report: impl FnMut(Input, u8) -> bool) -> bool {
    extern "C" fn call(data: Data, kind: c_int, code: c_int, flags: u64) -> bool {
        let input = match kind {
            0 | 1 => Input::Key { code: code as _, down: kind == 0 },
            2 | 3 => Input::Button { number: code as _, down: kind == 2 },
            _ => Input::Wheel(code),
        };
        unsafe { (*data.cast::<&mut dyn FnMut(Input, u8) -> bool>())(input, modifier_bits(flags)) }
    }
    let mut f: &mut dyn FnMut(Input, u8) -> bool = &mut report;
    unsafe { qm_watch(call, (&mut f as *mut &mut dyn FnMut(Input, u8) -> bool).cast(), swallow) }
}

// ---- Overlays ----

/// A line of text above all apps. Clicks go through it.
pub struct Label(Data);
unsafe impl Send for Label {}
unsafe impl Sync for Label {}
pub struct LabelLook {
    pub rect: RECT,
    /// 0xRRGGBB
    pub back: u32,
    pub color: u32,
    pub size: f32,
    pub alpha: f32,
    /// Several lines instead of one cut line.
    pub lines: bool,
    /// Recordings and screen sharing show it too.
    pub captured: bool,
}
impl Label {
    #[allow(clippy::new_without_default)]
    pub fn new() -> Self {
        Self(unsafe { qm_label_new() })
    }
    pub fn show(&self, text: &str, look: &LabelLook) {
        let look = RawLabel {
            rect: look.rect,
            back: look.back,
            color: look.color,
            size: look.size,
            alpha: look.alpha,
            lines: look.lines,
            captured: look.captured,
        };
        unsafe { qm_label_show(self.0, c(text).as_ptr(), look) }
    }
    pub fn hide(&self) {
        unsafe { qm_label_hide(self.0) }
    }
}
impl Drop for Label {
    fn drop(&mut self) {
        unsafe { qm_label_free(self.0) }
    }
}
/// Captures get a black screen while people see the desktop. F6 ends it.
pub fn cover_show(done: impl FnOnce(Result<()>) + Send + 'static) {
    type Done = Box<dyn FnOnce(Result<()>) + Send>;
    extern "C" fn call(data: Data, error: *const c_char) {
        let done = unsafe { Box::from_raw(data.cast::<Done>()) };
        done(if error.is_null() {
            Ok(())
        } else {
            Err(unsafe { CStr::from_ptr(error) }.to_string_lossy().into_owned())
        });
    }
    let done: Box<Done> = Box::new(Box::new(done));
    unsafe { qm_cover_show(call, Box::into_raw(done).cast()) }
}
pub fn cover_hide() {
    unsafe { qm_cover_hide() }
}
pub fn cover_active() -> bool {
    unsafe { qm_cover_active() }
}
/// A picture of an area on one display, its longer side at most `limit` pixels.
/// Takes tens of milliseconds, so call it from a worker thread.
pub fn grab(display: u32, area: RECT, limit: u32, cursor: bool) -> Option<image::RgbaImage> {
    let (mut w, mut h) = (0, 0);
    let data = unsafe { qm_grab(display, area, limit as _, cursor, &mut w, &mut h) };
    let bytes = take_bytes(data, w as usize * h as usize * 4)?;
    image::RgbaImage::from_raw(w as _, h as _, bytes)
}

/// An extra display that macOS treats like a connected monitor. Dropping it unplugs it.
pub struct VirtualDisplay {
    pub id: u32,
    raw: Data,
}
unsafe impl Send for VirtualDisplay {}
impl VirtualDisplay {
    pub fn new() -> Option<Self> {
        let mut id = 0;
        let raw = unsafe { qm_display_add(&mut id) };
        (!raw.is_null()).then_some(Self { id, raw })
    }
}
impl Drop for VirtualDisplay {
    fn drop(&mut self) {
        unsafe { qm_display_remove(self.raw) }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Pick {
    Move,
    Press,
    Release,
    Cancel,
    Key(u16),
}
/// What the picker draws. Coordinates are global points.
pub struct PickView {
    /// x, y, width and height of the part that stays bright.
    pub area: [f64; 4],
    /// Top left corner of the magnifier.
    pub card: [f64; 2],
    /// 15 × 15 RGBA pixels around the cursor.
    pub lens: [u8; 900],
    pub size: String,
    pub color: String,
}
/// Covers each display with its frozen picture until `event` returns None. The
/// events come on the main thread, so call this from another one.
pub fn pick(screens: &[(u32, &image::RgbaImage)], accent: u32, event: impl FnMut(Pick, f64, f64) -> Option<PickView> + Send) {
    type State<'a> = (Box<dyn FnMut(Pick, f64, f64) -> Option<PickView> + Send + 'a>, std::sync::mpsc::Sender<()>);
    extern "C" fn call(data: Data, kind: c_int, x: f64, y: f64, key: c_int, out: *mut RawPick) {
        let (event, done) = unsafe { &mut *data.cast::<State>() };
        let what = match kind {
            0 => Pick::Move,
            1 => Pick::Press,
            2 => Pick::Release,
            3 => Pick::Cancel,
            _ => Pick::Key(key as _),
        };
        let Some(view) = event(what, x, y) else {
            let _ = done.send(());
            return;
        };
        let out = unsafe { &mut *out };
        (out.area, out.card, out.lens) = (view.area, view.card, view.lens);
        for (to, from) in [(&mut out.size, view.size), (&mut out.color, view.color)] {
            to.fill(0);
            for (t, f) in to[..47].iter_mut().zip(from.bytes()) {
                *t = f as _;
            }
        }
    }
    let ids: Vec<u32> = screens.iter().map(|s| s.0).collect();
    let pixels: Vec<*const u8> = screens.iter().map(|s| s.1.as_ptr()).collect();
    let sizes: Vec<c_int> = screens.iter().flat_map(|s| [s.1.width() as _, s.1.height() as _]).collect();
    let (tx, rx) = std::sync::mpsc::channel();
    let mut state: Box<State> = Box::new((Box::new(event), tx));
    unsafe {
        let h = qm_pick_open(ids.as_ptr(), pixels.as_ptr(), sizes.as_ptr(), ids.len() as _, accent, call, (&mut *state as *mut State).cast());
        let _ = rx.recv();
        qm_pick_close(h);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    #[ignore = "Adds a real display for a second"]
    fn a_virtual_display_comes_and_goes() {
        let count = displays().len();
        let added = VirtualDisplay::new().unwrap();
        std::thread::sleep(std::time::Duration::from_millis(800));
        // No scale here: without the event loop of an app macOS does not tell the new mode.
        let all = displays();
        assert!(all.len() == count + 1 && all.iter().any(|d| d.id == added.id));
        drop(added);
        std::thread::sleep(std::time::Duration::from_millis(1500));
        assert_eq!(displays().len(), count);
    }
    #[test]
    fn displays_and_processes_are_listed() {
        let all = displays();
        assert!(!all.is_empty());
        for d in &all {
            assert!(d.rect.right > d.rect.left && d.scale >= 1. && !d.uuid.is_empty(), "{d:?}");
            assert_eq!(((d.rect.right - d.rect.left) as f32 * d.scale).round() as u32, d.width);
        }
        let me = std::process::id();
        assert_eq!(exe(me), std::env::current_exe().ok().and_then(|p| p.canonicalize().ok()));
        assert!(processes().iter().any(|(pid, _)| *pid == me));
    }
    #[test]
    fn the_tile_leaves_system_settings_free() {
        let screen = |left, right| RECT { left, top: 0, right, bottom: 900 };
        let window = |left| RECT { left, top: 100, right: left + 720, bottom: 760 };
        for s in [screen(0, 1280), screen(0, 1440), screen(-1920, 0), screen(1440, 4000)] {
            let (width, middle) = (s.right - s.left, (s.left + s.right) / 2);
            for left in [0, (width - 720) / 2, width - 720] {
                let w = window(s.left + left);
                let (x, y) = beside(w, s);
                assert!(x >= s.left && x + 248 <= s.right && y == 294, "{w:?} {x}");
                assert!(x >= w.right || x + 248 <= w.left, "{w:?} {x}");
                assert!(x >= middle + 180 || x + 248 <= middle - 180, "{w:?} {x}");
            }
        }
        // Without room on both sides it stays on the screen.
        assert_eq!(beside(window(152), screen(0, 1024)).0, 1024 - 248);
    }
    #[test]
    fn modifiers_keep_their_order() {
        assert_eq!(modifier_bits(0x40000 | 0x20000), 5);
        assert_eq!(modifier_bits(0x80000 | 0x100000 | 0x10000), 10);
    }
}
