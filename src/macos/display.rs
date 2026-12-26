// Monitor colour like the NVIDIA Control Panel. Brightness, contrast and gamma per
// channel go through the display transfer table, saturation and vibrance through a
// filter layer over the display. QUANT applies the saved colour at start and puts it
// back whenever a game, a mode change or sleep resets it.
use super::*;
use controls::{hint, number, place, tabs};
use layout::*;
use quant::mac::{self, tools};
use std::collections::BTreeMap;

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Channel {
    pub brightness: i32,
    pub contrast: i32,
    // Hundredths: 100 is a gamma of 1.00.
    pub gamma: i32,
}
impl Default for Channel {
    fn default() -> Self {
        Self {
            brightness: 50,
            contrast: 50,
            gamma: 100,
        }
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Color {
    pub rgb: [Channel; 3],
    // Percent as in the NVIDIA Control Panel: 50 leaves colours alone.
    pub vibrance: i32,
    pub shadows: i32,
    pub midtones: i32,
    pub blacks: i32,
    pub clarity: i32,
    pub highlights: i32,
    pub warmth: i32,
    pub saturation: i32,
}
impl Default for Color {
    fn default() -> Self {
        Self {
            rgb: Default::default(),
            vibrance: 50,
            shadows: 0,
            midtones: 0,
            blacks: 0,
            clarity: 0,
            highlights: 0,
            warmth: 0,
            saturation: 0,
        }
    }
}
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    // Keyed by the display UUID, which survives unplugging.
    pub monitors: BTreeMap<String, Color>,
    pub presets: Vec<(String, Color)>,
}
impl Settings {
    fn save_profile(&mut self, name: &str, color: Color) {
        if let Some((_, saved)) = self.presets.iter_mut().find(|(n, _)| n == name) {
            *saved = color;
        } else {
            self.presets.push((name.to_owned(), color));
        }
    }
}
#[derive(Default)]
pub struct Panel {
    monitor: usize,
    channel: usize,
    pub(super) tab: usize,
    undo: Option<Color>,
    pending: Option<Color>,
    confirm: Option<String>,
    feedback: String,
    name: String,
    preset: String,
    error: String,
    device: Option<String>,
}

impl Panel {
    pub fn confirm_reset(&mut self) {
        self.confirm = None;
        self.feedback.clear();
        self.pending = None;
    }
}

/// UUIDs of the attached displays with a readable label.
pub fn monitors() -> Vec<(String, String)> {
    mac::displays()
        .into_iter()
        .enumerate()
        .map(|(i, d)| {
            let name = if d.name.is_empty() {
                format!("Monitor {}", i + 1)
            } else {
                d.name
            };
            (d.uuid, format!("{name} · {}×{}", d.width, d.height))
        })
        .collect()
}
// The two tone controls peak at 25% and 75%. Their slopes are bounded
// so even the extreme combinations preserve the order of the input levels.
fn tone(c: &Color, ch: usize, input: f64) -> f64 {
    let p = c.rgb[ch];
    let gamma = p.gamma.clamp(30, 280) as f64 / 100.;
    let contrast = 1. + (p.contrast.clamp(0, 100) - 50) as f64 / 100.;
    let brightness = (p.brightness.clamp(0, 100) - 50) as f64 / 200.;
    let x = input.powf(1. / gamma);
    let lift = c.shadows.clamp(-100, 100) as f64 * 0.009;
    let light = c.highlights.clamp(-100, 100) as f64 * 0.009;
    let mapped = x + x * (1. - x) * (lift * (1. - x).powi(2) + light * x * x);
    // Compose monotone curves to preserve the black and white points.
    let x = mapped;
    let x = x + c.blacks.clamp(0, 100) as f64 * 0.023 * x * (1. - x).powi(10);
    let x = x + c.midtones.clamp(-100, 100) as f64 * 0.005 * x * (1. - x);
    let mapped = x + c.clarity.clamp(-100, 100) as f64 * 0.008 * x * (1. - x) * (2. * x - 1.);
    let temp = c.warmth.clamp(-100, 100) as f64 / 500.;
    let gain = 1. - [-temp, 0., temp][ch].max(0.);
    ((mapped - 0.5) * contrast + 0.5 + brightness) * gain
}
#[cfg(test)]
fn ramp(c: &Color) -> [u16; 768] {
    std::array::from_fn(|i| {
        (tone(c, i / 256, (i % 256) as f64 / 255.).clamp(0., 1.) * 65535.).round() as u16
    })
}
fn neutral_curve(c: &Color) -> bool {
    c.rgb == Color::default().rgb
        && c.shadows == 0
        && c.highlights == 0
        && c.warmth == 0
        && c.blacks == 0
        && c.midtones == 0
        && c.clarity == 0
}
fn preset(i: usize) -> Color {
    let (shadows, highlights, warmth, vibrance, saturation, gamma) = match i {
        0 => (62, -24, -8, 72, 8, 109),
        1 => (12, -8, 0, 78, 16, 100),
        3 => (35, -20, 0, 62, 4, 103),
        4 => (10, -55, -6, 68, 7, 100),
        5 => (18, -42, 0, 56, 0, 100),
        _ => (25, -35, 38, 58, 4, 103),
    };
    Color {
        shadows,
        blacks: if i == 3 { 50 } else { 0 },
        midtones: match i {
            3 => 18,
            5 => -12,
            _ => 0,
        },
        clarity: match i {
            4 => 64,
            5 => -28,
            _ => 0,
        },
        highlights,
        warmth,
        vibrance,
        saturation,
        rgb: [Channel {
            gamma,
            ..Default::default()
        }; 3],
    }
}
// Selecting "All" must never overwrite individual adjustments, even on
// the next idle frame. Link only the property the user actually edited.
fn edit_channels(c: &mut Color, selected: usize, value: Channel) {
    let idx = selected.saturating_sub(1);
    let old = c.rgb[idx];
    if selected != 0 {
        c.rgb[idx] = value;
        return;
    }
    for p in &mut c.rgb {
        if old.gamma != value.gamma {
            p.gamma = value.gamma;
        }
        if old.brightness != value.brightness {
            p.brightness = value.brightness;
        }
        if old.contrast != value.contrast {
            p.contrast = value.contrast;
        }
    }
}
// The curve goes through the table the display had, so its calibration stays.
fn table(c: &Color, base: &tools::Gamma) -> tools::Gamma {
    std::array::from_fn(|ch| {
        let t = &base[ch];
        let last = t.len().saturating_sub(1);
        (0..t.len())
            .map(|i| {
                let x = tone(c, ch, i as f64 / last.max(1) as f64);
                let at = x.clamp(0., 1.) * last as f64;
                let low = at as usize;
                t[low] + (t[(low + 1).min(last)] - t[low]) * (at - low as f64) as f32
            })
            .collect()
    })
}

// 4 rows (R, G, B, A out) of 5 (R, G, B, A in, bias).
const IDENTITY: [f32; 20] = {
    let mut m = [0.; 20];
    let mut i = 0;
    while i < 4 {
        m[i * 6] = 1.;
        i += 1;
    }
    m
};
// Saturation and vibrance share one factor: 1 leaves colours alone.
fn chroma(c: &Color) -> f32 {
    (1. + c.saturation.clamp(-100, 60) as f32 / 100.)
        * (1. + (c.vibrance.clamp(50, 100) - 50) as f32 / 100.)
}
fn saturation_matrix(s: f32) -> [f32; 20] {
    let mut m = IDENTITY;
    for row in 0..3 {
        for (col, y) in [0.2126, 0.7152, 0.0722].into_iter().enumerate() {
            m[row * 5 + col] = (1. - s) * y + if row == col { s } else { 0. };
        }
    }
    m
}
// Linear fit of the curves, for a display that refuses the table.
fn matrix(c: &Color) -> [f32; 20] {
    let mut m = saturation_matrix(chroma(c));
    for ch in 0..3 {
        let (mut sum, mut cross, mut var) = (0., 0., 0.);
        for i in 0..256 {
            let x = (i as f64 + 0.5) / 256.;
            let y = tone(c, ch, x);
            sum += y;
            cross += (x - 0.5) * y;
            var += (x - 0.5).powi(2);
        }
        let a = cross / var;
        let b = sum / 256. - a / 2.;
        for row in 0..3 {
            m[row * 5 + 4] += b as f32 * m[row * 5 + ch];
            m[row * 5 + ch] *= a as f32;
        }
    }
    m
}
fn wanted(c: &Color, approximate: bool) -> Option<[f32; 20]> {
    let m = if approximate {
        matrix(c)
    } else {
        saturation_matrix(chroma(c))
    };
    (m != IDENTITY).then_some(m)
}

#[derive(Clone, Copy, PartialEq)]
struct Layer {
    id: u32,
    place: [i32; 4],
    matrix: [f32; 20],
    // Also stands in for a refused transfer table.
    approximate: bool,
}
// The filter cannot be read back, so this records what each display shows.
static LAYERS: Mutex<BTreeMap<String, Layer>> = Mutex::new(BTreeMap::new());

fn layer(d: &mac::Display, matrix: [f32; 20], approximate: bool) -> Layer {
    let r = d.rect;
    Layer {
        id: d.id,
        place: [r.left, r.top, r.right, r.bottom],
        matrix,
        approximate,
    }
}
fn approximate(device: &str) -> bool {
    LAYERS
        .lock()
        .unwrap()
        .get(device)
        .is_some_and(|l| l.approximate)
}
fn release(device: &str) {
    if let Some(old) = LAYERS.lock().unwrap().remove(device) {
        tools::filter(old.id, None);
    }
}
fn apply(device: &str, c: &Color) -> std::result::Result<(), &'static str> {
    let d = mac::displays()
        .into_iter()
        .find(|d| d.uuid == device)
        .ok_or("monitor")?;
    let mut refused = false;
    if neutral_curve(c) {
        if !tools::restore_gamma(d.id) {
            return Err("monitor");
        }
    } else {
        let base = tools::original_gamma(d.id).ok_or("monitor")?;
        refused = !tools::set_gamma(d.id, &table(c, &base));
    }
    let Some(m) = wanted(c, refused) else {
        release(device);
        return Ok(());
    };
    let next = layer(&d, m, refused);
    let mut layers = LAYERS.lock().unwrap();
    if layers.get(device) != Some(&next) {
        if !tools::filter(d.id, Some(&m)) {
            return Err("filter");
        }
        layers.insert(device.into(), next);
    }
    Ok(())
}
fn shown(d: &mac::Display, c: &Color) -> bool {
    let current = LAYERS.lock().unwrap().get(&d.uuid).copied();
    let refused = current.is_some_and(|l| l.approximate);
    let curve = neutral_curve(c)
        || refused
        || tools::original_gamma(d.id)
            .zip(tools::gamma(d.id))
            .is_some_and(|(base, now)| {
                table(c, &base)
                    .iter()
                    .zip(&now)
                    .all(|(a, b)| a.iter().zip(b).all(|(a, b)| (a - b).abs() < 0.01))
            });
    curve && current == wanted(c, refused).map(|m| layer(d, m, refused))
}

// Colours QUANT keeps applied, shared with the watcher thread.
static ACTIVE: Mutex<BTreeMap<String, Color>> = Mutex::new(BTreeMap::new());
/// Applies the saved colours and keeps them: a game or sleep may reset the
/// table, so check every few seconds and restore it.
pub fn start(settings: &Settings) {
    *ACTIVE.lock().unwrap() = settings.monitors.clone();
    std::thread::spawn(|| {
        loop {
            {
                let active = ACTIVE.lock().unwrap();
                if !active.is_empty() {
                    let displays = mac::displays();
                    let gone: Vec<String> = LAYERS
                        .lock()
                        .unwrap()
                        .keys()
                        .filter(|k| !displays.iter().any(|d| d.uuid == **k))
                        .cloned()
                        .collect();
                    gone.iter().for_each(|device| release(device));
                    for d in &displays {
                        if let Some(c) = active.get(&d.uuid)
                            && !shown(d, c)
                        {
                            let _ = apply(&d.uuid, c);
                        }
                    }
                }
            }
            std::thread::sleep(Duration::from_secs(3));
        }
    });
}
fn commit(device: &str, before: &Color, c: &Color) -> std::result::Result<(), &'static str> {
    let mut active = ACTIVE.lock().unwrap();
    if let Err(e) = apply(device, c) {
        let _ = apply(device, before);
        return Err(e);
    }
    if *c == Color::default() {
        active.remove(device);
    } else {
        active.insert(device.into(), *c);
    }
    Ok(())
}

fn swatches(ui: &mut Ui) {
    // Reference patches are drawn once, without applying the screen transform twice.
    let r = ui.allocate_space(vec2(ui.available_width(), 30.)).1;
    let colors = [
        [0, 0, 0],
        [12, 12, 12],
        [26, 26, 26],
        [46, 46, 46],
        [86, 86, 86],
        [135, 135, 135],
        [180, 180, 180],
        [220, 220, 220],
        [240, 240, 240],
        [255, 255, 255],
        [232, 83, 86],
        [240, 171, 69],
        [157, 211, 76],
        [58, 184, 158],
        [58, 138, 237],
        [153, 110, 216],
    ];
    let w = (r.width() + 3.) / colors.len() as f32;
    for (i, [a, b, c]) in colors.into_iter().enumerate() {
        let patch = Rect::from_min_size(r.min + vec2(w * i as f32, 0.), vec2(w - 3., r.height()));
        ui.painter()
            .rect_filled(patch, 4, Color32::from_rgb(a, b, c));
    }
}
impl App {
    pub fn display_ui(&mut self, ui: &mut Ui) {
        let en = self.p.en;
        let t = |a, b| tr(en, a, b);
        let list = monitors();
        if list.is_empty() {
            ui.label(t("Žádný monitor.", "No monitor found."));
            return;
        }
        let d = &mut self.display;
        let small = controls::compact(ui);
        let multi = list.len() > 1;
        d.monitor = d.monitor.min(list.len() - 1);
        if multi {
            let mut id = list[d.monitor].0.clone();
            controls::dropdown(
                ui,
                "display-monitor",
                t("Monitor", "Display"),
                &mut id,
                &list,
            );
            d.monitor = list.iter().position(|m| m.0 == id).unwrap_or(0);
        }
        let device = &list[d.monitor].0;
        if d.device.as_ref() != Some(device) {
            d.device = Some(device.clone());
            d.undo = None;
            d.pending = None;
            d.error.clear();
            d.feedback.clear();
            d.confirm = None;
        }
        let filter = tools::filter_available();
        let settings = &mut self.p.display;
        let before = settings.monitors.get(device).copied().unwrap_or_default();
        let mut c = d.pending.take().unwrap_or(before);
        if !small {
            if !multi {
                ui.label(RichText::new(&list[0].1).font(controls::font(15., true)));
            }
            swatches(ui);
            ui.add_space(4.);
        }
        if tabs(
            ui,
            "display-page",
            &mut d.tab,
            &[t("Obraz", "Picture"), "RGB", t("Profily", "Profiles")],
        ) {
            d.confirm = None;
            d.feedback.clear();
        }
        ui.add_space(if small { 4. } else { 9. });
        if !d.error.is_empty() {
            ui.colored_label(RED, &d.error);
        }
        let mut reset = false;
        match d.tab {
            0 => {
                if filter {
                    number(ui, t("Živost %", "Vibrance %"), &mut c.vibrance, 50, 100);
                    number(ui, t("Sytost", "Saturation"), &mut c.saturation, -100, 60);
                } else {
                    hint(
                        ui,
                        t(
                            "Živost a sytost tato verze macOS nedovoluje měnit.",
                            "This macOS version does not allow changing vibrance or saturation.",
                        ),
                    );
                }
                number(ui, t("Stíny", "Shadows"), &mut c.shadows, -100, 100);
                number(
                    ui,
                    t("Detaily ve tmě", "Black equalizer"),
                    &mut c.blacks,
                    0,
                    100,
                );
                number(
                    ui,
                    t("Střední tóny", "Midtones"),
                    &mut c.midtones,
                    -100,
                    100,
                );
                number(
                    ui,
                    t("Kontrast tónů", "Tone contrast"),
                    &mut c.clarity,
                    -100,
                    100,
                );
                number(ui, t("Světla", "Highlights"), &mut c.highlights, -100, 100);
                number(ui, t("Teplota", "Warmth"), &mut c.warmth, -100, 100);
            }
            1 => {
                tabs(
                    ui,
                    "display-channel",
                    &mut d.channel,
                    &[
                        t("Vše", "All"),
                        t("Červená", "Red"),
                        t("Zelená", "Green"),
                        t("Modrá", "Blue"),
                    ],
                );
                let mut value = c.rgb[d.channel.saturating_sub(1)];
                number(ui, t("Jas", "Brightness"), &mut value.brightness, 0, 100);
                number(ui, t("Kontrast", "Contrast"), &mut value.contrast, 0, 100);
                controls::scaled_number(ui, t("Gama", "Gamma"), &mut value.gamma, 30, 280, 100);
                edit_channels(&mut c, d.channel, value);
            }
            _ => {
                if !small {
                    ui.label(
                        RichText::new(t("Rychlé předvolby", "Quick presets"))
                            .font(controls::font(14., true)),
                    );
                }
                for group in 0..2 {
                    ui.columns(3, |cols| {
                        for (i, title) in [
                            t("Tmavé scény", "Dark scenes"),
                            t("Živé barvy", "Vivid"),
                            t("Večer", "Evening"),
                            t("Noční hra", "Night game"),
                            t("Mlha", "Haze"),
                            t("Sníh", "Snow"),
                        ][group * 3..group * 3 + 3]
                            .iter()
                            .enumerate()
                        {
                            let mut profile = preset(group * 3 + i);
                            if !filter {
                                profile.saturation = 0;
                                profile.vibrance = 50;
                            }
                            if action_cell(&mut cols[i], title, c == profile) {
                                c = profile;
                                d.confirm = None;
                                d.feedback.clear();
                            }
                        }
                    });
                }
                let names: Vec<_> = settings
                    .presets
                    .iter()
                    .map(|(name, _)| (name.clone(), name.clone()))
                    .collect();
                if !names.is_empty() {
                    if !small {
                        ui.label(
                            RichText::new(t("Uložené profily", "Saved profiles"))
                                .font(controls::font(14., true)),
                        );
                    }
                    if !names.iter().any(|(name, _)| name == &d.preset) {
                        d.preset = names[0].0.clone();
                    }
                    let prev = d.preset.clone();
                    let row = ui
                        .allocate_space(vec2(ui.available_width(), if small { 31. } else { 40. }))
                        .1;
                    controls::combo(
                        ui,
                        row,
                        "color-profile",
                        t("Uložené profily", "Saved profiles"),
                        &mut d.preset,
                        &names,
                    );
                    if d.preset != prev {
                        d.confirm = None;
                        d.feedback.clear();
                    }
                    ui.columns(3, |cols| {
                        if primary(&mut cols[0], t("Použít", "Apply")) {
                            if let Some((_, saved)) =
                                settings.presets.iter().find(|(n, _)| n == &d.preset)
                            {
                                c = *saved;
                                if !filter {
                                    c.saturation = 0;
                                    c.vibrance = 50;
                                }
                                d.feedback = format!("{} · {}", t("Vybráno", "Selected"), d.preset);
                                d.confirm = None;
                            }
                        }
                        let key = format!("replace:{}", d.preset);
                        let confirm = d.confirm.as_ref() == Some(&key);
                        if action_cell(
                            &mut cols[1],
                            if confirm {
                                t("Potvrdit", "Confirm")
                            } else {
                                t("Přepsat", "Overwrite")
                            },
                            false,
                        ) {
                            if confirm {
                                settings.save_profile(&d.preset, c);
                                d.confirm = None;
                                d.feedback = format!("{} · {}", t("Uloženo", "Saved"), d.preset);
                            } else {
                                d.confirm = Some(key);
                                d.feedback = format!(
                                    "{} · {}",
                                    t(
                                        "Přepsat nastavením monitoru?",
                                        "Replace with current display settings?"
                                    ),
                                    d.preset
                                );
                            }
                        }
                        let key = format!("delete:{}", d.preset);
                        let confirm = d.confirm.as_ref() == Some(&key);
                        if action_cell(
                            &mut cols[2],
                            if confirm {
                                t("Potvrdit", "Confirm")
                            } else {
                                t("Smazat", "Delete")
                            },
                            false,
                        ) {
                            if confirm {
                                settings.presets.retain(|(n, _)| n != &d.preset);
                                d.confirm = None;
                                d.feedback = t("Profil smazán", "Profile deleted").into();
                            } else {
                                d.confirm = Some(key);
                            }
                        }
                    });
                }
                let row = ui
                    .allocate_space(vec2(ui.available_width(), if small { 34. } else { 42. }))
                    .1;
                let b = row.with_min_x(row.right() - if small { 98. } else { 140. });
                if place(
                    ui,
                    row.with_max_x(b.left() - 7.),
                    TextEdit::singleline(&mut d.name)
                        .hint_text(t("Nový název", "New profile name"))
                        .char_limit(64)
                        .margin(Margin::symmetric(8, 4))
                        .vertical_align(Align::Center),
                )
                .changed()
                {
                    d.confirm = None;
                    d.feedback.clear();
                }
                let name = d.name.trim().to_owned();
                let exists = settings.presets.iter().any(|(n, _)| n == &name);
                let key = format!("save:{name}");
                let confirm = d.confirm.as_ref() == Some(&key);
                let title = if confirm {
                    t("Potvrdit", "Confirm")
                } else if exists {
                    t("Přepsat", "Overwrite")
                } else {
                    t("Uložit", "Save")
                };
                let mut save = ui.new_child(UiBuilder::new().max_rect(b));
                if name.is_empty() {
                    save.disable();
                }
                if controls::button(&mut save, b, title, true, true).clicked() {
                    if exists && !confirm {
                        d.confirm = Some(key);
                    } else {
                        settings.save_profile(&name, c);
                        d.preset = name;
                        d.feedback = t("Profil uložen", "Profile saved").into();
                        d.confirm = None;
                        d.name.clear();
                    }
                }
                if !d.feedback.is_empty() && d.error.is_empty() {
                    ui.colored_label(green(), &d.feedback);
                }
            }
        }
        ui.add_space(if small { 3. } else { 8. });
        ui.columns(2, |cols| {
            if cols[0]
                .add_enabled_ui(d.undo.is_some(), |ui| {
                    action_cell(ui, t("Vrátit změnu", "Undo change"), false)
                })
                .inner
            {
                c = d.undo.unwrap_or(before);
            }
            if action_cell(&mut cols[1], t("Výchozí", "Restore defaults"), false) {
                c = Color::default();
                reset = true;
            }
        });
        if c != before || reset {
            if ui.input(|i| i.pointer.primary_down()) {
                d.pending = Some(c);
            } else {
                match commit(device, &before, &c) {
                    Ok(()) => {
                        d.error.clear();
                        d.undo = Some(before);
                        if c == Color::default() {
                            settings.monitors.remove(device);
                        } else {
                            settings.monitors.insert(device.clone(), c);
                        }
                    }
                    Err(e) => {
                        d.feedback.clear();
                        d.error = match e {
                            "filter" => t(
                                "Tato verze macOS barevný filtr nedovoluje.",
                                "This macOS version does not allow the colour filter.",
                            ),
                            _ => t("Monitor nejde nastavit.", "Cannot adjust this monitor."),
                        }
                        .into();
                    }
                }
                ui.ctx().request_repaint();
            }
        }
        if approximate(device) {
            hint(
                ui,
                t(
                    "Monitor nepřijal křivku. Stíny, světla a gama jsou přibližné.",
                    "The display refused the curve. Shadows, highlights and gamma are approximate.",
                ),
            );
        } else if d.tab == 0 && (c.saturation != 0 || c.vibrance != 50) {
            hint(
                ui,
                t(
                    "Sytost a živost dělá vrstva nad obrazem. Je vidět i na snímcích a nahrávkách obrazovky.",
                    "Saturation and vibrance use a layer over the picture. It also shows in screenshots and recordings.",
                ),
            );
        } else if d.tab == 0 {
            hint(
                ui,
                t(
                    "Změny se použijí po puštění posuvníku. Kladné stíny zesvětlí tmavá místa, záporná světla ztlumí jasné plochy.",
                    "Release a slider to apply. Raise shadows for dark areas and lower highlights for bright ones.",
                ),
            );
        } else if d.tab == 1 {
            hint(
                ui,
                t(
                    "Vše mění jen upravenou hodnotu ve všech kanálech. Zobrazené hodnoty vycházejí z červené.",
                    "All links only the adjustment you edit. Values shown are from the red channel.",
                ),
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn profile_updates_and_visibility() {
        let mut s = Settings::default();
        s.save_profile("Game", preset(0));
        s.save_profile("Work", preset(1));
        s.save_profile("Game", preset(3));
        assert_eq!(
            s.presets,
            vec![("Game".into(), preset(3)), ("Work".into(), preset(1))]
        );
        let old: Color = serde_json::from_str(r#"{"shadows":12}"#).unwrap();
        assert_eq!(old.blacks, 0);
        for i in 0..6 {
            let r = ramp(&preset(i));
            assert!(r[..256].windows(2).all(|p| p[0] <= p[1]));
        }
        assert!(ramp(&preset(3))[12] > ramp(&Color::default())[12]);
    }
    #[test]
    fn tone_ranges_and_color_balance() {
        for shadows in [-100, 0, 100] {
            for highlights in [-100, 0, 100] {
                let c = Color {
                    shadows,
                    highlights,
                    ..Default::default()
                };
                let r = ramp(&c);
                assert!(r[..256].windows(2).all(|p| p[0] <= p[1]));
                assert_eq!((r[0], r[255]), (0, 65535));
            }
        }
        let base = ramp(&Color::default());
        let lift = ramp(&Color {
            shadows: 80,
            highlights: -80,
            ..Default::default()
        });
        assert!(lift[50] > base[50] && lift[210] < base[210]);
        let warm = ramp(&Color {
            warmth: 60,
            ..Default::default()
        });
        assert!(warm[640] < warm[128]);
        for factor in [0., 1., 1.6] {
            let m = saturation_matrix(factor);
            // Every output row sums to 1, so grey stays grey.
            for row in m.chunks(5).take(3) {
                assert!((row[0] + row[1] + row[2] - 1.0).abs() < 0.0001);
            }
        }
        assert!(saturation_matrix(1.4)[0] > 1.);
        assert_eq!(saturation_matrix(1.), IDENTITY);
        assert_eq!(wanted(&Color::default(), false), None);
        let vivid = Color {
            vibrance: 100,
            ..Default::default()
        };
        assert!(wanted(&vivid, false).unwrap()[0] > 1.);
        for i in 0..3 {
            assert_ne!(ramp(&preset(i)), base);
        }
    }
    #[test]
    fn channel_link_is_non_destructive() {
        let mut c = Color::default();
        c.rgb[1].brightness = 62;
        c.rgb[2].gamma = 154;
        let old = c;
        edit_channels(&mut c, 0, old.rgb[0]);
        assert_eq!(c, old);
        edit_channels(
            &mut c,
            0,
            Channel {
                contrast: 67,
                ..old.rgb[0]
            },
        );
        assert!(c.rgb.iter().all(|p| p.contrast == 67));
        assert_eq!(c.rgb[1].brightness, 62);
        assert_eq!(c.rgb[2].gamma, 154);
        assert_eq!(serde_json::from_value::<Color>(json!(c)).unwrap(), c);
    }
    #[test]
    fn identity_and_curves() {
        let id = ramp(&Color::default());
        for i in 0..256 {
            assert!(id[i].abs_diff((i * 257) as u16) <= 1, "{i}");
        }
        let mut c = Color::default();
        c.rgb[0].brightness = 70;
        c.rgb[2].gamma = 200;
        let r = ramp(&c);
        assert!(r[128] > id[128]);
        assert_eq!(&r[256..512], &id[256..512]);
        assert!(r[512 + 64] > id[64]);
        // Old settings without a field keep their defaults.
        let old: Settings =
            serde_json::from_str(r#"{"presets":[["CS2",{"vibrance":80}]]}"#).unwrap();
        assert_eq!(old.presets[0].1.rgb, Color::default().rgb);
        let near = |a: [f32; 20], b: [f32; 20]| a.iter().zip(b).all(|(x, y)| (x - y).abs() < 1e-5);
        assert!(near(matrix(&Color::default()), IDENTITY));
        let lift = matrix(&c);
        assert!(lift[4] > 0. && lift[14] > 0. && lift[9].abs() < 1e-5);
        assert!([6, 18].iter().all(|i| (lift[*i] - 1.).abs() < 1e-5) && lift[12] < 1.);
    }
    #[test]
    fn curve_keeps_the_calibration() {
        let bent: tools::Gamma = std::array::from_fn(|_| {
            (0..1024)
                .map(|i| (i as f32 / 1023.).powf(1.1) * 0.9)
                .collect()
        });
        let same = table(&Color::default(), &bent);
        assert!(
            same[0]
                .iter()
                .zip(&bent[0])
                .all(|(a, b)| (a - b).abs() < 1e-5)
        );
        let lifted = table(&preset(0), &bent);
        assert!(lifted[0][100] > bent[0][100] && lifted[0][1023] <= 0.9);
    }
    #[test]
    #[ignore = "Briefly changes and restores the real monitor colours"]
    fn live_gamma_curve() {
        let d = mac::displays().remove(0);
        let c = preset(0);
        let neutral = Color {
            vibrance: 50,
            saturation: 0,
            ..c
        };
        apply(&d.uuid, &neutral).unwrap();
        assert!(shown(&d, &neutral));
        apply(&d.uuid, &Color::default()).unwrap();
    }
}
