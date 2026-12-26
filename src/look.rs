//! Appearance: accent colour, motion, start page, tool order and badges.
//! The defaults keep the original QUANT look.
use super::*;
use controls::{dropdown, hint, number, row, setting};
use layout::{DEFAULT_ACCENT, TEXT, tr};

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Default)]
#[serde(rename_all = "lowercase")]
pub enum Order {
    #[default]
    Default,
    Favorites,
    Used,
    Name,
}
#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(default)]
pub struct Settings {
    /// None is the QUANT green.
    pub accent: Option<[u8; 3]>,
    /// Percent of the normal animation time. 0 = no animations.
    pub motion: u32,
    pub start: String,
    pub order: Order,
    pub hidden: std::collections::BTreeSet<String>,
    pub uses: std::collections::BTreeMap<String, u32>,
    pub corner: usize,
    pub opacity: u8,
    /// Liquid glass: a frosted backdrop behind a see-through background.
    pub glass: bool,
}
impl Default for Settings {
    fn default() -> Self {
        Self {
            accent: None,
            motion: 100,
            start: "tools".into(),
            order: Default::default(),
            hidden: Default::default(),
            uses: Default::default(),
            corner: 0,
            opacity: 91,
            glass: false,
        }
    }
}
impl Settings {
    pub fn badge_alpha(&self) -> u8 {
        (self.opacity.clamp(20, 100) as f32 * 2.55).round() as u8
    }
}
pub fn apply(ctx: &Context, s: &Settings, hwnd: isize) {
    layout::set_accent(s.accent);
    // Only a window created as transparent can show the backdrop.
    let on = s.glass && glass::READY.load(SeqCst);
    layout::set_glass(on);
    glass::attach(hwnd, on);
    let time = if system_motion() {
        layout::MOTION * s.motion.min(300) as f32 / 100.
    } else {
        0.
    };
    ctx.style_mut(|style| {
        style.animation_time = time;
        style.scroll_animation = if time > 0. {
            Default::default()
        } else {
            eframe::egui::style::ScrollAnimation::none()
        };
        layout::surfaces(&mut style.visuals);
    });
}
/// False when "Reduce motion" is on in the accessibility settings.
#[cfg(target_os = "macos")]
fn system_motion() -> bool {
    !quant::mac::reduce_motion() || cfg!(test)
}
/// False when animations are turned off in Windows accessibility settings.
#[cfg(windows)]
fn system_motion() -> bool {
    let mut on = 1i32;
    unsafe {
        SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, (&raw mut on).cast(), 0);
    }
    on != 0 || cfg!(test)
}
const ACCENTS: [[u8; 3]; 6] = [
    [120, 180, 255],
    [178, 150, 255],
    [255, 140, 190],
    [255, 174, 102],
    [255, 214, 102],
    [236, 236, 242],
];
impl App {
    pub fn look_ui(&mut self, ui: &mut Ui) {
        let en = self.p.en;
        let t = |a, b| tr(en, a, b);
        let small = controls::compact(ui);
        let before = self.p.look.clone();
        let look = &mut self.p.look;
        let step = if small { 24. } else { 32. };
        let count = ACCENTS.len() + 2;
        let (_, area) = row(
            ui,
            t("Barva", "Accent colour"),
            "",
            step * count as f32,
            true,
        );
        let choices = std::iter::once(None).chain(ACCENTS.into_iter().map(Some));
        for (i, choice) in choices.enumerate() {
            let c = choice.map_or(DEFAULT_ACCENT, |[r, g, b]| Color32::from_rgb(r, g, b));
            let at = pos2(area.left() + step * (i as f32 + 0.5), area.center().y);
            let res = ui
                .interact(
                    Rect::from_center_size(at, Vec2::splat(step)),
                    ui.id().with(("accent", i)),
                    Sense::click(),
                )
                .on_hover_cursor(CursorIcon::PointingHand);
            let on = look.accent == choice;
            res.widget_info(|| {
                WidgetInfo::selected(WidgetType::RadioButton, true, on, format!("#{i}"))
            });
            let over = controls::hover(ui.ctx(), res.id, res.hovered() || res.has_focus());
            let radius = if small { 7. } else { 9. };
            ui.painter()
                .circle_filled(at, radius + 3.5, c.gamma_multiply(0.3 * over));
            ui.painter().circle_filled(at, radius, c);
            let ring = controls::hover(ui.ctx(), res.id.with("on"), on);
            if ring > 0. {
                ui.painter().circle_stroke(
                    at,
                    radius + 3.5,
                    Stroke::new(1.5_f32, TEXT.gamma_multiply(ring)),
                );
            }
            if res.clicked() {
                look.accent = choice;
            }
        }
        let [r, g, b, _] = layout::green().to_array();
        let mut custom = look.accent.unwrap_or([r, g, b]);
        let cell = Rect::from_center_size(
            pos2(area.right() - step * 0.5, area.center().y),
            Vec2::splat(step - 4.),
        );
        let mut picker = ui.new_child(
            UiBuilder::new()
                .max_rect(cell)
                .layout(Layout::centered_and_justified(Direction::TopDown)),
        );
        picker.spacing_mut().interact_size = cell.size();
        let edit = picker.color_edit_button_srgb(&mut custom);
        controls::tooltip(&edit, t("Vlastní barva", "Custom colour"));
        if edit.changed() {
            look.accent = Some(custom);
        }

        let mut motion = look.motion.to_string();
        dropdown(
            ui,
            "motion",
            t("Animace", "Animations"),
            &mut motion,
            &[
                ("0".into(), t("Vypnuté", "Off").into()),
                ("60".into(), t("Rychlé", "Fast").into()),
                ("100".into(), t("Normální", "Normal").into()),
                ("180".into(), t("Plynulé", "Relaxed").into()),
            ],
        );
        look.motion = motion.parse().unwrap_or(100);
        if !system_motion() {
            controls::hint(
                ui,
                t(
                    if cfg!(target_os = "macos") { "Animace jsou vypnuté v nastavení macOS." } else { "Animace jsou vypnuté v nastavení Windows." },
                    if cfg!(target_os = "macos") { "Animations are turned off in macOS settings." } else { "Animations are turned off in Windows settings." },
                ),
            );
        }
        dropdown(
            ui,
            "start-page",
            t("Po otevření ukázat", "Open on"),
            &mut look.start,
            &[
                ("tools".into(), t("Nástroje", "Tools").into()),
                ("favorites".into(), t("Oblíbené", "Favorites").into()),
                ("library".into(), t("Knihovna", "Library").into()),
                ("clipping".into(), t("Klipování", "Clipping").into()),
                ("capture".into(), t("Nahrávání", "Recording").into()),
            ],
        );
        let orders = [Order::Default, Order::Favorites, Order::Used, Order::Name];
        let mut order = orders
            .iter()
            .position(|o| *o == look.order)
            .unwrap_or(0)
            .to_string();
        dropdown(
            ui,
            "tool-order",
            t("Pořadí nástrojů", "Tool order"),
            &mut order,
            &[
                ("0".into(), t("Výchozí", "Default").into()),
                ("1".into(), t("Oblíbené první", "Favorites first").into()),
                ("2".into(), t("Nejpoužívanější", "Most used").into()),
                ("3".into(), t("Podle abecedy", "Alphabetical").into()),
            ],
        );
        look.order = orders[order.parse::<usize>().unwrap_or(0).min(3)];
        let mut corner = look.corner.to_string();
        dropdown(
            ui,
            "badge-corner",
            t("Roh pro stav záznamu", "Capture badge corner"),
            &mut corner,
            &[
                ("0".into(), t("Vpravo nahoře", "Top right").into()),
                ("1".into(), t("Vlevo nahoře", "Top left").into()),
                ("2".into(), t("Vpravo dole", "Bottom right").into()),
                ("3".into(), t("Vlevo dole", "Bottom left").into()),
            ],
        );
        look.corner = corner.parse().unwrap_or(0);
        number(
            ui,
            t("Krytí stavu (%)", "Badge opacity (%)"),
            &mut look.opacity,
            20,
            100,
        );
        if look.hidden.is_empty() {
            hint(
                ui,
                t(
                    "Nástroj skryješ pravým tlačítkem v nabídce. Hledání ho najde i potom.",
                    "Right-click a tool in the menu to hide it. Search still finds it.",
                ),
            );
        } else {
            let mut show = false;
            let label = format!(
                "{} ({})",
                t("Skryté nástroje", "Hidden tools"),
                look.hidden.len()
            );
            if setting(
                ui,
                &mut show,
                &label,
                t(
                    "Zapnutím je vrátíš do nabídky.",
                    "Switch on to bring them back.",
                ),
                false,
            ) {
                look.hidden.clear();
            }
        }
        let mut glass = look.glass;
        if setting(
            ui,
            &mut glass,
            t("Liquid glass", "Liquid glass"),
            t(
                if cfg!(target_os = "macos") { "Průsvitné pozadí s rozmazaným sklem. Nefunguje, když je v macOS zapnuté Snížit průhlednost." } else { "Průsvitné pozadí s rozmazaným sklem. Zapne se po restartu QUANT. Potřebuje zapnuté efekty průhlednosti ve Windows." },
                if cfg!(target_os = "macos") { "A see-through background with frosted glass. It needs Reduce transparency turned off in macOS." } else { "A see-through background with frosted glass. It turns on after you restart QUANT. Needs transparency effects in Windows." },
            ),
            false,
        ) {
            look.glass = glass;
        }
        ui.add_space(8.);
        if layout::action_cell(ui, t("Výchozí vzhled", "Reset look"), false) {
            *look = Settings {
                hidden: std::mem::take(&mut look.hidden),
                uses: std::mem::take(&mut look.uses),
                ..Default::default()
            };
        }
        if *look != before {
            apply(ui.ctx(), look, self.a.hwnd);
            ui.ctx().request_repaint();
        }
    }
}

#[cfg(test)]
#[cfg_attr(target_os = "macos", path = "macos/look_tests.rs")]
#[cfg_attr(not(target_os = "macos"), path = "look_tests.rs")]
mod tests;
