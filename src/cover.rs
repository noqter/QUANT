//! Anti screen share. A full-screen cover window that Windows shows on the
//! monitor but hands to every capture path as an empty (black) surface.
//!
//! `SetWindowDisplayAffinity` works only for a window owned by the calling
//! process, so this covers the whole screen with a QUANT window instead of
//! touching other apps.
//!
//! The cover is invisible for the user: it is a layered window, painted in the
//! colour key, so the desktop shows through it. Mouse clicks pass through it to
//! the apps below. F6, the QUANT panel or the tray turns it off.

use quant::engine::Result;
use std::{
    sync::{
        atomic::{AtomicBool, Ordering::SeqCst},
        mpsc,
    },
    thread,
    time::Duration,
};
use windows_sys::Win32::{
    Foundation::{HWND, LPARAM, LRESULT, RECT, WPARAM},
    Graphics::Gdi::{
        BeginPaint, CreateSolidBrush, DeleteObject, EndPaint, FillRect, PAINTSTRUCT,
    },
    System::LibraryLoader::GetModuleHandleW,
    UI::{
        Input::KeyboardAndMouse::{RegisterHotKey, UnregisterHotKey, VK_F6},
        WindowsAndMessaging::*,
    },
};

static ACTIVE: AtomicBool = AtomicBool::new(false);
static STOP: AtomicBool = AtomicBool::new(false);
const TIMER: usize = 1;
const HOTKEY: i32 = 1;
/// The colour the user sees through. Any pixel of this colour is a hole.
const KEY: u32 = 0x0003_0201;

#[derive(Default)]
pub struct Panel {
    pub message: String,
}

/// True while the cover window is open.
pub fn active() -> bool {
    ACTIVE.load(SeqCst)
}

/// Shows the cover on every monitor. The call returns when the window is up.
pub fn show(_en: bool) -> Result<()> {
    if ACTIVE.swap(true, SeqCst) {
        return Err("active".into());
    }
    STOP.store(false, SeqCst);
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        if let Err(e) = run(&tx) {
            let _ = tx.send(Err(e));
        }
        ACTIVE.store(false, SeqCst);
    });
    match rx.recv_timeout(Duration::from_secs(5)) {
        Ok(Ok(())) => Ok(()),
        Ok(Err(e)) => Err(e),
        Err(_) => {
            STOP.store(true, SeqCst);
            Err("window".into())
        }
    }
}

/// Asks the open cover to close itself. F6 does the same.
pub fn hide() {
    STOP.store(true, SeqCst);
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn run(tx: &mpsc::Sender<Result<()>>) -> Result<()> {
    unsafe {
        let instance = GetModuleHandleW(std::ptr::null());
        if instance.is_null() {
            return Err("window".into());
        }
        let class = wide("QUANT_COVER");
        let mut wc = WNDCLASSW::default();
        wc.lpfnWndProc = Some(wndproc);
        wc.hInstance = instance;
        wc.hCursor = LoadCursorW(std::ptr::null_mut(), IDC_ARROW);
        wc.lpszClassName = class.as_ptr();
        RegisterClassW(&wc);
        let (x, y) = (
            GetSystemMetrics(SM_XVIRTUALSCREEN),
            GetSystemMetrics(SM_YVIRTUALSCREEN),
        );
        let (w, h) = (
            GetSystemMetrics(SM_CXVIRTUALSCREEN),
            GetSystemMetrics(SM_CYVIRTUALSCREEN),
        );
        // The layered style with a colour key keeps the desktop visible. Mouse
        // clicks and focus stay with the apps below.
        let hwnd = CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
            class.as_ptr(),
            std::ptr::null(),
            WS_POPUP | WS_VISIBLE,
            x,
            y,
            w,
            h,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            instance,
            std::ptr::null(),
        );
        if hwnd.is_null() {
            return Err("window".into());
        }
        // Windows refuses the affinity for a window that is already layered, so
        // the affinity comes first and the layered style after it.
        if SetWindowDisplayAffinity(hwnd, WDA_MONITOR) == 0 {
            DestroyWindow(hwnd);
            return Err("capture".into());
        }
        let style = GetWindowLongPtrW(hwnd, GWL_EXSTYLE)
            | (WS_EX_LAYERED | WS_EX_TRANSPARENT) as isize;
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, style);
        SetLayeredWindowAttributes(hwnd, KEY, 0, LWA_COLORKEY);
        ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        // The cover never gets the focus, so F6 is a global key while it is on.
        RegisterHotKey(hwnd, HOTKEY, 0, VK_F6 as u32);
        SetTimer(hwnd, TIMER, 200, None);
        if tx.send(Ok(())).is_err() {
            STOP.store(true, SeqCst);
        }
        let mut msg = MSG::default();
        while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    Ok(())
}

unsafe extern "system" fn wndproc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    unsafe {
        match msg {
            WM_PAINT => {
                paint(hwnd);
                0
            }
            WM_ERASEBKGND => 1,
            WM_TIMER => {
                if STOP.load(SeqCst) {
                    DestroyWindow(hwnd);
                }
                0
            }
            WM_HOTKEY if wp as i32 == HOTKEY => {
                DestroyWindow(hwnd);
                0
            }
            WM_DESTROY => {
                UnregisterHotKey(hwnd, HOTKEY);
                PostQuitMessage(0);
                0
            }
            _ => DefWindowProcW(hwnd, msg, wp, lp),
        }
    }
}

/// Fills the window with the colour key, so the user sees the desktop and a
/// capture of this window is black.
fn paint(hwnd: HWND) {
    let mut ps = PAINTSTRUCT::default();
    unsafe {
        let dc = BeginPaint(hwnd, &mut ps);
        let mut area = RECT::default();
        GetClientRect(hwnd, &mut area);
        let brush = CreateSolidBrush(KEY);
        FillRect(dc, &area, brush);
        DeleteObject(brush as _);
        EndPaint(hwnd, &ps);
    }
}

#[test]
fn text_is_null_terminated_for_windows() {
    assert_eq!(wide("Ab"), vec![65, 98, 0]);
    assert_eq!(wide(""), vec![0]);
}
