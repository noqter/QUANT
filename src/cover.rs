//! Anti screen share. A full-screen cover window that Windows shows on the
//! monitor but hands to every capture path as an empty (black) surface.
//!
//! `SetWindowDisplayAffinity` works only for a window owned by the calling
//! process, so this covers the whole screen with a QUANT window instead of
//! touching other apps. Escape or F6 closes it.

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
        BeginPaint, CreateSolidBrush, DEFAULT_GUI_FONT, DT_CENTER, DT_SINGLELINE, DT_VCENTER,
        DeleteObject, DrawTextW, EndPaint, FillRect, GetStockObject, PAINTSTRUCT, SelectObject,
        SetBkMode, SetTextColor, TRANSPARENT,
    },
    System::LibraryLoader::GetModuleHandleW,
    UI::{
        Input::KeyboardAndMouse::{VK_ESCAPE, VK_F6},
        WindowsAndMessaging::*,
    },
};

static ACTIVE: AtomicBool = AtomicBool::new(false);
static STOP: AtomicBool = AtomicBool::new(false);
static EN: AtomicBool = AtomicBool::new(false);
const TIMER: usize = 1;

#[derive(Default)]
pub struct Panel {
    pub message: String,
}

/// True while the cover window is open.
pub fn active() -> bool {
    ACTIVE.load(SeqCst)
}

/// Shows the cover on every monitor. The call returns when the window is up.
pub fn show(en: bool) -> Result<()> {
    if ACTIVE.swap(true, SeqCst) {
        return Err("active".into());
    }
    STOP.store(false, SeqCst);
    EN.store(en, SeqCst);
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

/// Asks the open cover to close itself. Esc and F6 do the same.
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
        wc.style = CS_HREDRAW | CS_VREDRAW;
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
        let hwnd = CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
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
        // The monitor draws the cover. Everything that captures the desktop
        // gets the same area with no content, which is black.
        if SetWindowDisplayAffinity(hwnd, WDA_MONITOR) == 0 {
            DestroyWindow(hwnd);
            return Err("capture".into());
        }
        ShowWindow(hwnd, SW_SHOW);
        SetForegroundWindow(hwnd);
        SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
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
            // The cover is not the focused app, so the stop keys are checked here.
            WM_TIMER => {
                if STOP.load(SeqCst) {
                    DestroyWindow(hwnd);
                }
                0
            }
            WM_KEYDOWN | WM_SYSKEYDOWN if wp as u16 == VK_ESCAPE || wp as u16 == VK_F6 => {
                DestroyWindow(hwnd);
                0
            }
            // A click also closes it, so the user never gets stuck behind the cover.
            WM_LBUTTONDOWN | WM_RBUTTONDOWN | WM_MBUTTONDOWN => {
                DestroyWindow(hwnd);
                0
            }
            WM_DESTROY => {
                PostQuitMessage(0);
                0
            }
            _ => DefWindowProcW(hwnd, msg, wp, lp),
        }
    }
}

fn paint(hwnd: HWND) {
    let mut ps = PAINTSTRUCT::default();
    unsafe {
        let dc = BeginPaint(hwnd, &mut ps);
        let mut area = RECT::default();
        GetClientRect(hwnd, &mut area);
        let brush = CreateSolidBrush(0x0016_1a1c);
        FillRect(dc, &area, brush);
        DeleteObject(brush as _);
        let old = SelectObject(dc, GetStockObject(DEFAULT_GUI_FONT));
        SetBkMode(dc, TRANSPARENT as i32);
        let lines = if EN.load(SeqCst) {
            [
                "QUANT · anti screen share",
                "Screenshots, recordings and screen shares of this screen get black.",
                "Press Esc or F6, or click, to turn the cover off.",
            ]
        } else {
            [
                "QUANT · krytí obrazovky",
                "Snímky, záznamy a sdílení obrazovky dostanou černou.",
                "Krytí vypneš klávesou Esc, F6 nebo kliknutím.",
            ]
        };
        let mid = area.top + (area.bottom - area.top) / 2;
        for (i, line) in lines.iter().enumerate() {
            let mut r = RECT {
                left: area.left + 40,
                right: area.right - 40,
                top: mid - 70 + 46 * i as i32,
                bottom: mid - 24 + 46 * i as i32,
            };
            SetTextColor(dc, if i == 0 { 0x0049_e05a } else { 0x00c8_cccc });
            let text = wide(line);
            DrawTextW(
                dc,
                text.as_ptr(),
                -1,
                &mut r,
                DT_CENTER | DT_SINGLELINE | DT_VCENTER,
            );
        }
        SelectObject(dc, old);
        EndPaint(hwnd, &ps);
    }
}

#[test]
fn text_is_null_terminated_for_windows() {
    assert_eq!(wide("Ab"), vec![65, 98, 0]);
    assert_eq!(wide(""), vec![0]);
}
