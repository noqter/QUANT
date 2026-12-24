//! Tray icon through StatusNotifierItem, which Waybar, KDE Plasma and most
//! panels show. GNOME needs the AppIndicator extension.
//!
//! Closing the window only hides it while a panel really shows the icon. If
//! that panel goes away the window comes back, so it can never get lost.
use super::tr;
use ksni::{
    OfflineReason,
    blocking::{Handle, TrayMethods},
    menu::{MenuItem, StandardItem},
};
use quant::system;
use std::{
    fs,
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering::SeqCst},
    },
    thread,
    time::{Duration, Instant},
};

/// A panel that restarts, for example with a new theme, is back well within
/// this time.
const GRACE: Duration = Duration::from_secs(10);
const WATCHER: &str = "org.kde.StatusNotifierWatcher";

struct Icon {
    en: bool,
    folder: PathBuf,
    order: Box<dyn Fn(usize) + Send>,
    registered: Arc<AtomicBool>,
}

/// The white logo on a dark plate, so that it also shows on a light panel.
fn pixels() -> ksni::Icon {
    const SIZE: u32 = 64;
    let logo = super::logo();
    let logo = image::RgbaImage::from_raw(logo.width, logo.height, logo.rgba).unwrap();
    let mark = image::imageops::resize(
        &logo,
        SIZE * 3 / 4,
        SIZE * 3 / 4,
        image::imageops::FilterType::CatmullRom,
    );
    let (half, radius) = (SIZE as f32 / 2., SIZE as f32 / 4.);
    let mut icon = image::RgbaImage::from_fn(SIZE, SIZE, |x, y| {
        let edge = |v: u32| ((v as f32 + 0.5 - half).abs() - half + radius).max(0.);
        let cover = (radius + 0.5 - edge(x).hypot(edge(y))).clamp(0., 1.);
        let [r, g, b, _] = super::PANEL.to_array();
        image::Rgba([r, g, b, (cover * 255.) as u8])
    });
    image::imageops::overlay(&mut icon, &mark, SIZE as i64 / 8, SIZE as i64 / 8);
    let mut data = icon.into_raw();
    // RGBA to ARGB in network byte order.
    data.chunks_exact_mut(4).for_each(|p| p.rotate_right(1));
    ksni::Icon {
        width: SIZE as i32,
        height: SIZE as i32,
        data,
    }
}

impl Icon {
    fn item(&self, cs: &'static str, eng: &'static str, run: fn(&mut Self)) -> MenuItem<Self> {
        StandardItem {
            label: tr(self.en, cs, eng).into(),
            activate: Box::new(run),
            ..Default::default()
        }
        .into()
    }
}
impl ksni::Tray for Icon {
    fn id(&self) -> String {
        "quant-linux".into()
    }
    fn title(&self) -> String {
        "QUANT".into()
    }
    fn icon_pixmap(&self) -> Vec<ksni::Icon> {
        vec![pixels()]
    }
    fn tool_tip(&self) -> ksni::ToolTip {
        ksni::ToolTip {
            title: "QUANT".into(),
            ..Default::default()
        }
    }
    fn activate(&mut self, _x: i32, _y: i32) {
        eframe::tray::open();
    }
    /// The Windows menu without "Switch size", which has no Linux counterpart.
    fn menu(&self) -> Vec<MenuItem<Self>> {
        vec![
            self.item("Otevřít", "Open", |_| eframe::tray::open()),
            self.item("Uložit klip", "Save clip", |t| (t.order)(2)),
            self.item("Snímek obrazovky", "Screenshot", |t| {
                // Without the menu in the picture.
                thread::sleep(Duration::from_millis(300));
                (t.order)(3)
            }),
            self.item("Výsledky", "Output", |t| {
                let _ = fs::create_dir_all(&t.folder);
                if system::explore(&t.folder, false).is_err() {
                    eframe::tray::open();
                }
            }),
            self.item("Ukončit", "Quit", |_| eframe::tray::quit()),
        ]
    }
    fn watcher_online(&self) {
        self.registered.store(true, SeqCst);
    }
    fn watcher_offline(&self, _: OfflineReason) -> bool {
        self.registered.store(false, SeqCst);
        true
    }
}

/// Whether a panel draws tray icons at all. The watcher service can run
/// without one.
fn host(bus: &zbus::blocking::Connection) -> bool {
    zbus::blocking::proxy::Builder::<zbus::blocking::Proxy>::new(bus)
        .destination(WATCHER)
        .and_then(|p| p.path("/StatusNotifierWatcher")?.interface(WATCHER))
        // A cached value would outlive the panel.
        .and_then(|p| p.cache_properties(zbus::proxy::CacheProperties::No).build())
        .and_then(|p| p.get_property("IsStatusNotifierHostRegistered"))
        .unwrap_or(false)
}

/// Decides when a hidden window has to come back.
#[derive(Default)]
struct Watchdog(Option<Instant>);
impl Watchdog {
    fn lost(&mut self, shown: bool, hidden: bool, now: Instant) -> bool {
        if shown || !hidden {
            self.0 = None;
            return false;
        }
        now - *self.0.get_or_insert(now) >= GRACE
    }
}

pub struct Tray {
    shown: Arc<AtomicBool>,
    handle: Arc<std::sync::Mutex<Option<Handle<Icon>>>>,
    now: (bool, PathBuf),
}
impl Tray {
    /// `order` receives an index into `screen::ACTIONS`.
    pub fn new(en: bool, folder: &Path, order: impl Fn(usize) + Send + 'static) -> Self {
        let shown = Arc::new(AtomicBool::new(false));
        let handle = Arc::new(std::sync::Mutex::new(None));
        let tray = Self {
            shown: shown.clone(),
            handle: handle.clone(),
            now: (en, folder.to_owned()),
        };
        if cfg!(test) {
            return tray;
        }
        // ksni only reports a failure, or the recovery from one.
        let registered = Arc::new(AtomicBool::new(true));
        let icon = Icon {
            en,
            folder: folder.to_owned(),
            order: Box::new(order),
            registered: registered.clone(),
        };
        // D-Bus can be slow or missing, so none of this runs on the UI thread.
        thread::spawn(move || {
            let Ok(bus) = zbus::blocking::connection::Builder::session()
                .and_then(|b| b.method_timeout(Duration::from_secs(2)).build())
            else {
                return;
            };
            // The panel may start later than QUANT.
            let Ok(h) = icon.assume_sni_available(true).spawn() else {
                return;
            };
            *handle.lock().unwrap() = Some(h);
            let mut watchdog = Watchdog::default();
            loop {
                let now = registered.load(SeqCst) && host(&bus);
                shown.store(now, SeqCst);
                if watchdog.lost(now, eframe::tray::hidden(), Instant::now()) {
                    eframe::tray::open();
                }
                thread::sleep(Duration::from_secs(2));
            }
        });
        tray
    }

    /// Whether the user can see the icon, and so get a hidden window back.
    pub fn shown(&self) -> bool {
        self.shown.load(SeqCst)
    }

    pub fn sync(&mut self, en: bool, folder: &Path) {
        if (self.now.0, self.now.1.as_path()) == (en, folder) {
            return;
        }
        let handle = self.handle.lock().unwrap().clone();
        if let Some(h) = handle {
            self.now = (en, folder.to_owned());
            let folder = folder.to_owned();
            h.update(|t| {
                t.en = en;
                t.folder = folder;
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ksni::Tray as _;
    use std::sync::mpsc;

    fn icon(en: bool) -> (Icon, mpsc::Receiver<usize>) {
        let (tx, rx) = mpsc::channel();
        let icon = Icon {
            en,
            folder: "/tmp".into(),
            order: Box::new(move |i| tx.send(i).unwrap()),
            registered: Arc::new(AtomicBool::new(false)),
        };
        (icon, rx)
    }
    fn labels(t: &Icon) -> Vec<String> {
        t.menu()
            .into_iter()
            .map(|m| match m {
                MenuItem::Standard(s) => s.label,
                _ => panic!("only plain items"),
            })
            .collect()
    }

    #[test]
    fn menu_matches_windows() {
        let (mut t, rx) = icon(true);
        assert_eq!(
            labels(&t),
            ["Open", "Save clip", "Screenshot", "Output", "Quit"]
        );
        for (i, action) in [(1, "clip"), (2, "screenshot")] {
            let MenuItem::Standard(item) = t.menu().remove(i) else {
                panic!()
            };
            (item.activate)(&mut t);
            assert_eq!(super::super::screen::ACTIONS[rx.recv().unwrap()], action);
        }
        assert_eq!(labels(&icon(false).0)[0], "Otevřít");
    }

    #[test]
    fn icon_is_argb_with_a_plate() {
        let icon = pixels();
        let at = |x: i32, y: i32| &icon.data[((y * icon.width + x) * 4) as usize..][..4];
        assert_eq!(icon.data.len(), (icon.width * icon.height * 4) as usize);
        assert_eq!(at(0, 0)[0], 0, "clear corner");
        let [r, g, b, _] = super::super::PANEL.to_array();
        assert_eq!(at(2, icon.height / 2), [255, r, g, b]);
        assert_eq!(at(icon.width / 2, icon.height / 2), [255; 4]);
    }

    #[test]
    fn hidden_window_returns_only_after_the_panel_stays_away() {
        let (mut w, t) = (Watchdog::default(), Instant::now());
        let at = |s| t + Duration::from_secs(s);
        assert!(!w.lost(false, true, at(0)));
        assert!(!w.lost(false, true, at(8)));
        assert!(!w.lost(true, true, at(9)), "the panel is back");
        assert!(!w.lost(false, true, at(12)));
        assert!(w.lost(false, true, at(22)));
        assert!(!w.lost(false, false, at(40)), "the window is open");
    }
}
