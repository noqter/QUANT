//! Translated captions floating above other windows, like `overlay.rs` on
//! Windows. Clicks go through them and they never take the keyboard.
//!
//! Linux has no way to keep a window out of screenshots, so the caption stays
//! outside the area being read. When that area leaves no free strip, the
//! caption is painted over in the captured picture before OCR sees it.
use quant::engine::Result;
use std::{
    cell::Cell,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering::SeqCst},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

#[path = "caption_text.rs"]
mod text;
#[path = "caption_wayland.rs"]
mod wayland;
#[path = "caption_x11.rs"]
mod x11;

/// Rectangle in desktop coordinates: logical ones on Wayland, pixels on X11.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Area {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Screen {
    pub name: String,
    pub area: Area,
    /// Pixels per desktop unit. Always 1 on X11.
    pub scale: f64,
}

/// Premultiplied pixels, 4 bytes each: blue, green, red, alpha.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Picture {
    pub width: u32,
    pub height: u32,
    pub data: Vec<u8>,
}

/// One caption on screen. Everything runs on the caption's own thread.
trait Surface {
    fn screens(&mut self) -> Result<Vec<Screen>>;
    /// `slot` is the space reserved for captions and keeps its size between
    /// calls. `at` lies inside it and is where the picture belongs.
    fn show(&mut self, screen: &Screen, slot: Area, at: Area, picture: &Picture) -> Result<()>;
    fn hide(&mut self) -> Result<()>;
    /// Handles waiting events without blocking, about ten times a second.
    fn pump(&mut self) -> Result<()>;
}

impl Area {
    fn right(&self) -> f64 {
        self.x + self.w
    }

    fn bottom(&self) -> f64 {
        self.y + self.h
    }

    fn overlap(&self, other: &Self) -> f64 {
        let w = self.right().min(other.right()) - self.x.max(other.x);
        let h = self.bottom().min(other.bottom()) - self.y.max(other.y);
        w.max(0.) * h.max(0.)
    }

    fn grown(&self, by: f64) -> Self {
        Self {
            x: self.x - by,
            y: self.y - by,
            w: self.w + 2. * by,
            h: self.h + 2. * by,
        }
    }
}

/// Where captions go: `slot` never moves while the screens stay the same, so
/// the part of a screenshot that can hold a caption is always known.
#[derive(Clone, Debug, PartialEq)]
struct Spot {
    screen: Screen,
    slot: Area,
    /// Shorter captions stick to the bottom edge of the slot, not the top.
    low: bool,
    letter: f64,
    /// The slot as a part of the whole desktop, 0 to 1.
    part: Area,
    /// No strip was free: text under captions can't be read.
    over: bool,
}

/// Free room asked for around the slot, against rounding and soft edges.
const ROOM: f64 = 4.;

impl Spot {
    /// `region` is the part of the desktop being read, 0 to 1, and `picture`
    /// the size of the screenshot it was selected in. None when the screenshot
    /// can't be the whole desktop: the caption's place in it would be a guess.
    fn find(screens: &[Screen], region: Area, picture: (u32, u32)) -> Option<Self> {
        let (left, top) = screens.iter().fold((f64::MAX, f64::MAX), |(x, y), s| {
            (x.min(s.area.x), y.min(s.area.y))
        });
        let (right, bottom) = screens.iter().fold((f64::MIN, f64::MIN), |(x, y), s| {
            (x.max(s.area.right()), y.max(s.area.bottom()))
        });
        let (w, h) = (right - left, bottom - top);
        let shape = picture.0 as f64 / picture.1 as f64 * h / w;
        if !(0.98..1.02).contains(&shape) {
            return None;
        }
        let read = Area {
            x: left + region.x * w,
            y: top + region.y * h,
            w: region.w * w,
            h: region.h * h,
        };
        let screen = screens
            .iter()
            .max_by(|a, b| a.area.overlap(&read).total_cmp(&b.area.overlap(&read)))?
            .clone();
        let on = screen.area;
        let letter = (on.h / 45.).clamp(18., 48.).round();
        let height = text::tallest(letter).ceil();
        let width = (letter * 36.).min(on.w - 32.).floor();
        if width < letter * 6. || height > on.h / 2. {
            return None;
        }
        let edge = (letter * 2.5).min((on.h - height) / 2.);
        let slot = |y: f64| Area {
            x: (on.x + (on.w - width) / 2.).round(),
            y: y.round(),
            w: width,
            h: height,
        };
        // Subtitles belong at the bottom. Next to the text comes last because
        // it covers more of what is going on there.
        let places = [
            (slot(on.bottom() - height - edge), true),
            (slot(on.y + edge), false),
            (slot(read.bottom() + 3. * ROOM), false),
            (slot(read.y - height - 3. * ROOM), true),
        ];
        let (slot, low) = places
            .iter()
            .find(|(slot, _)| {
                slot.y >= on.y
                    && slot.bottom() <= on.bottom()
                    && slot.grown(ROOM).overlap(&read) == 0.
            })
            .copied()
            // Everything is being read. Films and games have their own
            // subtitles at the bottom, so give up the top instead.
            .unwrap_or(places[1]);
        let seen = slot.grown(ROOM);
        Some(Self {
            screen,
            slot,
            low,
            letter,
            part: Area {
                x: (seen.x - left) / w,
                y: (seen.y - top) / h,
                w: seen.w / w,
                h: seen.h / h,
            },
            over: seen.overlap(&read) > 0.,
        })
    }

    fn at(&self, picture: &Picture) -> Area {
        let w = (picture.width as f64 / self.screen.scale).min(self.slot.w);
        let h = (picture.height as f64 / self.screen.scale).min(self.slot.h);
        Area {
            x: self.slot.x + ((self.slot.w - w) / 2.).floor(),
            y: self.slot.y + if self.low { self.slot.h - h } else { 0. },
            w,
            h,
        }
    }
}

/// Fills part of a screenshot with the colour around it.
fn paint_over(img: &mut image::RgbImage, part: Area) {
    let (w, h) = (img.width() as f64, img.height() as f64);
    let x = (part.x * w).floor().clamp(0., w) as u32..(part.right() * w).ceil().clamp(0., w) as u32;
    let y =
        (part.y * h).floor().clamp(0., h) as u32..(part.bottom() * h).ceil().clamp(0., h) as u32;
    if x.is_empty() || y.is_empty() {
        return;
    }
    let mut sum = [0u64; 3];
    let mut n = 0;
    let sides = [
        y.start.checked_sub(1),
        Some(y.end).filter(|y| *y < img.height()),
    ];
    for row in sides.into_iter().flatten() {
        for column in x.clone() {
            for (sum, c) in sum.iter_mut().zip(img.get_pixel(column, row).0) {
                *sum += c as u64;
            }
            n += 1;
        }
    }
    let fill = image::Rgb(sum.map(|c| (c / n.max(1)) as u8));
    for row in y {
        for column in x.clone() {
            img.put_pixel(column, row, fill);
        }
    }
}

/// What the panel should say about the caption.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Problem {
    /// Neither layer-shell nor an X server to draw on.
    Desktop,
    /// The screens no longer match the screenshot the area was picked in.
    Screens,
    /// The caption hides part of the area being read.
    Over,
}

enum Order {
    Show(String),
    /// Answered once the caption matches the current screens, with how many
    /// times it has moved so far.
    Check(mpsc::Sender<u64>),
}

#[derive(Default)]
struct Shared {
    /// Where captions can be in a screenshot, newest first. The second one may
    /// still be in a picture taken while the screens changed.
    places: [Option<Area>; 2],
    problem: Option<Problem>,
}

/// Runs the caption on its own thread, so slow OCR neither delays closing it
/// nor lets another window stay on top of it.
pub struct Caption {
    orders: mpsc::Sender<Order>,
    shared: Arc<Mutex<Shared>>,
    moves: Cell<Option<u64>>,
}

impl Caption {
    /// `region` and `picture` as in [`Spot::find`]. Closes when `active` turns
    /// false or the value is dropped.
    pub fn start(region: Area, picture: (u32, u32), active: Arc<AtomicBool>) -> Self {
        let shared = Arc::new(Mutex::new(Shared::default()));
        let (orders, inbox) = mpsc::channel();
        let state = shared.clone();
        thread::spawn(move || run(open, region, picture, &active, &inbox, &state));
        Self {
            orders,
            shared,
            moves: Cell::new(None),
        }
    }

    /// An empty text hides the caption.
    pub fn show(&self, text: &str) {
        let _ = self.orders.send(Order::Show(text.to_owned()));
    }

    pub fn problem(&self) -> Option<Problem> {
        self.shared.lock().unwrap().problem
    }

    /// Keeps the caption from being read as new text. `region` is what will be
    /// cut out of `img`, a screenshot of the whole desktop. False when the
    /// screens changed around the time it was taken: the caption may be
    /// anywhere in it, so take another one.
    pub fn clean(&self, img: &mut image::RgbImage, region: Area) -> bool {
        let (answer, moves) = mpsc::channel();
        let _ = self.orders.send(Order::Check(answer));
        // No answer means the caption is still opening or already gone.
        if let Ok(moves) = moves.recv_timeout(Duration::from_secs(2))
            && self
                .moves
                .replace(Some(moves))
                .is_some_and(|old| old != moves)
        {
            return false;
        }
        self.cover(img, region);
        true
    }

    fn cover(&self, img: &mut image::RgbImage, region: Area) {
        let places = self.shared.lock().unwrap().places;
        for part in places.into_iter().flatten() {
            if part.overlap(&region) > 0. {
                paint_over(img, part);
            }
        }
    }
}

fn open() -> Result<Box<dyn Surface>> {
    // Layer-shell first: an X window can't cover a Wayland one everywhere.
    wayland::Layer::open()
        .map(|s| Box::new(s) as Box<dyn Surface>)
        .or_else(|_| x11::Window::open().map(|s| Box::new(s) as Box<dyn Surface>))
}

fn run(
    open: impl Fn() -> Result<Box<dyn Surface>>,
    region: Area,
    picture: (u32, u32),
    active: &AtomicBool,
    orders: &mpsc::Receiver<Order>,
    shared: &Mutex<Shared>,
) {
    const RETRY: Duration = Duration::from_secs(1);
    let mut surface: Option<Box<dyn Surface>> = None;
    let mut painter = None;
    let mut spot: Option<Spot> = None;
    let mut text = String::new();
    let mut opened: Option<Instant> = None;
    let mut moves = 0;
    while active.load(SeqCst) {
        let mut draw = false;
        let mut asked = Vec::new();
        let pause = Duration::from_millis(if opened.is_some() { 80 } else { 0 });
        match orders.recv_timeout(pause) {
            Ok(first) => {
                for order in std::iter::once(first).chain(orders.try_iter()) {
                    match order {
                        Order::Show(new) => {
                            draw |= new != text;
                            text = new;
                        }
                        Order::Check(answer) => asked.push(answer),
                    }
                }
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }
        let step = (|| -> Result<()> {
            if surface.is_none() {
                if opened.is_some_and(|t| t.elapsed() < RETRY) {
                    return Ok(());
                }
                opened = Some(Instant::now());
                surface = Some(open()?);
                spot = None;
            }
            let surface = surface.as_mut().unwrap();
            surface.pump()?;
            let found = Spot::find(&surface.screens()?, region, picture);
            let problem = match &found {
                None => Some(Problem::Screens),
                Some(spot) => spot.over.then_some(Problem::Over),
            };
            if found != spot {
                if let Some(new) = &found {
                    let mut shared = shared.lock().unwrap();
                    shared.places = [Some(new.part), shared.places[0]];
                }
                moves += 1;
                draw = true;
                spot = found;
            }
            shared.lock().unwrap().problem = problem;
            if !draw || !active.load(SeqCst) {
                return Ok(());
            }
            let ready = spot.as_ref().and_then(|spot| {
                let picture = painter.get_or_insert_with(text::Painter::new).paint(
                    &text,
                    spot.letter,
                    spot.slot.w,
                    spot.screen.scale,
                )?;
                Some((spot, picture))
            });
            match ready {
                Some((spot, picture)) => {
                    surface.show(&spot.screen, spot.slot, spot.at(&picture), &picture)
                }
                None => surface.hide(),
            }
        })();
        if step.is_err() {
            // The compositor may be restarting. Opening again is tried later.
            surface = None;
            spot = None;
            shared.lock().unwrap().problem = Some(Problem::Desktop);
        }
        for answer in asked {
            let _ = answer.send(moves);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn screen(x: f64, y: f64, w: f64, h: f64, scale: f64) -> Screen {
        Screen {
            name: format!("{x},{y}"),
            area: Area { x, y, w, h },
            scale,
        }
    }

    fn part(x: f64, y: f64, w: f64, h: f64) -> Area {
        Area { x, y, w, h }
    }

    #[test]
    fn captions_stay_outside_the_area_being_read() {
        let laptop = [screen(0., 0., 1440., 900., 2.)];
        for (region, low) in [
            (part(0.1, 0.1, 0.8, 0.3), true),   // bottom of the screen
            (part(0.1, 0.8, 0.8, 0.15), false), // top of the screen
            (part(0., 0.05, 1., 0.75), true),   // bottom, barely
        ] {
            let spot = Spot::find(&laptop, region, (2880, 1800)).unwrap();
            assert_eq!(spot.low, low, "{region:?}");
            assert_eq!(spot.part.overlap(&region), 0., "{region:?}");
            assert_eq!(
                spot.slot.overlap(&laptop[0].area),
                spot.slot.w * spot.slot.h
            );
        }
    }

    #[test]
    fn captions_follow_the_screen_being_read() {
        // A second screen left of and above the first one, at another scale.
        let two = [
            screen(0., 0., 1920., 1080., 1.),
            screen(-1280., -200., 1280., 720., 1.5),
        ];
        let picture = (3200, 1280);
        let left = Spot::find(&two, part(0.05, 0.1, 0.3, 0.1), picture).unwrap();
        assert_eq!(left.screen, two[1]);
        assert_eq!(left.slot.overlap(&two[1].area), left.slot.w * left.slot.h);
        let right = Spot::find(&two, part(0.5, 0.3, 0.4, 0.2), picture).unwrap();
        assert_eq!(right.screen, two[0]);
        // The first screen starts 1280 of 3200 in from the left.
        assert!(right.part.x > 0.4 && right.part.right() < 1.);
    }

    #[test]
    fn a_screenshot_of_something_else_gets_no_caption() {
        let one = [screen(0., 0., 1920., 1080., 1.)];
        assert!(Spot::find(&one, part(0., 0., 1., 1.), (3840, 1080)).is_none());
        assert!(Spot::find(&one, part(0., 0., 1., 1.), (0, 0)).is_none());
        assert!(Spot::find(&[], part(0., 0., 1., 1.), (1920, 1080)).is_none());
    }

    #[test]
    fn a_caption_inside_the_area_is_painted_over() {
        let one = [screen(0., 0., 1920., 1080., 1.)];
        let whole = part(0., 0., 1., 1.);
        let spot = Spot::find(&one, whole, (1920, 1080)).unwrap();
        assert!(spot.over && !spot.low);
        let (tx, _rx) = mpsc::channel();
        let caption = Caption {
            orders: tx,
            moves: Cell::new(None),
            shared: Arc::new(Mutex::new(Shared {
                places: [Some(spot.part), None],
                problem: None,
            })),
        };
        let page = image::Rgb([40, 90, 160]);
        // Portals may return a screenshot at another scale.
        let mut img = image::RgbImage::from_pixel(1280, 720, page);
        img.put_pixel(3, 3, image::Rgb([255; 3]));
        let clean = img.clone();
        let k = 1280. / 1920.;
        for y in (spot.slot.y * k) as u32..=(spot.slot.bottom() * k) as u32 {
            for x in (spot.slot.x * k) as u32..=(spot.slot.right() * k) as u32 {
                img.put_pixel(x, y, image::Rgb([255; 3]));
            }
        }
        let shown = img.clone();
        // Nothing is touched when the area being read is elsewhere.
        caption.cover(&mut img, part(0., 0.8, 1., 0.2));
        assert_eq!(img, shown);
        caption.cover(&mut img, whole);
        assert_eq!(img, clean);
    }

    #[derive(Clone, Default)]
    struct Fake {
        log: Arc<Mutex<Vec<String>>>,
        fail: Arc<AtomicBool>,
        wide: Arc<AtomicBool>,
    }

    impl Surface for Fake {
        fn screens(&mut self) -> Result<Vec<Screen>> {
            let scale = if self.wide.load(SeqCst) { 1. } else { 1.5 };
            Ok(vec![screen(0., 0., 1920. / scale, 1080. / scale, scale)])
        }
        fn show(&mut self, _: &Screen, slot: Area, at: Area, _: &Picture) -> Result<()> {
            assert!((slot.overlap(&at) - at.w * at.h).abs() < 0.01);
            self.log.lock().unwrap().push("show".into());
            Ok(())
        }
        fn hide(&mut self) -> Result<()> {
            self.log.lock().unwrap().push("hide".into());
            Ok(())
        }
        fn pump(&mut self) -> Result<()> {
            if self.fail.swap(false, SeqCst) {
                return Err("gone".into());
            }
            Ok(())
        }
    }

    impl Drop for Fake {
        fn drop(&mut self) {
            self.log.lock().unwrap().push("closed".into());
        }
    }

    #[test]
    fn caption_returns_after_the_desktop_restarts_and_closes_with_the_translator() {
        // Without any font there is nothing to show.
        if text::Painter::new().paint("x", 24., 800., 1.).is_none() {
            return;
        }
        let log = Arc::new(Mutex::new(Vec::new()));
        let fail = Arc::new(AtomicBool::new(false));
        let wide = Arc::new(AtomicBool::new(false));
        let active = Arc::new(AtomicBool::new(true));
        let shared = Arc::new(Mutex::new(Shared::default()));
        let (tx, rx) = mpsc::channel();
        let caption = Caption {
            orders: tx,
            shared: shared.clone(),
            moves: Cell::new(None),
        };
        let job = {
            let (log, fail, wide) = (log.clone(), fail.clone(), wide.clone());
            let (active, shared) = (active.clone(), shared.clone());
            thread::spawn(move || {
                let open = || {
                    log.lock().unwrap().push("open".to_owned());
                    let (log, fail, wide) = (log.clone(), fail.clone(), wide.clone());
                    Ok(Box::new(Fake { log, fail, wide }) as Box<dyn Surface>)
                };
                run(
                    open,
                    part(0., 0., 1., 0.5),
                    (1920, 1080),
                    &active,
                    &rx,
                    &shared,
                );
            })
        };
        let wait = |last: &str| {
            let start = Instant::now();
            while log.lock().unwrap().last().is_none_or(|l| l != last) {
                assert!(start.elapsed() < Duration::from_secs(20), "{last} {log:?}");
                thread::sleep(Duration::from_millis(5));
            }
            log.lock().unwrap().clear();
        };
        caption.show("Ahoj");
        wait("show");
        assert!(shared.lock().unwrap().places[0].is_some());
        // Another scale moves the caption, so a picture from around then can
        // show it anywhere.
        let whole = part(0., 0., 1., 1.);
        let mut img = image::RgbImage::new(16, 9);
        assert!(caption.clean(&mut img, whole));
        wide.store(true, SeqCst);
        assert!(!caption.clean(&mut img, whole));
        wait("show");
        assert!(caption.clean(&mut img, whole));
        fail.store(true, SeqCst);
        wait("show");
        assert_eq!(caption.problem(), None);
        caption.show("");
        wait("hide");
        active.store(false, SeqCst);
        wait("closed");
        job.join().unwrap();
    }

    /// Shows a caption on the current desktop to look at:
    /// `QUANT_TEXT=Ahoj cargo test --bin quant-linux caption_by_hand -- --ignored`
    #[test]
    #[ignore = "shows a caption on the current desktop"]
    fn caption_by_hand() {
        let screens = open().unwrap().screens().unwrap();
        println!("{screens:?}");
        let across = |low: fn(&Area) -> f64, high: fn(&Area) -> f64| {
            screens
                .iter()
                .map(|s| high(&s.area))
                .fold(f64::MIN, f64::max)
                - screens
                    .iter()
                    .map(|s| low(&s.area))
                    .fold(f64::MAX, f64::min)
        };
        let size = (
            across(|a| a.x, Area::right) as u32,
            across(|a| a.y, Area::bottom) as u32,
        );
        let active = Arc::new(AtomicBool::new(true));
        let caption = Caption::start(part(0., 0., 1., 0.4), size, active);
        caption.show(&std::env::var("QUANT_TEXT").unwrap_or_else(|_| "QUANT".into()));
        thread::sleep(Duration::from_secs(10));
        assert_eq!(caption.problem(), None);
    }
}
