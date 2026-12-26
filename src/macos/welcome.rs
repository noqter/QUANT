use super::*;
use quant::mac::{self, Permission};
use layout::{BG, MUTED, PANEL, TEXT, green, tr};

const WORDS: [&str; 10] = [
    "Vítej",
    "Welcome",
    "Bienvenue",
    "Willkommen",
    "Bienvenido",
    "Benvenuto",
    "Vitaj",
    "Welkom",
    "Välkommen",
    "Bem-vindo",
];
/// Seconds that one word stays.
const TURN: f64 = 2.5;
/// The word and its opacity. Every language is shown once, then the first one
/// stays, so the window comes to rest.
pub fn greeting(seconds: f64, en: bool) -> (&'static str, f32) {
    let turn = (seconds.max(0.) / TURN) as usize;
    let last = turn >= WORDS.len();
    let slot = if last { 0 } else { turn };
    let word = WORDS[if en && slot < 2 { 1 - slot } else { slot }];
    let t = seconds.max(0.) - turn as f64 * TURN;
    // 0.2 s in and 0.15 s out. The way out starts slowly.
    let fade_in = if turn > WORDS.len() { 1. } else { (t / 0.2).min(1.) };
    let fade_out = if last { 0. } else { ((t - TURN + 0.15) / 0.15).clamp(0., 1.) };
    let shown = (1. - (1. - fade_in).powi(3)) * (1. - fade_out.powi(3));
    (word, shown as f32)
}
/// Draws again only while a word changes.
fn greeting_repaint(ctx: &Context, age: f64) {
    if ctx.style().animation_time <= 0. || age > (WORDS.len() as f64 + 1.) * TURN {
        return;
    }
    let t = age.max(0.) % TURN;
    if t < 0.2 || t > TURN - 0.15 {
        eframe::SMOOTH.store(true, SeqCst);
        ctx.request_repaint();
    } else {
        ctx.request_repaint_after(Duration::from_secs_f64(TURN - 0.15 - t));
    }
}
/// The window while the guide is open.
pub const SIZE: Vec2 = vec2(720., 596.);
const LAST: usize = 4;
/// Outlines over the scenery.
const EDGE: Color32 = Color32::from_rgb(50, 58, 58);
/// The pane in System Settings, the name and what it is for.
const ACCESS: [(Permission, &str, [&str; 4]); 5] = [
    (
        Permission::Screen,
        "Privacy_ScreenCapture",
        ["Záznam obrazovky", "Screen Recording", "Nahrávky, klipy a snímky", "Recordings, clips and screenshots"],
    ),
    (
        Permission::Audio,
        "Privacy_AudioCapture",
        ["Zvuk systému", "System Audio", "Zvuk v klipech a hlasitost aplikací", "Sound in clips and the volume of apps"],
    ),
    (
        Permission::Microphone,
        "Privacy_Microphone",
        ["Mikrofon", "Microphone", "Komentář a měnič hlasu", "Narration and the voice changer"],
    ),
    (
        Permission::Accessibility,
        "Privacy_Accessibility",
        ["Zpřístupnění", "Accessibility", "Autoklikr a touchpad z telefonu", "Auto clicker and the phone touchpad"],
    ),
    (
        Permission::Input,
        "Privacy_ListenEvent",
        ["Monitorování vstupu", "Input Monitoring", "Zkratky, i když je QUANT schovaný", "Shortcuts while QUANT is hidden"],
    ),
];
#[derive(Default)]
pub struct Guide {
    pub open: bool,
    pub step: usize,
    pub started: Option<f64>,
    /// The step on screen. Another one starts with its keys not pressed yet.
    shown: Option<usize>,
    pressed: bool,
}
impl Guide {
    pub fn start(&mut self) {
        *self = Self { open: true, ..Default::default() }
    }
}
/// Turns one permission on and then brings the guide back.
fn request(a: &AppHandle, en: bool, what: Permission, pane: &'static str) {
    static ASKING: AtomicBool = AtomicBool::new(false);
    if ASKING.swap(true, SeqCst) {
        return;
    }
    let a = a.clone();
    std::thread::spawn(move || {
        let pause = || std::thread::sleep(Duration::from_millis(400));
        if mac::undecided(what) {
            mac::allowed(what, true);
            for _ in 0..150 {
                if !mac::undecided(what) {
                    break;
                }
                pause();
            }
        } else {
            a.visible(false);
            if std::env::var_os("QUANT_QUIET").is_none() {
                let url = format!("x-apple.systempreferences:com.apple.preference.security?{pane}");
                let _ = std::process::Command::new("/usr/bin/open").arg(url).status();
            }
            mac::tile(Some([
                tr(en, "Přetáhni QUANT do seznamu", "Drag QUANT into the list"),
                tr(
                    en,
                    "Už tam je? Stačí ho zapnout. Když macOS nabídne „Ukončit a znovu otevřít“, potvrď to. Průvodce bude pokračovat.",
                    "Already there? Just turn it on. If macOS offers “Quit & Reopen”, choose it. The guide continues here.",
                ),
                tr(en, "Teď ne", "Not now"),
            ]));
            while mac::tile_open() && !mac::allowed(what, false) {
                pause();
            }
            mac::tile(None);
            a.visible(true);
        }
        ASKING.store(false, SeqCst);
        a.ctx.request_repaint();
    });
}
/// Smooth noise from 0 to 1.
fn noise(x: f32, seed: f32) -> f32 {
    let at = |n: f32| ((n * 12.9898 + seed * 78.233).sin() * 43758.547).rem_euclid(1.);
    let t = x - x.floor();
    at(x.floor()) + (at(x.floor() + 1.) - at(x.floor())) * t * t * (3. - 2. * t)
}
/// Night over the mountains at the first step. The light of the accent colour rises with `up`.
fn scenery(p: &Painter, r: Rect, up: f32) {
    use eframe::egui::{Mesh, Shape};
    let night = Color32::from_rgb(6, 8, 12);
    let glow = |t: f32| night.lerp_to_gamma(green(), t);
    let (top, low) = (glow(0.02 + 0.08 * up), glow(0.14 + 0.42 * up));
    let at = |x: f32, y: f32| r.min + vec2(x * r.width(), y * r.height());
    let mut mesh = Mesh::default();
    let band = |mesh: &mut Mesh, from: f32, to: f32, a: Color32, b: Color32| {
        let i = mesh.vertices.len() as u32;
        for (x, y, c) in [(0., from, a), (1., from, a), (0., to, b), (1., to, b)] {
            mesh.colored_vertex(at(x, y), c);
        }
        mesh.add_triangle(i, i + 1, i + 2);
        mesh.add_triangle(i + 1, i + 2, i + 3);
    };
    let middle = top.lerp_to_gamma(low, 0.4);
    band(&mut mesh, 0., 0.45, top, middle);
    band(&mut mesh, 0.45, 0.8, middle, low);
    band(&mut mesh, 0.8, 1., low, low);
    p.add(Shape::mesh(mesh));
    for i in 0..110 {
        let (x, y, light) = (noise(i as f32, 3.), noise(i as f32, 7.) * 0.6, noise(i as f32, 11.));
        let shown = (1. - up * 0.85) * (0.12 + 0.6 * light) * (1. - y);
        p.circle_filled(at(x, y), if light > 0.9 { 1.3 } else { 0.7 }, Color32::WHITE.gamma_multiply(shown));
    }
    // The light behind the peaks.
    let mut sun = Mesh::default();
    let center = at(0.74, 0.62 - 0.14 * up);
    let radius = r.width() * (0.34 + 0.2 * up);
    sun.colored_vertex(center, green().lerp_to_gamma(Color32::WHITE, 0.35).gamma_multiply(0.16 + 0.34 * up));
    for i in 0..=48 {
        let (y, x) = (i as f32 / 48. * std::f32::consts::TAU).sin_cos();
        sun.colored_vertex(center + vec2(x, y) * radius, Color32::TRANSPARENT);
        if i > 0 {
            sun.add_triangle(0, i, i + 1);
        }
    }
    p.add(Shape::mesh(sun));
    const COLUMNS: usize = 120;
    for row in 0..5 {
        let depth = row as f32 / 4.;
        let (base, tall, rate) = (0.56 + 0.1 * row as f32 + up * 0.05 * depth, 0.2 - 0.02 * row as f32, 7. - row as f32);
        let color = low.lerp_to_gamma(night, 0.3 + 0.66 * depth);
        let mist = color.lerp_to_gamma(low, 0.35 * (1. - depth));
        let mut mesh = Mesh::default();
        let mut edge = vec![];
        for i in 0..=COLUMNS {
            let x = i as f32 / COLUMNS as f32;
            let seed = row as f32 * 5. + 2.;
            let high = 0.62 * noise(x * rate, seed) + 0.27 * noise(x * rate * 2.7, seed + 1.) + 0.11 * noise(x * rate * 7., seed + 2.);
            edge.push(at(x, base - (high - 0.5) * tall));
            mesh.colored_vertex(edge[i], color);
            mesh.colored_vertex(at(x, 1.), mist);
            if i > 0 {
                let n = i as u32 * 2;
                mesh.add_triangle(n - 2, n - 1, n);
                mesh.add_triangle(n - 1, n, n + 1);
            }
        }
        p.add(Shape::mesh(mesh));
        p.add(Shape::line(edge, Stroke::new(1.0_f32, color.lerp_to_gamma(low.lerp_to_gamma(Color32::WHITE, 0.3), 0.4 - 0.3 * depth))));
    }
    // Words stay readable on every step.
    let mut shade = Mesh::default();
    band(&mut shade, 0.42, 0.86, Color32::TRANSPARENT, night.gamma_multiply(0.82));
    band(&mut shade, 0.86, 1., night.gamma_multiply(0.82), night.gamma_multiply(0.82));
    p.add(Shape::mesh(shade));
}
/// The sign and the name printed on a key.
fn cap(name: &str) -> (&'static str, String) {
    let (sign, word) = match name {
        "Ctrl" => ("⌃", "control"),
        "Alt" => ("⌥", "option"),
        "Shift" => ("⇧", "shift"),
        "Win" => ("⌘", "command"),
        _ => return ("", capture::label(name)),
    };
    (sign, word.into())
}
/// "Control + Option + F10", as people say it.
fn spelled(keys: &str) -> String {
    let word = |name| {
        let word = cap(name).1;
        let mut letters = word.chars();
        letters.next().map(|c| c.to_uppercase().chain(letters).collect::<String>()).unwrap_or_default()
    };
    keys.split('+').map(word).collect::<Vec<_>>().join(" + ")
}
/// Large keys that go down with the real ones. True once all of them were held.
fn keycaps(ui: &mut Ui, p: &Painter, area: Rect, keys: &str, k: f32, live: bool) -> bool {
    let keys: Vec<_> = keys.split('+').collect();
    let gap = 18. * k;
    let w = ((area.width() + gap) / keys.len() as f32 - gap).min(170. * k);
    let mut all = true;
    for (i, name) in keys.iter().enumerate() {
        let face = Rect::from_min_size(area.left_top() + vec2(i as f32 * (w + gap), 0.), vec2(w, 132. * k));
        let hit = ui.interact(face, ui.id().with(("cap", i)), Sense::click());
        let on = live && capture::held(name) || hit.is_pointer_button_down_on();
        all &= on;
        let down = controls::hover(ui.ctx(), ui.id().with(("cap-down", i)), on);
        let radius = 22. * k;
        let light = Color32::from_rgb(238, 243, 242);
        p.rect_filled(face.translate(vec2(0., 14. * k)), radius, light.lerp_to_gamma(BG, 0.42).lerp_to_gamma(green(), 0.25 + 0.5 * down));
        let face = face.translate(vec2(0., 11. * k * down));
        p.rect_filled(face, radius, light.lerp_to_gamma(green(), 0.35 * down));
        let (sign, word) = cap(name);
        p.text(face.left_top() + vec2(20., 16.) * k, Align2::LEFT_TOP, sign, controls::font(26. * k, true), BG);
        p.text(face.left_bottom() + vec2(20., -16.) * k, Align2::LEFT_BOTTOM, word, controls::font(17. * k, true), BG);
        if hit.clicked() {
            return true;
        }
    }
    all
}
fn link(ui: &mut Ui, right: Pos2, label: &str, size: f32) -> Response {
    let text = ui.painter().layout_no_wrap(label.into(), controls::font(size, true), Color32::PLACEHOLDER);
    let rect = Align2::RIGHT_CENTER.anchor_size(right, text.size() + vec2(16., 16.));
    let r = ui.interact(rect, ui.id().with(label), Sense::click()).on_hover_cursor(CursorIcon::PointingHand);
    r.widget_info(|| eframe::egui::WidgetInfo::labeled(eframe::egui::WidgetType::Button, true, label));
    let over = controls::hover(ui.ctx(), r.id.with("over"), r.hovered() || r.has_focus());
    ui.painter().galley(rect.center() - text.size() / 2., text, MUTED.lerp_to_gamma(TEXT, over));
    r
}
impl App {
    fn end_guide(&mut self) {
        self.guide_keys(false);
        self.guide.open = false;
        self.p.tour = 0;
        self.fit_window();
        if !std::mem::replace(&mut self.p.toured, true) {
            self.launch();
        }
        let notice = std::mem::take(&mut self.notice);
        self.go("tools");
        self.notice = notice;
        self.a.ctx.request_repaint();
    }
    /// While a step shows a shortcut, pressing it only moves the keys on screen.
    fn guide_keys(&self, practice: bool) {
        if self.a.hwnd != 0 {
            let _ = capture::keys_pause(self.a.clone(), practice);
        }
    }
    pub fn guide_ui(&mut self, ctx: &Context) {
        let en = self.p.en;
        let t = |cs, eng| tr(en, cs, eng);
        let now = ctx.input(|i| i.time);
        let age = now - *self.guide.started.get_or_insert(now);
        if ctx.input(|i| i.key_pressed(Key::Escape)) {
            return self.end_guide();
        }
        let (left, right, enter) = ctx.input(|i| (i.key_pressed(Key::ArrowLeft), i.key_pressed(Key::ArrowRight), i.key_pressed(Key::Enter)));
        // A focused button gets Enter itself.
        let enter = enter && ctx.memory(|m| m.focused().is_none());
        if left {
            self.guide.step = self.guide.step.saturating_sub(1)
        }
        if right {
            self.guide.step = (self.guide.step + 1).min(LAST)
        }
        let step = self.guide.step;
        if self.guide.shown != Some(step) {
            if self.guide.shown.is_none() {
                self.limits = None;
                ctx.send_viewport_cmd(ViewportCommand::Maximized(false));
                ctx.send_viewport_cmd(ViewportCommand::MinInnerSize(SIZE));
                ctx.send_viewport_cmd(ViewportCommand::MaxInnerSize(SIZE));
                if ctx.input(|i| i.screen_rect().size()) != SIZE {
                    ctx.send_viewport_cmd(ViewportCommand::InnerSize(SIZE));
                }
                if let Some(at) = self.window_anchor(None, SIZE) {
                    ctx.send_viewport_cmd(ViewportCommand::OuterPosition(at));
                }
            }
            self.guide.shown = Some(step);
            self.guide.pressed = false;
            self.guide_keys(step == 2 || step == 3);
        }
        self.p.tour = step;
        if step == 0 {
            greeting_repaint(ctx, age);
        }
        let live = self.a.hwnd != 0;
        let clip = self.p.record.keys[2].clone();
        let missing: Vec<_> = ACCESS.iter().filter(|a| !mac::allowed(a.0, false)).collect();
        CentralPanel::default().frame(Frame::new().fill(BG)).show(ctx, |ui| {
            let full = ui.max_rect();
            // Everything is placed on a sheet of 720 x 596 points.
            let k = (full.width() / SIZE.x).min(full.height() / SIZE.y).min(1.);
            let origin = full.center() - SIZE * k / 2.;
            let at = |x: f32, y: f32, w: f32, h: f32| Rect::from_min_size(origin + vec2(x, y) * k, vec2(w, h) * k);
            let up = controls::travel(ctx, ui.id().with("climb"), 7., step as f32 / LAST as f32);
            let back = ui.painter().clone();
            scenery(&back, full, up);
            back.rect_stroke(full, 10, Stroke::new(1.0_f32, EDGE), StrokeKind::Inside);
            if ui.interact(full.with_max_y(at(0., 48., 0., 0.).top()), ui.id().with("drag-guide"), Sense::drag()).drag_started() {
                quant::mac::window_drag()
            }
            // The altimeter: four marks for each step.
            for i in 0..=LAST * 4 {
                let part = i as f32 / (LAST * 4) as f32;
                let tick = at(20., 112. + 368. * (1. - part), if i % 4 == 0 { 13. } else { 7. }, 1.5);
                let light = if part <= up + 0.001 { 1. } else if i % 4 == 0 { 0.5 } else { 0.25 };
                back.rect_filled(tick, 0, TEXT.gamma_multiply(light));
            }
            back.rect_filled(at(20., 111. + 368. * (1. - up), 22., 3.), 1, green());
            // Each step rises a little and fades in. The buttons stay still.
            let shown = controls::arrive(ctx, ui.id().with("step"), step as u64, 3.);
            let mut p = back.clone();
            p.multiply_opacity(shown);
            let rise = vec2(0., controls::snap(ctx, 14. * (1. - shown)));
            let copy = |title: &str, note: &str, top: bool| {
                let title = p.layout(title.into(), controls::font(34. * k, true), TEXT, 608. * k);
                let note = p.layout(note.into(), controls::font((16. * k).max(11.), false), Color32::from_rgb(214, 218, 222), 560. * k);
                let gap = 9. * k;
                let y = if top { 50. * k } else { 504. * k - title.size().y - gap - note.size().y };
                let pos = origin + vec2(72. * k, y) + rise;
                let below = pos + vec2(0., title.size().y + gap);
                p.galley(pos, title, TEXT);
                p.galley(below, note, TEXT);
            };
            let mut next = t("Pokračovat", "Continue");
            let mut skip = None;
            match step {
                0 => {
                    greeting_art(&p, at(72., 60., 608., 290.).center() + rise, age, en, k < 0.8);
                    copy(
                        t("Desítky nástrojů v jednom okně", "Dozens of tools in one window"),
                        t(
                            "Nahrávky, klipy, zvuk, obrázky i telefon. Nastavení zabere asi minutu.",
                            "Recordings, clips, sound, pictures and your phone. Setup takes about a minute.",
                        ),
                        false,
                    );
                    next = t("Nastavit QUANT", "Set up QUANT");
                }
                1 => {
                    let card = at(72., 162., 608., 344.).translate(rise);
                    if missing.is_empty() {
                        copy(
                            t("Všechno je povolené", "Everything is allowed"),
                            t("Vypnout to můžeš kdykoli v Nastavení systému.", "You can turn it off any time in System Settings."),
                            true,
                        );
                    } else {
                        copy(
                            t("Povol, co QUANT potřebuje", "Let QUANT do its work"),
                            t(
                                "macOS chce tvůj souhlas. QUANT tě vezme na správné místo a pak se sem sám vrátí.",
                                "macOS needs your consent. QUANT takes you to the right place and comes back here by itself.",
                            ),
                            true,
                        );
                        next = t("Zapnout další", "Turn on the next one");
                        skip = Some(t("Teď ne", "Not now"));
                    }
                    p.rect(card, 22. * k, PANEL.gamma_multiply(0.88), Stroke::new(1.0_f32, EDGE), StrokeKind::Inside);
                    let h = (card.height() - 12. * k) / ACCESS.len() as f32;
                    for (i, (what, pane, words)) in ACCESS.iter().enumerate() {
                        let row = Rect::from_min_size(card.min + vec2(24. * k, 6. * k + h * i as f32), vec2(card.width() - 48. * k, h));
                        let on = !missing.iter().any(|m| m.0 == *what);
                        let dot = row.left_center() + vec2(12. * k, 0.);
                        if on {
                            p.circle_filled(dot, 12. * k, green());
                            self.icon(&p, "check", dot, 15. * k, BG);
                        } else {
                            p.circle_stroke(dot, 11. * k, Stroke::new(1.5_f32, MUTED));
                        }
                        let x = row.left() + 40. * k;
                        p.text(pos2(x, row.center().y - 1.), Align2::LEFT_BOTTOM, t(words[0], words[1]), controls::font(15. * k, true), TEXT);
                        p.text(pos2(x, row.center().y + 2.), Align2::LEFT_TOP, t(words[2], words[3]), controls::font(13. * k, false), MUTED);
                        if i > 0 {
                            p.hline(x..=row.right(), row.top(), Stroke::new(1.0_f32, EDGE));
                        }
                        let side = Rect::from_center_size(row.right_center() - vec2(48. * k, 0.), vec2(96., 34.) * k);
                        if on {
                            p.text(side.right_center(), Align2::RIGHT_CENTER, t("Zapnuto", "On"), controls::font(14. * k, false), green());
                        } else if controls::choice(ui, side, t("Zapnout", "Turn on"), false).clicked() {
                            request(&self.a, en, *what, pane);
                        }
                    }
                }
                2 | 3 => {
                    let keys = if step == 2 { clip.as_str() } else { "Win+K" };
                    let known = !keys.is_empty() && keys.split('+').count() < 5;
                    if known {
                        self.guide.pressed |= keycaps(ui, &p, at(72., 110., 608., 146.).translate(rise), keys, k, live);
                        // macOS tells nobody that a key went down, so look while this step is open.
                        if live {
                            ctx.request_repaint_after(Duration::from_millis(33));
                        }
                    } else {
                        self.icon(&p, "clipping", at(72., 96., 120., 120.).center() + rise, 110. * k, green());
                    }
                    let done = self.guide.pressed;
                    if !done && known {
                        next = "";
                        skip = Some(t("Přeskočit", "Skip"));
                    }
                    if step == 2 {
                        let functions = keys.split('+').any(|k| k.len() > 1 && k.starts_with('F'));
                        let note = if !known {
                            t("Zkratku si nastavíš v Nastavení → Zkratky.", "Set a shortcut in Settings → Keybinds.").to_owned()
                        } else if done {
                            t("Když běží klipování, najdeš klip hned v Knihovně.", "While clipping is on, the clip is in Library right away.").to_owned()
                        } else {
                            let fnkey = if functions { t(" Na MacBooku drž i fn.", " On a MacBook hold fn too.") } else { "" };
                            format!("{} {}.{fnkey}", t("Zkus to teď:", "Try it now:"), spelled(keys))
                        };
                        copy(
                            if done { t("Přesně tak", "That’s it") } else { t("Ulož posledních pár sekund", "Save the last few seconds") },
                            &note,
                            false,
                        );
                    } else {
                        copy(
                            if done { t("Takhle najdeš cokoli", "That finds anything") } else { t("Najdi každý nástroj", "Find every tool") },
                            t(
                                "Stiskni Command + K a začni psát. Hvězdička přidá nástroj do Oblíbených.",
                                "Press Command + K and start typing. The star adds a tool to Favorites.",
                            ),
                            false,
                        );
                    }
                }
                _ => {
                    self.icon(&p, "mark", at(72., 56., 96., 96.).center() + rise, 96. * k, TEXT);
                    let mut x = at(72., 0., 0., 0.).left();
                    let mut chip = |ui: &mut Ui, label: String, good: bool| {
                        let text = p.layout_no_wrap(label.clone(), controls::font(14. * k, true), if good { TEXT } else { BG });
                        let r = Rect::from_min_size(pos2(x, at(0., 176., 0., 0.).top()) + rise, vec2(text.size().x + 28. * k, 36. * k));
                        x = r.right() + 10. * k;
                        p.rect_filled(r, 18. * k, if good { PANEL.gamma_multiply(0.85) } else { Color32::from_rgb(255, 200, 97) });
                        p.galley(r.center() - text.size() / 2., text, TEXT);
                        !good && ui.interact(r, ui.id().with(label), Sense::click()).on_hover_cursor(CursorIcon::PointingHand).clicked()
                    };
                    let count = ACCESS.len() - missing.len();
                    let label = if missing.is_empty() {
                        t("Všechna povolení", "All permissions").to_owned()
                    } else {
                        format!("{} {count}/{} · {}", t("Povolení", "Permissions"), ACCESS.len(), t("Zapnout", "Turn on"))
                    };
                    if chip(ui, label, missing.is_empty()) {
                        self.guide.step = 1;
                    }
                    if !clip.is_empty() {
                        chip(ui, format!("{} {}", t("Klip", "Clip"), spelled(&clip)), true);
                    }
                    chip(ui, format!("{} Command + K", t("Hledat", "Search")), true);
                    let mut options = ui.new_child(UiBuilder::new().max_rect(at(72., 232., 608., 130.).translate(rise)));
                    options.multiply_opacity(p.opacity());
                    options.spacing_mut().item_spacing.y = 6.;
                    self.startup_option(&mut options);
                    controls::checkbox(&mut options, &mut self.p.greeting, t("Uvítací okno po přihlášení", "Welcome window at login"));
                    copy(
                        t("QUANT je připravený", "QUANT is ready"),
                        t(
                            "Křížkem ho schováš do řádku nabídek. Zkratky změníš v Nastavení.",
                            "Closing the window keeps it in the menu bar. Edit shortcuts in Settings.",
                        ),
                        false,
                    );
                    next = t("Začít", "Get started");
                }
            }
            let foot = at(20., 530., 672., 42.);
            if step > 0 {
                let round = Rect::from_center_size(foot.left_center() + vec2(19. * k, 0.), Vec2::splat(38. * k));
                let r = ui.interact(round, ui.id().with("back"), Sense::click()).on_hover_cursor(CursorIcon::PointingHand);
                r.widget_info(|| eframe::egui::WidgetInfo::labeled(eframe::egui::WidgetType::Button, true, t("Zpět", "Back")));
                let over = controls::hover(ctx, r.id.with("over"), r.hovered() || r.has_focus());
                back.circle_filled(round.center(), 19. * k, EDGE.lerp_to_gamma(MUTED, 0.3 * over));
                self.icon(&back, "back", round.center(), 18. * k, TEXT);
                if r.clicked() {
                    self.guide.step -= 1;
                }
            }
            let mut x = foot.right();
            if !next.is_empty() {
                let w = back.layout_no_wrap(next.into(), controls::font(14., true), TEXT).size().x + 48.;
                let main = Rect::from_min_max(pos2(x - w, foot.top()), pos2(x, foot.bottom()));
                x -= w + 14.;
                if controls::button(ui, main, next, true, true).clicked() || enter {
                    match missing.first() {
                        Some((what, pane, _)) if step == 1 => request(&self.a, en, *what, pane),
                        _ if step == LAST => return self.end_guide(),
                        _ => self.guide.step = step + 1,
                    }
                }
            }
            if let Some(label) = skip
                && link(ui, pos2(x, foot.center().y), label, (14. * k).max(11.)).clicked()
            {
                self.guide.step = step + 1;
            }
            let top = at(0., 12., 0., 30.);
            let end = at(0., 0., 704., 0.).right();
            let lang = if en { "CS" } else { "EN" };
            if step < LAST {
                let r = link(ui, pos2(end, top.center().y), t("Zavřít průvodce", "Close the guide"), 12.5);
                if r.clicked() {
                    return self.end_guide();
                }
                if link(ui, pos2(r.rect.left(), top.center().y), lang, 12.5).clicked() {
                    self.p.en = !en;
                    self.items = catalog(!en);
                }
            }
        });
    }
}
fn greeting_art(p: &Painter, at: Pos2, age: f64, en: bool, small: bool) {
    let (word, shown) = if p.ctx().style().animation_time > 0. {
        greeting(age, en)
    } else {
        (greeting(1., en).0, 1.)
    };
    let size = if small { 43. } else { 70. };
    p.text(
        at,
        Align2::CENTER_CENTER,
        word,
        FontId::new(size, FontFamily::Name("display".into())),
        green().gamma_multiply(shown),
    );
}
impl App {
    fn end_hello(&mut self, hide: bool) {
        self.hello = false;
        self.go("tools");
        if hide && self.tray.is_some() {
            self.a.visible(false);
        }
        self.a.ctx.request_repaint();
    }
    /// The window that greets the user when QUANT starts at login.
    pub fn hello_ui(&mut self, ctx: &Context) {
        let en = self.p.en;
        let t = |cs, eng| tr(en, cs, eng);
        let age = ctx.input(|i| i.time);
        greeting_repaint(ctx, age);
        if ctx.input(|i| i.key_pressed(Key::Escape)) {
            return self.end_hello(true);
        }
        if ctx.input(|i| i.key_pressed(Key::Enter)) {
            return self.end_hello(false);
        }
        CentralPanel::default().frame(Frame::new().fill(BG)).show(ctx, |ui| {
            let full = ui.max_rect();
            let small = full.height() < 430. || full.width() < 580.;
            let pad = if small { 16. } else { 28. };
            let bar = if small { 47. } else { 65. };
            let center = full.center();
            let drag = ui.interact(full.with_max_y(bar).with_max_x(full.right() - 60.), ui.id().with("drag-hello"), Sense::drag());
            if drag.drag_started() {
                quant::mac::window_drag()
            }
            let p = ui.painter().clone();
            self.brand_label(&p, pos2(pad + if small { 11. } else { 14. }, bar / 2.), small, false);
            let close = Rect::from_center_size(pos2(full.right() - pad - 15., bar / 2.), vec2(32., 30.));
            let resp = ui
                .interact(close, ui.id().with("hello-close"), Sense::click())
                .on_hover_cursor(CursorIcon::PointingHand);
            let over = controls::hover(ctx, resp.id, resp.hovered());
            p.rect_filled(close, 7, Color32::from_rgb(183, 34, 52).gamma_multiply(over));
            self.icon(&p, "hide", close.center(), if small { 19. } else { 15. }, TEXT);
            if resp.clicked() {
                return self.end_hello(true);
            }
            let footer_y = full.bottom() - pad - if small { 17. } else { 22. };
            let body_w = (full.width() - 2. * pad).min(640.);
            let foot = Rect::from_center_size(pos2(center.x, footer_y), vec2(body_w, if small { 34. } else { 44. }));
            let cy = (bar + foot.top()) / 2.;
            let at = pos2(center.x, cy - if small { 30. } else { 55. });
            for n in (1..=15).rev() {
                p.circle_filled(at, if small { 4.0 } else { 7.0 } * n as f32, green().gamma_multiply(0.005));
            }
            greeting_art(&p, at, age, en, small);
            p.text(
                pos2(center.x, cy + if small { 22. } else { 30. }),
                Align2::CENTER_CENTER,
                t("QUANT je připraven", "QUANT is ready"),
                controls::font(if small { 20. } else { 30. }, true),
                TEXT,
            );
            let replay = self.a.hub.view().replay;
            let key = record::shown(&self.p.record.keys[2]);
            let note = if replay && !key.is_empty() && key.chars().count() < 24 {
                if en {
                    format!("Clipping is on. {key} saves the last seconds.")
                } else {
                    format!("Klipování běží. Zkratka {key} uloží poslední sekundy.")
                }
            } else {
                t("Běží v řádku nabídek a zkratky jsou připravené.", "Running in the menu bar. Your shortcuts are ready.").to_owned()
            };
            p.text(
                pos2(center.x, cy + if small { 46. } else { 64. }),
                Align2::CENTER_CENTER,
                note,
                controls::font(if small { 12.5 } else { 15. }, false),
                MUTED,
            );
            let w = if small { 111. } else { 142. };
            let mut keep = self.p.greeting;
            let mut opt = ui.new_child(UiBuilder::new().max_rect(foot.with_max_x(foot.right() - w - 8.)).layout(Layout::left_to_right(Align::Center)));
            controls::checkbox(&mut opt, &mut keep, t("Ukázat při startu", "Show at startup"));
            self.p.greeting = keep;
            if controls::button(ui, foot.with_min_x(foot.right() - w), t("Pokračovat", "Continue"), true, true).clicked() {
                self.end_hello(false);
            }
        });
    }
}
#[test]
fn greets_once_in_every_language() {
    assert_eq!(greeting(1., false), ("Vítej", 1.));
    assert_eq!(greeting(1., true), ("Welcome", 1.));
    assert_eq!(greeting(3.5, false), ("Welcome", 1.));
    assert_eq!(greeting(26., false), ("Vítej", 1.));
    assert_eq!(greeting(90., false), ("Vítej", 1.));
    // Words change only while nothing is visible.
    for i in 1..=10 {
        assert!(greeting(i as f64 * 2.5 - 0.001, false).1 < 0.05);
        assert!(greeting(i as f64 * 2.5 + 0.001, false).1 < 0.05);
    }
}
