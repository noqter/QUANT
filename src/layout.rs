use super::*;
use controls::{font, tabs};
use look::Order;
/// Length of a normal move, in seconds. See the lengths in `controls`.
pub const MOTION: f32 = 0.15;
pub const BG: Color32 = Color32::from_rgb(11, 11, 14);
pub const PANEL: Color32 = Color32::from_rgb(19, 19, 22);
pub const FIELD: Color32 = Color32::from_rgb(25, 25, 29);
pub const LINE: Color32 = Color32::from_rgb(40, 40, 46);
pub const TEXT: Color32 = Color32::from_rgb(247, 247, 250);
pub const MUTED: Color32 = Color32::from_rgb(182, 182, 191);
pub const DEFAULT_ACCENT: Color32 = Color32::from_rgb(96, 229, 160);
pub const RED: Color32 = Color32::from_rgb(255, 116, 126);
static ACCENT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(u32::MAX);
static GLASS: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
/// The background of the liquid glass look.
pub fn glass_bg() -> Color32 {
    Color32::from_rgba_unmultiplied(11, 11, 14, if cfg!(target_os = "macos") { 56 } else { 130 })
}
/// The sidebar of the liquid glass look, darker for its grey labels.
pub fn glass_side() -> Color32 {
    Color32::from_rgba_unmultiplied(16, 16, 19, if cfg!(target_os = "macos") { 112 } else { 100 })
}
/// The background. With liquid glass it keeps some transparency, so the
/// frosted backdrop of the system shows through.
pub fn bg() -> Color32 {
    if glass() { glass_bg() } else { BG }
}
/// The glass of macOS shows through cards and inputs too, the one of Windows only
/// through the page.
pub fn liquid() -> bool {
    cfg!(target_os = "macos") && glass()
}
/// A surface of the page. Over liquid glass only this share of it stays.
fn clear(c: Color32, share: f32) -> Color32 {
    if liquid() { c.gamma_multiply(share) } else { c }
}
/// The white on inputs over liquid glass.
pub const SHEEN: f32 = 0.07;
/// How much of a card stays over liquid glass.
pub const CARD: f32 = 0.5;
/// Cards and bars.
pub fn panel() -> Color32 {
    clear(PANEL, CARD)
}
/// Inputs and buttons on a card.
pub fn field_bg() -> Color32 {
    if liquid() { Color32::WHITE.gamma_multiply(SHEEN) } else { FIELD }
}
pub fn edge() -> Color32 {
    if liquid() { Color32::WHITE.gamma_multiply(0.13) } else { LINE }
}
/// Controls that lie right on the background.
pub fn base() -> Color32 {
    clear(BG, 0.)
}
/// A card or a button under the mouse.
pub fn raised() -> Color32 {
    if liquid() { Color32::from_rgb(80, 80, 90).gamma_multiply(0.55) } else { Color32::from_rgb(33, 33, 38) }
}
/// Colours of the standard controls.
pub fn surfaces(v: &mut Visuals) {
    v.panel_fill = bg();
    v.extreme_bg_color = field_bg();
    v.faint_bg_color = field_bg();
    v.widgets.inactive.weak_bg_fill = field_bg();
    v.widgets.inactive.bg_fill = field_bg();
    v.widgets.inactive.bg_stroke = Stroke::new(1.0_f32, if liquid() { edge() } else { Color32::from_rgb(48, 48, 54) });
    v.widgets.noninteractive.bg_stroke = Stroke::new(1.0_f32, edge());
    v.selection.bg_fill = selected();
}
/// Moves the window with the mouse.
pub fn drag(ui: &Ui) {
    #[cfg(target_os = "macos")]
    {
        let _ = ui;
        quant::mac::window_drag()
    }
    #[cfg(not(target_os = "macos"))]
    ui.ctx().send_viewport_cmd(ViewportCommand::StartDrag)
}
/// The key of the shortcuts inside the window.
pub const CMD: Modifiers = if cfg!(target_os = "macos") { Modifiers::COMMAND } else { Modifiers::CTRL };
/// Behind selected text. Grey would be lost in the grey of the glass.
fn selected() -> Color32 {
    if liquid() { marked(green()) } else { Color32::from_gray(72) }
}
pub fn marked(accent: Color32) -> Color32 {
    accent.lerp_to_gamma(BG, 0.55)
}
pub fn glass() -> bool {
    GLASS.load(SeqCst)
}
pub fn set_glass(on: bool) {
    GLASS.store(on, SeqCst)
}
/// The accent colour. Green unless the user picked another one.
pub fn green() -> Color32 {
    let [r, g, b, a] = ACCENT.load(SeqCst).to_le_bytes();
    if a == 0 {
        Color32::from_rgb(r, g, b)
    } else {
        DEFAULT_ACCENT
    }
}
pub fn bright() -> Color32 {
    green().lerp_to_gamma(Color32::WHITE, 0.32)
}
pub fn set_accent(c: Option<[u8; 3]>) {
    ACCENT.store(
        c.map_or(u32::MAX, |[r, g, b]| u32::from_le_bytes([r, g, b, 0])),
        SeqCst,
    );
}
/// The colour of the icon of a tool.
pub fn tint(tool: &V, group: &str) -> Color32 {
    match group {
        "audio" => Color32::from_rgb(240, 185, 119),
        "video" => Color32::from_rgb(133, 188, 255),
        "utils" => DEFAULT_ACCENT,
        "time" => Color32::from_rgb(114, 216, 224),
        "text" => Color32::from_rgb(188, 178, 255),
        _ if tool["category"] == "images" => Color32::from_rgb(218, 162, 241),
        _ => Color32::from_rgb(252, 156, 165),
    }
}
pub fn tr(en: bool, c: &'static str, e: &'static str) -> &'static str {
    if en { e } else { c }
}
/// A size of the expanded layout, from `tight` in a small window to `full`.
fn roomy(width: f32, tight: f32, full: f32) -> f32 {
    remap_clamp(width, 760.0..=980.0, tight..=full)
}
#[cfg(target_os = "macos")]
const FONTS: &str = "/System/Library/Fonts";
#[cfg(windows)]
fn windows_font(file: &str) -> PathBuf {
    PathBuf::from(std::env::var_os("WINDIR").unwrap_or("C:/Windows".into())).join("Fonts").join(file)
}
pub fn theme(ctx: &Context) -> HashMap<String, TextureHandle> {
    // QUANT has only a dark look. Without this egui follows the system and replaces
    // the style below with its own light one, under the same white labels.
    ctx.set_theme(eframe::egui::Theme::Dark);
    let mut fonts = FontDefinitions::default();
    // The last resort, for the symbol library.
    #[cfg(target_os = "macos")]
    {
        if let Ok(bytes) = fs::read(Path::new(FONTS).join("Apple Symbols.ttf")) {
            fonts.font_data.insert("symbols".into(), FontData::from_owned(bytes).into());
            fonts.families.get_mut(&FontFamily::Proportional).unwrap().push("symbols".into());
        }
        // The system font has the signs of the modifier keys in full size.
        if let Ok(bytes) = fs::read(Path::new(FONTS).join("SFNS.ttf")) {
            fonts.font_data.insert("system".into(), FontData::from_owned(bytes).into());
            fonts.families.get_mut(&FontFamily::Proportional).unwrap().insert(0, "system".into());
        }
        let data = fs::read(Path::new(FONTS).join("HelveticaNeue.ttc"));
        // Faces of the collection: 0 regular, 10 medium, 1 bold.
        for (family, name, index) in [
            (FontFamily::Proportional, "regular", 0),
            (FontFamily::Name("bold".into()), "bold", 10),
            (FontFamily::Name("display".into()), "display", 1),
        ] {
            let mut names = fonts.families[&FontFamily::Proportional].clone();
            if let Ok(bytes) = &data {
                fonts.font_data.insert(
                    name.into(),
                    FontData { index, ..FontData::from_owned(bytes.clone()) }
                        .tweak(eframe::egui::epaint::text::FontTweak {
                            scale: 1.04,
                            ..Default::default()
                        })
                        .into(),
                );
                names.insert(0, name.into());
            }
            fonts.families.insert(family, names);
        }
    }
    #[cfg(windows)]
    {
        if let Ok(bytes) = fs::read(windows_font("seguisym.ttf")) {
            fonts.font_data.insert("symbols".into(), FontData::from_owned(bytes).into());
            fonts.families.get_mut(&FontFamily::Proportional).unwrap().push("symbols".into());
        }
        for (family, name, path) in [
            (FontFamily::Proportional, "regular", "segoeui.ttf"),
            (FontFamily::Name("bold".into()), "bold", "seguisb.ttf"),
            (
                FontFamily::Name("display".into()),
                "display",
                "segoeuib.ttf",
            ),
        ] {
            let data = fs::read(windows_font(path));
            let mut names = fonts.families[&FontFamily::Proportional].clone();
            if let Ok(bytes) = data {
                fonts.font_data.insert(
                    name.into(),
                    FontData::from_owned(bytes)
                        .tweak(eframe::egui::epaint::text::FontTweak {
                            scale: 1.04,
                            ..Default::default()
                        })
                        .into(),
                );
                names.insert(0, name.into());
            }
            fonts.families.insert(family, names);
        }
    }
    ctx.set_fonts(fonts);
    let mut style = Style::default();
    style.visuals = Visuals::dark();
    let v = &mut style.visuals;
    v.override_text_color = Some(TEXT);
    v.interact_cursor = Some(CursorIcon::PointingHand);
    style.interaction.tooltip_delay = 0.8;
    style.interaction.tooltip_grace_time = 0.;
    style.spacing.tooltip_width = 300.;
    v.window_fill = PANEL;
    surfaces(v);
    v.selection.stroke = Stroke::new(1.0_f32, TEXT);
    v.widgets.hovered.weak_bg_fill = Color32::from_rgb(41, 41, 46);
    v.widgets.hovered.bg_stroke = Stroke::new(1.0_f32, Color32::from_rgb(74, 74, 84));
    v.widgets.active.weak_bg_fill = Color32::from_rgb(51, 51, 59);
    v.widgets.active.bg_stroke = Stroke::new(1.0_f32, Color32::from_rgb(95, 95, 107));
    v.widgets.open.weak_bg_fill = Color32::from_rgb(37, 37, 43);
    v.widgets.open.bg_stroke = v.widgets.hovered.bg_stroke;
    style
        .text_styles
        .insert(TextStyle::Small, FontId::proportional(12.));

    for w in [
        &mut v.widgets.inactive,
        &mut v.widgets.hovered,
        &mut v.widgets.active,
        &mut v.widgets.open,
        &mut v.widgets.noninteractive,
    ] {
        w.corner_radius = CornerRadius::same(8);
        w.expansion = 0.;
    }
    v.hyperlink_color = TEXT;
    style.text_styles.insert(TextStyle::Button, font(13., true));
    style.text_styles.insert(TextStyle::Body, font(14., false));
    style.spacing.item_spacing = vec2(6., 7.);
    style.spacing.interact_size.y = 29.;
    style.spacing.button_padding = vec2(9., 4.);
    style.animation_time = MOTION;
    ctx.set_style(style);
    let mut raw: HashMap<String, String> =
        serde_json::from_str(include_str!("../ui/icons.json")).unwrap();
    raw.insert(
        "starred".into(),
        raw["favorites"].replace("<path ", r#"<path fill="currentColor" "#),
    );
    let mut icons = HashMap::new();
    for (id, parts) in raw {
        let xml = format!(
            r##"<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 24 24" fill="none" stroke="#fff" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round">{}</svg>"##,
            parts.replace("currentColor", "#fff")
        );
        let tree = resvg::usvg::Tree::from_str(&xml, &Default::default()).unwrap();
        let mut map = resvg::tiny_skia::Pixmap::new(48, 48).unwrap();
        resvg::render(&tree, Default::default(), &mut map.as_mut());
        icons.insert(
            id.clone(),
            ctx.load_texture(
                id,
                ColorImage::from_rgba_premultiplied([48, 48], map.data()),
                Default::default(),
            ),
        );
    }
    let logo = logo();
    icons.insert(
        "brand".into(),
        ctx.load_texture(
            "brand",
            ColorImage::from_rgba_unmultiplied([logo.width as _, logo.height as _], &logo.rgba),
            Default::default(),
        ),
    );
    // The large one is only for the guide of the macOS app.
    #[cfg(target_os = "macos")]
    {
        let mark = image::load_from_memory(include_bytes!("../ui/macos/mark.png")).unwrap().into_rgba8();
        let img = ColorImage::from_rgba_unmultiplied([mark.width() as _, mark.height() as _], &mark);
        icons.insert("mark".into(), ctx.load_texture("mark", img, Default::default()));
    }
    icons
}
fn text(p: &Painter, pos: Pos2, s: &str, size: f32, c: Color32, bold: bool) {
    p.text(
        pos,
        Align2::LEFT_CENTER,
        s,
        FontId::new(
            size,
            if bold && size >= 15.5 {
                FontFamily::Name("display".into())
            } else if bold {
                FontFamily::Name("bold".into())
            } else {
                FontFamily::Proportional
            },
        ),
        c,
    );
}
/// Hover fill. `Color32::TRANSPARENT` leaves what is below visible.
fn fade(ui: &Ui, r: Rect, c: Color32, rs: &Response, rad: u8) -> f32 {
    let amt = controls::hover(ui.ctx(), rs.id, rs.hovered());
    ui.painter()
        .rect_filled(r, rad, c.lerp_to_gamma(raised(), amt));
    amt
}
pub fn primary(ui: &mut Ui, label: &str) -> bool {
    action_cell(ui, label, true)
}
pub fn action_cell(ui: &mut Ui, label: &str, primary: bool) -> bool {
    let r = ui
        .allocate_space(vec2(
            ui.available_width(),
            if controls::compact(ui) { 34. } else { 44. },
        ))
        .1;
    controls::button(ui, r, label, primary, primary).clicked()
}
pub fn field(ui: &mut Ui, name: &str, s: &mut String) {
    ui.label(name);
    ui.add(
        TextEdit::singleline(s)
            .margin(Margin::symmetric(8, 6))
            .desired_width(f32::INFINITY),
    );
}
pub fn choose(ui: &mut Ui, id: &str, label: &str, v: &mut String, choices: &[(String, String)]) {
    if choices.is_empty() {
        return;
    }
    if !label.is_empty() {
        ui.label(
            RichText::new(label).font(font(if controls::compact(ui) { 13. } else { 14. }, true)),
        );
    }
    if choices.len() <= 5
        && choices.iter().all(|(_, name)| {
            ui.painter()
                .layout_no_wrap(
                    name.clone(),
                    font(if controls::compact(ui) { 12. } else { 13. }, true),
                    TEXT,
                )
                .size()
                .x
                + 24.
                < ui.available_width() / choices.len() as f32
        })
    {
        let mut current = choices.iter().position(|(key, _)| key == v).unwrap_or(0);
        let r = ui
            .allocate_space(vec2(
                ui.available_width(),
                if controls::compact(ui) { 31. } else { 40. },
            ))
            .1;
        let w = (r.width() + 6.) / choices.len() as f32;
        for (i, (_, label)) in choices.iter().enumerate() {
            let b = Rect::from_min_size(r.min + vec2(i as f32 * w, 0.), vec2(w - 6., r.height()));
            let active = current == i;
            if controls::choice(ui, b, label, active).clicked() {
                current = i;
                *v = choices[i].0.clone()
            }
        }
    } else {
        let r = ui
            .allocate_space(vec2(
                ui.available_width(),
                if controls::compact(ui) { 31. } else { 38. },
            ))
            .1;
        controls::combo(ui, r, id, label, v, choices);
    }
}
fn search_id() -> Id {
    Id::new("tool-search")
}
pub(super) fn fold(s: &str) -> String {
    s.to_lowercase()
        .chars()
        .map(|c| match c {
            'á' => 'a',
            'č' => 'c',
            'ď' => 'd',
            'é' | 'ě' => 'e',
            'í' => 'i',
            'ň' => 'n',
            'ó' => 'o',
            'ř' => 'r',
            'š' => 's',
            'ť' => 't',
            'ú' | 'ů' => 'u',
            'ý' => 'y',
            'ž' => 'z',
            _ => c,
        })
        .collect()
}
pub(super) fn matches_query(t: &V, q: &str) -> bool {
    if q.trim().is_empty() {
        return true;
    }
    let text = fold(&format!("{} {} {}", t["title"], t["tags"], t["sub"]));
    q.split_whitespace().all(|word| text.contains(word))
}
// Keep the scrollbar in the window gutter, outside the clickable cards and stars
// and inside the edge that resizes the window.
/// `page` names what is shown. Another page fades in, while `key` may also hold
/// a filter that changes with every typed letter.
fn scroll(
    ui: &mut Ui,
    page: impl std::hash::Hash,
    key: impl std::hash::Hash,
    reset: bool,
    draw: impl FnOnce(&mut Ui),
) {
    // Only the opacity changes. The page is laid out once, in its final place.
    let shown = controls::enter(ui.ctx(), Id::new("page"), Id::new(page).value());
    let region = ui.available_rect_before_wrap();
    let full = region.with_max_x(ui.ctx().input(|i| i.screen_rect().right()) - resize::EDGE as f32);
    let mut surface = ui.new_child(UiBuilder::new().max_rect(full));
    surface.multiply_opacity(0.25 + 0.75 * shown);
    let theme = ui.style().clone();
    let colors = &mut surface.visuals_mut().widgets;
    colors.inactive.bg_fill = Color32::from_rgb(64, 64, 71);
    colors.hovered.bg_fill = Color32::from_rgb(91, 91, 101);
    colors.active.bg_fill = Color32::from_rgb(122, 122, 133);
    let bar = &mut surface.spacing_mut().scroll;
    bar.floating = true;
    bar.floating_allocated_width = 0.;
    bar.bar_width = 6.;
    bar.floating_width = 6.;
    bar.bar_outer_margin = 0.;
    bar.handle_min_length = 25.;
    bar.foreground_color = false;
    bar.dormant_background_opacity = 0.;
    bar.active_background_opacity = 0.;
    bar.interact_background_opacity = 0.;
    bar.dormant_handle_opacity = 1.;
    bar.active_handle_opacity = 1.;
    bar.interact_handle_opacity = 1.;
    let mut scroller = ScrollArea::vertical()
        .id_salt(key)
        .auto_shrink([false, false]);
    if reset {
        scroller = scroller.vertical_scroll_offset(0.);
    }
    scroller.show(&mut surface, |content| {
        content.set_style(theme);
        content.set_max_width(region.width());
        content.set_clip_rect(content.clip_rect().intersect(region.expand2(vec2(1., 0.))));
        draw(content)
    });
}
impl App {
    pub(super) fn open_tool(&mut self, i: usize) {
        if !self.tab_for(i) {
            return;
        }
        self.selected = i;
        if let Some(id) = self.items[i]["id"].as_str() {
            let uses = self.p.look.uses.entry(id.into()).or_default();
            *uses = uses.saturating_add(1);
        }
        self.tool = Default::default();
        self.click_session.confirm_clear = false;
        self.display.confirm_reset();
        self.paths.clear();
        #[cfg(target_os = "macos")]
        let found = if self.searching { std::mem::take(&mut self.search) } else { String::new() };
        self.go(self.tool_page(i));
        #[cfg(target_os = "macos")]
        {
            self.found = found;
        }
    }
    /// To the list or the search that led here.
    pub(super) fn go_back(&mut self) {
        #[cfg(target_os = "macos")]
        let found = std::mem::take(&mut self.found);
        #[cfg(target_os = "macos")]
        self.go(if self.from_favorites && self.page != "favorites" { "favorites" } else { "tools" });
        #[cfg(not(target_os = "macos"))]
        self.go("tools");
        #[cfg(target_os = "macos")]
        if !found.is_empty() {
            self.searching = true;
            self.search = found;
            self.a.ctx.memory_mut(|m| m.request_focus(search_id()));
        }
    }

    /// Switches between Compact and Expanded after the current frame. Half of a
    /// frame in each layout would flash for a moment.
    pub fn toggle(&mut self) {
        self.flip = true;
        self.a.ctx.request_repaint();
    }
    fn switch_mode(&mut self) {
        let ctx = &self.a.ctx;
        // Native SW_RESTORE after a tray launch does not update winit's
        // VISIBLE flag. Resizable and the size limits reapply it, hiding the
        // restored window.
        ctx.send_viewport_cmd(ViewportCommand::Visible(true));
        // On macOS the new size is enough, see `window_zoom`.
        if cfg!(not(target_os = "macos")) && ctx.input(|i| i.viewport().maximized.unwrap_or(false)) {
            ctx.send_viewport_cmd(ViewportCommand::Maximized(false));
        }
        self.p.compact = !self.p.compact;
        self.fit_window();
    }
    /// Gives the window the size and place of the current mode.
    pub fn fit_window(&mut self) {
        let ctx = &self.a.ctx;
        ctx.send_viewport_cmd(ViewportCommand::Resizable(true));
        // The limits of the new mode follow once the window has its size.
        self.limits = None;
        ctx.send_viewport_cmd(ViewportCommand::MinInnerSize(resize::limits(true, false).0));
        ctx.send_viewport_cmd(ViewportCommand::MaxInnerSize(Vec2::INFINITY));
        let size = resize::fit(
            self.p.compact,
            self.p.free_size,
            if self.p.compact {
                self.p.compact_size
            } else {
                self.p.size
            },
        );
        let saved = self.p.positions[self.p.compact as usize].map(Pos2::from);
        if let Some(at) = self.window_anchor(saved, size) {
            ctx.send_viewport_cmd(ViewportCommand::OuterPosition(at))
        }
        // One step to the final size. Growing the window frame by frame would lay
        // out every size between the modes. The new page fades in instead.
        ctx.send_viewport_cmd(ViewportCommand::InnerSize(size));
        ctx.request_repaint();
    }
    #[cfg(target_os = "macos")]
    pub fn window_anchor(&self, saved: Option<Pos2>, size: Vec2) -> Option<Pos2> {
        if self.a.hwnd == 0 {
            return saved;
        }
        let center = self.a.ctx.input(|i| i.viewport().outer_rect.map(|r| r.center()));
        let scale = self.a.ctx.zoom_factor();
        let displays = quant::mac::displays();
        let screen = |r: RECT| {
            Rect::from_min_max(pos2(r.left as f32, r.top as f32), pos2(r.right as f32, r.bottom as f32)) / scale
        };
        let work = displays
            .iter()
            .find(|d| center.is_some_and(|c| screen(d.rect).contains(c)))
            .or(displays.first())
            .map(|d| screen(d.work));
        let Some(Rect { min, max }) = work else {
            return saved;
        };
        let bounds = Rect::from_min_max(min, max);
        let center = center.unwrap_or(bounds.center());
        let target = saved
            .filter(|p| bounds.contains(*p))
            .unwrap_or(center - size / 2.);
        Some(target.clamp(min, (max - size).max(min)))
    }
    #[cfg(windows)]
    fn window_anchor(&self, saved: Option<Pos2>, size: Vec2) -> Option<Pos2> {
        use windows_sys::Win32::Graphics::Gdi::*;
        let h = self.a.hwnd as _;
        if self.a.hwnd == 0 {
            return saved;
        }
        let mut info = MONITORINFO {
            cbSize: size_of::<MONITORINFO>() as _,
            ..Default::default()
        };
        if unsafe { GetMonitorInfoW(MonitorFromWindow(h, MONITOR_DEFAULTTONEAREST), &mut info) }
            == 0
        {
            return saved;
        }
        let work = info.rcWork;
        let scale = self.a.ctx.pixels_per_point();
        let min = pos2(work.left as f32 / scale, work.top as f32 / scale);
        let max = pos2(work.right as f32 / scale, work.bottom as f32 / scale);
        let bounds = Rect::from_min_max(min, max);
        let center = self
            .a
            .ctx
            .input(|i| i.viewport().outer_rect.map(|r| r.center()))
            .unwrap_or(bounds.center());
        let target = saved
            .filter(|p| bounds.contains(*p))
            .unwrap_or(center - size / 2.);
        Some(target.clamp(min, (max - size).max(min)))
    }
    pub fn go(&mut self, id: &str) {
        self.limiter.leave();
        self.voice.stop();
        self.connect.stop();
        if self.suite.portal.sharing() {
            self.suite.portal.stop();
        }
        self.storage.leave();
        let items = &self.items;
        if self.tabs.has(|i| matches!(items[i]["type"].as_str(), Some("ocr" | "translate"))) {
            self.vision.pause();
        } else {
            self.vision = Default::default();
        }
        if !matches!(id, "tools" | "favorites") {
            self.tabs.adding = false;
        }
        #[cfg(target_os = "macos")]
        if matches!(id, "tools" | "favorites") {
            self.from_favorites = id == "favorites";
        }
        self.sorter.leave();
        self.phone.leave();
        self.mixer.stop_listening();
        self.cancel_file_edit();
        self.files.picked.clear();
        self.files.feedback = None;
        self.preview = None;
        self.cancel_bind();
        if id == "library" {
            self.library_load()
        }
        if id == "settings" {
            self.record.keys_page = false;
            self.record.status_page = false;
            self.record.look_page = false;
        }
        if matches!(id, "capture" | "clipping") {
            self.record.tab = 0;
            self.sources()
        }
        self.page = id.into();
        self.notice.clear();
        self.search.clear();
        #[cfg(target_os = "macos")]
        self.found.clear();
        self.searching = false;
    }
    pub fn icon(&self, p: &Painter, key: &str, pos: Pos2, d: f32, c: Color32) {
        if let Some(t) = self.icons.get(key) {
            p.image(
                t.id(),
                Rect::from_center_size(pos, Vec2::splat(d)),
                Rect::from_min_max(pos2(0., 0.), pos2(1., 1.)),
                c,
            );
        }
    }
    pub fn brand_label(&self, p: &Painter, c: Pos2, small: bool, narrow: bool) {
        self.icon(p, "brand", c, if small { 21. } else { 27. }, TEXT);
        text(
            p,
            c + vec2(if small { 19. } else { 23. }, 0.),
            "QUANT",
            if small {
                16.
            } else if narrow {
                18.
            } else {
                21.
            },
            TEXT,
            true,
        );
    }
    fn nav(&mut self, ui: &mut Ui) {
        let small = self.p.compact || controls::compact(ui);
        let en = self.p.en;
        let r = ui.max_rect();
        let hh = if small {
            45.
        } else {
            roomy(ui.ctx().screen_rect().width(), 59., 86.)
        };
        let ox = if small || r.width() < 150. { 7. } else { 13. };
        let state = self.a.hub.view();
        let active = state.recording || state.replay || state.saving > 0;
        // Reserve a separate activity row above Settings, even at minimum window height.
        let bottom = r.bottom() - if small { 6. } else { 10. };
        let rows = if state.recording { 8. } else { 7. };
        let badge_height = if small { 25. } else { 31. };
        let reserve = if active { badge_height + 10. } else { 0. };
        let pitch = if small {
            30.0_f32
        } else {
            45.0_f32.min((r.height() - hh - 12.) / 8.)
        };
        let h = pitch.min((bottom - r.top() - hh - reserve) / rows);
        let brand = Rect::from_min_size(r.min, vec2(r.width(), hh));
        let mid = brand.center().y;
        let grab = ui.interact(brand, ui.id().with("brand"), Sense::drag());
        if grab.drag_started() {
            layout::drag(ui)
        }
        self.brand_label(
            ui.painter(),
            pos2(ox + if small { 19. } else { 25. }, mid),
            small,
            r.width() < 150.,
        );
        let recording = state.recording;
        let mut pill = None;
        let mut labels = vec![];
        if active {
            let label = if recording {
                format!("REC  {}", overlay::elapsed(state.elapsed))
            } else if state.saving > 0 {
                tr(en, "Ukládám…", "Saving…").into()
            } else if state.sleeping {
                tr(en, "Klipy · čekám", "Clips · idle").into()
            } else if !state.ready {
                tr(en, "Klipy · start", "Clips · starting").into()
            } else {
                format!(
                    "{}  ·  {} s",
                    tr(en, "Klipy", "Clips"),
                    self.p.record.seconds
                )
            };
            let rect = Rect::from_min_size(
                pos2(r.left() + ox, bottom - 3. * h - badge_height - 5.),
                vec2(r.width() - 2. * ox, badge_height),
            );
            let status = ui
                .interact(rect, ui.id().with("status"), Sense::click())
                .on_hover_cursor(CursorIcon::PointingHand);
            let accent = if recording { RED } else { green() };
            let over = controls::hover(ui.ctx(), status.id, status.hovered());
            let tint = 0.09 + 0.09 * over;
            ui.painter()
                .rect_filled(rect, 7, base().lerp_to_gamma(accent, tint));
            ui.painter().circle_filled(
                rect.left_center() + vec2(if small { 12. } else { 15. }, 0.),
                3.,
                accent,
            );
            let line = controls::single_line(
                ui,
                &label,
                controls::font(if small { 11.5 } else { 13. }, true),
                accent,
                rect.width() - 27.,
            );
            ui.painter().galley(
                rect.center() + vec2(6., 0.) - line.size() * 0.5,
                line,
                accent,
            );
            controls::tooltip(&status, tr(en, "Aktivita", "Activity"));
            if status.clicked() {
                self.go("settings");
                self.record.status_page = true;
            }
            ui.ctx().request_repaint_after(Duration::from_millis(900));
        }
        for (i, (id, cs, eng)) in [
            ("tools", "Nástroje", "Tools"),
            ("favorites", "Oblíbené", "Favorites"),
            ("capture", "Záznam", "Record"),
            ("library", "Knihovna", "Library"),
            ("folder", "Výsledky", "Output"),
            ("settings", "Nastavení", "Settings"),
            ("report", "Nahlásit", "Report"),
            ("language", "Čeština", "English"),
        ]
        .into_iter()
        .enumerate()
        {
            if id == "capture" && !recording {
                continue;
            }
            let y = if i < 5 {
                brand.bottom() + h * (if !recording && i > 2 { i - 1 } else { i }) as f32
            } else {
                bottom - h * (8 - i) as f32
            };
            let rect = Rect::from_min_size(
                pos2(ox, y),
                vec2(r.width() - ox * 2., h - if small { 1. } else { 5. }),
            );
            let res = ui
                .interact(rect, ui.id().with(id), Sense::click())
                .on_hover_cursor(CursorIcon::PointingHand);
            let on = self.page == id
                || (id == "tools"
                    && (matches!(self.page.as_str(), "tool" | "clipping")
                        || (self.page == "capture" && !recording)));
            let color = Color32::from_rgb(205, 205, 214);
            if on {
                // A resized or rearranged menu moves the pill without a slide.
                // It slides within a group. Between the two groups it would cross
                // half of the window and the activity badge, so it fades in.
                let key = (small, recording, r.height() as i32);
                let y = controls::glide(ui.ctx(), ui.id().with(("pill", key, i < 5)), rect.top());
                let shown = controls::enter(ui.ctx(), ui.id().with("pill-group"), (i < 5) as u64);
                // At rest it has exactly the place of its row.
                let y = if y == rect.top() { y } else { controls::snap(ui.ctx(), y) };
                pill = Some((Rect::from_min_size(pos2(rect.left(), y), rect.size()), shown));
            } else {
                fade(
                    ui,
                    rect,
                    Color32::TRANSPARENT,
                    &res,
                    if small { 6 } else { 9 },
                );
            }
            let py = rect.center().y;
            let center = pos2(ox + if small { 16. } else { 23. }, py);
            let x = ox
                + if small {
                    32.
                } else if r.width() < 150. {
                    39.
                } else {
                    44.
                };
            let label = tr(en, cs, eng);
            let galley = controls::single_line(
                ui,
                label,
                controls::font(if small || r.width() < 150. { 12.7 } else { 14. }, on),
                color,
                rect.right() - x - 3.,
            );
            let tint = if id == "capture" { RED } else { color };
            labels.push((rect, id, center, tint, pos2(x, py - galley.size().y * 0.5), galley));
            if res.clicked() {
                match id {
                    "folder" => self.open_output(),
                    "language" => {
                        self.p.en = !en;
                        self.items = catalog(!en);
                    }
                    _ => self.go(id),
                }
            }
        }
        // Light labels, the pill, then dark labels only where the pill is. The
        // text stays readable at every moment of the slide.
        let size = if small { 15. } else { 18. };
        let solid = |rect: Rect| pill.is_some_and(|(at, shown)| at == rect && shown >= 1.);
        for (rect, id, center, tint, at, galley) in &labels {
            if !solid(*rect) {
                self.icon(ui.painter(), id, *center, size, *tint);
                ui.painter().galley(*at, galley.clone(), *tint);
            }
        }
        if let Some((pill, shown)) = pill {
            let p = ui.painter().with_clip_rect(pill.intersect(ui.clip_rect()));
            p.rect_filled(pill, if small { 6 } else { 9 }, TEXT.gamma_multiply(shown));
            // Grey on grey is unreadable, so the ink changes in one step.
            let ink = if shown < 0.45 { TEXT } else { BG };
            for (rect, id, center, _, at, galley) in labels {
                if rect.intersects(pill) {
                    self.icon(&p, id, center, size, ink);
                    p.galley_with_override_text_color(at, galley, ink);
                }
            }
        }
    }
    fn header(&mut self, ui: &mut Ui, r: Rect) {
        let en = self.p.en;
        let head = match self.page.as_str() {
            "tools" => tr(en, "Nástroje", "Tools"),
            "favorites" => tr(en, "Oblíbené", "Favorites"),
            "settings" => tr(en, "Nastavení", "Settings"),
            "report" => tr(en, "Nahlásit chybu", "Report issue"),
            "library" => tr(en, "Knihovna", "Library"),
            "capture" => tr(en, "Nahrávání", "Recording"),
            "clipping" => tr(en, "Klipování", "Clipping"),
            _ => self.items[self.selected]["title"].as_str().unwrap(),
        }
        .to_owned();
        let ww = ui.ctx().input(|i| i.screen_rect().width());
        let small = self.p.compact || ww < 580.;
        let mut left = r.left();
        let mut right = ww
            - if small {
                8.
            } else if ww < 760. {
                9.
            } else {
                16.
            };
        let cy = r.center().y;
        let radius = if small { 7 } else { 9 };
        let h = if small { 27. } else { 32. };
        let gap = if small { 2. } else { 3. };
        if !matches!(self.page.as_str(), "tools" | "favorites") {
            let b = Rect::from_center_size(pos2(left + 8., cy), vec2(h, h));
            let res = ui
                .interact(b, ui.id().with("back"), Sense::click())
                .on_hover_cursor(CursorIcon::PointingHand);
            fade(ui, b, base(), &res, radius);
            self.icon(
                ui.painter(),
                "back",
                b.center(),
                if small { 15. } else { 18. },
                MUTED,
            );
            if res.clicked() {
                self.go_back()
            }
            left += if small { 25. } else { 31. };
        }
        let search_open = self.searching;
        for k in ["hide", "maximize", "minimize", "mode", "glass"] {
            if small && matches!(k, "maximize" | "minimize") {
                continue;
            }
            let mode = k == "mode";
            if mode && self.p.free_size {
                continue;
            }
            let glass = k == "glass";
            let show_mode = mode && (!small || !search_open);
            let show_search = glass && !small && !search_open && ww > 850.;
            let w = if show_mode {
                if small {
                    if en { 77. } else { 96. }
                } else if ww < 760. {
                    93.
                } else {
                    104.
                }
            } else if show_search {
                if ww > 920. { 120. } else { 83. }
            } else if mode {
                33.
            } else if glass && !small {
                37.
            } else {
                h
            };
            if !small && (glass || mode) {
                right -= 5.
            }
            let rect = Rect::from_center_size(pos2(right - w * 0.5, cy), vec2(w, h));
            right -= w + gap;
            let resp = ui
                .interact(rect, ui.id().with(("titlebar", k)), Sense::click())
                .on_hover_cursor(CursorIcon::PointingHand);
            let framed = mode || glass && !small;
            let base = match framed {
                true if liquid() => panel(),
                true => Color32::from_rgb(21, 21, 25),
                false => base(),
            };
            let over = if k == "hide" {
                Color32::from_rgb(183, 34, 52)
            } else if framed {
                Color32::from_rgb(35, 35, 41)
            } else {
                Color32::from_rgb(41, 41, 47)
            };
            let hover = controls::hover(ui.ctx(), resp.id.with("hover"), resp.hovered());
            let fg = if framed {
                Color32::from_rgb(212, 212, 219)
            } else {
                Color32::from_rgb(183, 183, 193)
            }
            .lerp_to_gamma(Color32::WHITE, hover);
            ui.painter()
                .rect_filled(rect, radius, base.lerp_to_gamma(over, hover));
            if framed {
                ui.painter().rect_stroke(
                    rect,
                    radius,
                    Stroke::new(
                        1.0_f32,
                        Color32::from_rgb(48, 48, 54)
                            .lerp_to_gamma(Color32::from_rgb(70, 70, 77), hover),
                    ),
                    StrokeKind::Inside,
                );
            }
            let icon = if mode {
                if self.p.compact { "expand" } else { "compact" }
            } else if k == "maximize" && ui.input(|i| i.viewport().maximized.unwrap_or(false)) {
                "restore"
            } else {
                k
            };
            let origin = if show_search || show_mode {
                rect.left_center() + vec2(if small { 15. } else { 18. }, 0.)
            } else {
                rect.center()
            };
            self.icon(
                ui.painter(),
                icon,
                origin,
                if small && k == "hide" { 19. } else { 15. },
                fg,
            );
            if show_mode {
                text(
                    ui.painter(),
                    rect.left_center() + vec2(if small { 28. } else { 32. }, 0.),
                    if self.p.compact {
                        tr(en, "Velké okno", "Expand")
                    } else {
                        tr(en, "Malé menu", "Compact")
                    },
                    12.,
                    fg,
                    false,
                );
            } else if show_search {
                text(
                    ui.painter(),
                    rect.left_center() + vec2(32., 0.),
                    tr(en, "Hledat", "Search"),
                    12.,
                    fg,
                    false,
                );
                if ww > 920. {
                    text(
                        ui.painter(),
                        rect.right_center() - vec2(41., 0.),
                        if cfg!(target_os = "macos") { "⌘K" } else { "Ctrl K" },
                        12.,
                        Color32::from_rgb(158, 158, 170),
                        false,
                    );
                }
            }
            if resp.clicked() {
                match k {
                    "hide" => {
                        self.voice.stop();
                        self.connect.stop();
                        self.vision.pause();
                        self.mixer.stop_listening();
                        self.phone.stop();
                        let stay = self.tray.is_some();
                        #[cfg(target_os = "macos")]
                        let stay = stay && self.p.background;
                        if stay {
                            self.preview = None;
                            self.cancel_bind();
                            self.a.visible(false)
                        } else {
                            self.a.quit.store(true, SeqCst);
                            ui.ctx().send_viewport_cmd(ViewportCommand::Close)
                        }
                    }
                    "minimize" => {
                        self.mixer.stop_listening();
                        self.phone.leave();
                        ui.ctx().send_viewport_cmd(ViewportCommand::Minimized(true))
                    }
                    #[cfg(target_os = "macos")]
                    "maximize" => quant::mac::window_zoom(self.a.hwnd),
                    #[cfg(not(target_os = "macos"))]
                    "maximize" => ui.ctx().send_viewport_cmd(ViewportCommand::Maximized(
                        !ui.input(|i| i.viewport().maximized.unwrap_or(false)),
                    )),
                    "mode" => self.toggle(),
                    _ => {
                        self.go("tools");
                        self.searching = !search_open;
                        if self.searching {
                            ui.memory_mut(|m| m.request_focus(search_id()));
                        }
                        ui.ctx().request_repaint();
                    }
                }
            }
        }
        if self.can_add_tab() {
            right -= h + 4.;
            self.tab_button(ui, Rect::from_center_size(pos2(right + h / 2., cy), Vec2::splat(h)));
        }
        let title = Rect::from_min_max(
            pos2(left, r.top()),
            pos2((right - 6.).max(left + 20.), r.bottom()),
        );
        if self.searching {
            // The input owns its own layout. The parent always reserves the full header height.
            let field = Rect::from_center_size(title.center(), vec2(title.width(), 32.));
            let id = search_id();
            let clear =
                Rect::from_center_size(field.right_center() - vec2(17., 0.), Vec2::splat(22.));
            let filled = !self.search.is_empty();
            let focused = ui.memory(|m| m.has_focus(id));
            ui.painter().rect(
                field,
                radius,
                field_bg(),
                Stroke::new(
                    if focused { 1.6_f32 } else { 1.0_f32 },
                    if focused {
                        Color32::from_gray(215)
                    } else {
                        Color32::from_rgb(65, 65, 73)
                    },
                ),
                StrokeKind::Inside,
            );
            let edit_rect = Rect::from_min_max(
                field.min + vec2(11., 2.),
                field.max - vec2(if filled { 32. } else { 10. }, 2.),
            );
            let mut input = ui.new_child(
                UiBuilder::new()
                    .max_rect(edit_rect)
                    .layout(Layout::left_to_right(Align::Center)),
            );
            input.set_clip_rect(edit_rect.intersect(ui.clip_rect()));
            input.visuals_mut().override_text_color = None;
            let was_enter = focused && ui.input(|i| i.key_pressed(Key::Enter));
            let edit = TextEdit::singleline(&mut self.search)
                .id(id)
                .frame(false)
                .margin(Margin::ZERO)
                .text_color(TEXT)
                .font(font(if small { 13. } else { 14. }, false))
                .hint_text(
                    RichText::new(tr(en, "Hledat nástroj…", "Search tools…"))
                        .color(Color32::from_rgb(137, 137, 148)),
                )
                .desired_width(edit_rect.width())
                .show(&mut input);
            if filled == self.search.is_empty() {
                ui.ctx().request_repaint()
            }
            if !self.search.is_empty() {
                let b = ui
                    .interact(clear, id.with("clear"), Sense::click())
                    .on_hover_cursor(CursorIcon::PointingHand);
                let over = controls::hover(ui.ctx(), b.id, b.hovered());
                ui.painter()
                    .rect_filled(clear, 6, Color32::from_gray(53).gamma_multiply(over));
                self.icon(ui.painter(), "hide", clear.center(), 15., TEXT);
                if b.clicked() {
                    self.search.clear();
                    edit.response.request_focus()
                }
            }
            if was_enter {
                let q = fold(&self.search);
                if let Some(i) = self.items.iter().position(|t| matches_query(t, &q)) {
                    self.open_tool(i)
                } else {
                    edit.response.request_focus()
                }
            }
        } else {
            let nominal = if small { 16. } else { 23. };
            let family = |sz| {
                if sz >= 15.5 {
                    FontId::new(sz, FontFamily::Name("display".into()))
                } else {
                    font(sz, true)
                }
            };
            let tw = ui
                .painter()
                .layout_no_wrap(head.clone(), family(nominal), TEXT)
                .size()
                .x;
            let fit = (nominal * title.width() / tw.max(1.)).clamp(12., nominal);
            let line = controls::single_line(ui, &head, family(fit), TEXT, title.width());
            let grab = ui.interact(title, ui.id().with("drag"), Sense::drag());
            let pos = title.left_center() - vec2(0., line.size().y * 0.5);
            if line.elided
                && grab
                    .ctx
                    .pointer_hover_pos()
                    .is_some_and(|p| Rect::from_min_size(pos, line.size()).contains(p))
            {
                controls::tooltip(&grab, &head);
            }
            ui.painter().galley(pos, line, TEXT);
            if grab.drag_started() {
                layout::drag(ui)
            }
        }
    }
    fn platforms(&mut self, ui: &mut Ui, groups: &[(&str, &str)], small: bool) {
        if self.p.group >= groups.len() {
            self.p.group = 0;
        }
        let en = self.p.en;
        let gap = if small { 5. } else { 10. };
        let cells = flow::columns(ui.available_width(), 0., gap, 4);
        let w = cells[0].width();
        let h = if small {
            43.
        } else if w < 140. {
            58.
        } else {
            68.
        };
        let headings = !small && ui.available_height() > 385.;
        if headings {
            ui.label(
                RichText::new(tr(en, "Vyber službu", "Choose a platform")).font(font(16., true)),
            );
        }
        let area = ui
            .allocate_space(vec2(ui.available_width(), h * 2. + gap))
            .1;
        for (i, &(key, name)) in groups.iter().enumerate() {
            let rect = Rect::from_min_size(
                area.min + vec2(cells[i % 4].left(), (i / 4) as f32 * (h + gap)),
                vec2(w, h),
            );
            let tint = match key {
                "yt" => Color32::from_rgb(255, 97, 103),
                "tiktok" => Color32::from_rgb(88, 230, 226),
                "twitch" => Color32::from_rgb(179, 135, 255),
                "kick" => Color32::from_rgb(111, 231, 76),
                "instagram" => Color32::from_rgb(255, 129, 178),
                "streamable" => Color32::from_rgb(73, 201, 245),
                "dailymotion" => Color32::from_rgb(122, 164, 255),
                _ => TEXT,
            };
            let resp = ui
                .interact(rect, ui.id().with(("platform", key)), Sense::click())
                .on_hover_cursor(CursorIcon::PointingHand);
            if resp.clicked() {
                self.p.group = i;
            }
            let active = self.p.group == i;
            resp.widget_info(|| {
                WidgetInfo::selected(WidgetType::SelectableLabel, true, active, name)
            });
            let over = resp.hovered() || resp.has_focus();
            let over = controls::hover(ui.ctx(), resp.id, over);
            let on = controls::hover(ui.ctx(), resp.id.with("on"), active);
            let mix = |over: f32, full: f32| over + (full - over) * on;
            let bg = panel().lerp_to_gamma(tint, mix(0.08 * over, 0.14));
            let border = edge().lerp_to_gamma(tint, mix(0.5 * over, 1.));
            let p = ui.painter();
            p.rect(
                rect,
                if small { 7 } else { 11 },
                bg,
                Stroke::new(1_f32, border),
                StrokeKind::Inside,
            );
            let center = rect.center();
            let size = if small { 17. } else { 24. };
            self.icon(
                p,
                &format!("{key}video"),
                center - vec2(0., if small { 8. } else { 11. }),
                size,
                tint,
            );
            p.text(
                center + vec2(0., if small { 10. } else { 14. }),
                Align2::CENTER_CENTER,
                name,
                font(
                    if small {
                        11.
                    } else if w < 140. {
                        13.
                    } else {
                        14.
                    },
                    true,
                ),
                TEXT.lerp_to_gamma(tint, on),
            );
        }
        ui.add_space(if small { 5. } else { 10. });
        if headings {
            ui.label(
                RichText::new(tr(en, "Vyber formát", "Choose a format")).font(font(16., true)),
            );
        }
    }

    fn home(&mut self, ui: &mut Ui) {
        let small = self.p.compact || controls::compact(ui);
        let en = self.p.en;
        let fav = self.page == "favorites";
        let cats = !fav && !self.searching;
        if cats
            && self.storage.resume_button(ui, en)
            && let Some(i) = self.items.iter().position(|t| t["type"] == "disk")
        {
            self.open_tool(i);
            return;
        }
        if cats {
            if tabs(
                ui,
                "cats",
                &mut self.p.category,
                &[
                    tr(en, "Vše", "All"),
                    "Online",
                    tr(en, "Média", "Media"),
                    tr(en, "Obrázky", "Images"),
                    tr(en, "Další", "Other"),
                ],
            ) {
                self.p.group = 0;
            }
            ui.add_space(if small { 3. } else { 14. });
        }
        let groups: &[(&str, &str)] = match self.p.category {
            1 => &[
                ("yt", "YouTube"),
                ("tiktok", "TikTok"),
                ("twitch", "Twitch"),
                ("kick", "Kick"),
                ("instagram", "Instagram"),
                ("streamable", "Streamable"),
                ("dailymotion", "Dailymotion"),
                ("twitter", "X (Twitter)"),
            ],
            2 => &[("video", "Video"), ("audio", tr(en, "Zvuk", "Audio"))],
            4 => &[
                ("utils", tr(en, "Pomůcky", "Utilities")),
                ("text", "Text"),
                ("time", tr(en, "Čas a los", "Time & draw")),
            ],
            _ => &[],
        };
        let online = cats && self.p.category == 1;
        if online {
            self.platforms(ui, groups, small);
        } else if cats && !groups.is_empty() {
            tabs(
                ui,
                "groups",
                &mut self.p.group,
                &groups.iter().map(|(_, s)| *s).collect::<Vec<_>>(),
            );
            ui.add_space(if small { 3. } else { 10. });
        }
        let q = fold(&self.search);
        let cat = ["all", "online", "media", "images", "other"]
            .get(self.p.category)
            .copied()
            .unwrap_or("all");
        let query_changed = ui.data_mut(|d| {
            let prev = d.get_temp_mut_or_default::<String>(Id::new("last-query"));
            if *prev == q {
                false
            } else {
                prev.clone_from(&q);
                true
            }
        });
        let key = (cat, fav, self.searching, self.p.group);
        scroll(
            ui,
            (key, small),
            key,
            query_changed,
            |ui| {
                let screen = ui.ctx().input(|i| i.screen_rect().size());

                let gap = if small { 0. } else { 8. };
                let most = if small {
                    1
                } else if online {
                    2
                } else {
                    4
                };
                let cells = flow::columns(ui.available_width(), 302., gap, most);
                let n = cells.len();
                ui.spacing_mut().item_spacing.y = gap;
                let h = if small {
                    if cats { 44. } else { 50. }
                } else {
                    roomy(screen.x, 60., 68.)
                };
                let mut count = 0;
                let mut row = Rect::NOTHING;
                let mut order: Vec<_> = (0..self.items.len()).collect();
                let look = &self.p.look;
                if look.order == Order::Name {
                    order.sort_by_key(|&i| fold(self.items[i]["title"].as_str().unwrap_or("")));
                } else if cats {
                    order.sort_by_key(|&i| match self.items[i]["id"].as_str() {
                        Some("capture" | "clipping" | "narration") => 0,
                        Some(
                            "voice" | "wifimic" | "wificam" | "touchpad" | "clipboard" | "second"
                            | "ocr" | "speaker" | "translate",
                        ) => 1,
                        Some("island" | "pulse" | "portal" | "deck" | "pocket") => 1,
                        Some("disk" | "uninstall" | "sorter" | "filelink" | "clicker" | "screenshot") => 2,
                        Some("mixer" | "microphone" | "phone") => 2,
                        Some("display") => 2,
                        _ => 3,
                    });
                }
                // Stable sorts keep the order above within equal keys.
                match look.order {
                    Order::Favorites => order.sort_by_key(|&i| {
                        !self
                            .p
                            .favs
                            .contains(self.items[i]["id"].as_str().unwrap_or(""))
                    }),
                    Order::Used => order.sort_by_key(|&i| {
                        std::cmp::Reverse(
                            look.uses
                                .get(self.items[i]["id"].as_str().unwrap_or(""))
                                .copied()
                                .unwrap_or(0),
                        )
                    }),
                    _ => {}
                }
                for i in order {
                    let t = &self.items[i];
                    let id = t["id"].as_str().unwrap();
                    let has = self.p.favs.contains(id);
                    // Hidden tools stay reachable through search and favorites.
                    if (fav && !has) || (cats && self.p.look.hidden.contains(id)) {
                        continue;
                    }
                    if cats
                        && cat != "all"
                        && (t["category"] != cat
                            || groups.get(self.p.group).is_some_and(|(key, _)| {
                                if cat == "online" {
                                    !id.starts_with(key)
                                } else {
                                    t["group"] != *key
                                }
                            }))
                    {
                        continue;
                    }
                    let name = t["title"].as_str().unwrap();
                    let sub = t["sub"].as_str().unwrap();
                    if !matches_query(t, &q) {
                        continue;
                    }
                    if count % n == 0 {
                        row = ui.allocate_space(vec2(ui.available_width(), h)).1;
                    }
                    let cell = cells[count % n];
                    let rect = Rect::from_min_size(
                        row.min + vec2(cell.left(), 0.),
                        vec2(cell.width(), h),
                    );
                    count += 1;
                    if !ui.is_rect_visible(rect) {
                        continue;
                    }
                    let star = Rect::from_center_size(
                        rect.right_top() + vec2(if small { -12. } else { -22. }, h / 2.),
                        vec2(if small { 24. } else { 30. }, 28.),
                    );
                    let res = ui
                        .interact(
                            Rect::from_min_max(
                                rect.min,
                                rect.max - vec2(if small { 70. } else { 0. }, 0.),
                            ),
                            ui.id().with(id),
                            Sense::click(),
                        )
                        .on_hover_cursor(CursorIcon::PointingHand);
                    let hover = fade(
                        ui,
                        rect,
                        if small { base() } else { panel() },
                        &res,
                        if small { 7 } else { 13 },
                    );
                    let p = ui.painter().with_clip_rect(rect.intersect(ui.clip_rect()));
                    let group = if t["category"] == "online" && id.ends_with("audio") {
                        "audio"
                    } else {
                        t["group"].as_str().unwrap_or("")
                    };
                    let tint = tint(t, group);
                    if !small {
                        p.rect_filled(
                            Rect::from_center_size(rect.min + vec2(30., h / 2.), Vec2::splat(35.)),
                            10,
                            panel().lerp_to_gamma(tint, 0.12 + 0.12 * hover),
                        );
                        p.rect_stroke(
                            rect,
                            13,
                            Stroke::new(
                                1.0_f32,
                                edge().lerp_to_gamma(Color32::from_rgb(68, 68, 77), hover),
                            ),
                            StrokeKind::Inside,
                        );
                    } else {
                        p.line_segment(
                            [
                                rect.left_bottom() - vec2(0., 0.5),
                                rect.right_bottom() - vec2(0., 0.5),
                            ],
                            Stroke::new(1.0_f32, Color32::from_rgb(30, 30, 35)),
                        );
                    }
                    self.icon(
                        &p,
                        if online {
                            if group == "audio" {
                                "ytaudio"
                            } else {
                                "ytvideo"
                            }
                        } else {
                            id
                        },
                        rect.min
                            + if small {
                                vec2(15., h / 2.)
                            } else {
                                vec2(30., h / 2.)
                            },
                        if small { 18. } else { 23. },
                        tint,
                    );
                    let bad = self.p.notes.contains_key(id)
                        || self.deps.get(id).is_some_and(|d| !d.is_empty());
                    let badge = Rect::from_center_size(
                        rect.right_top() + vec2(if small { -45. } else { -60. }, h / 2.),
                        Vec2::splat(if small { 26. } else { 30. }),
                    );
                    let report = ui
                        .interact(badge, ui.id().with(("report", id)), Sense::click())
                        .on_hover_cursor(CursorIcon::PointingHand);
                    let badge_hover = controls::hover(ui.ctx(), report.id.with("hover"), report.hovered());
                    let flagged = self.p.notes.contains_key(id);
                    let tip = if flagged {
                        tr(en, "Upravit poznámku", "Edit private note")
                    } else if bad {
                        tr(en, "Chybí součást nástroje", "Missing tool component")
                    } else {
                        tr(en, "Nahlásit chybu", "Report issue")
                    };
                    controls::tooltip(&report, tip);
                    report.widget_info(|| {
                        WidgetInfo::labeled(WidgetType::Button, ui.is_enabled(), tip)
                    });
                    if bad || badge_hover > 0. {
                        p.rect_filled(
                            badge,
                            7,
                            Color32::from_rgb(64, 29, 34).gamma_multiply(if bad {
                                1.
                            } else {
                                badge_hover
                            }),
                        );
                    }
                    self.icon(
                        &p,
                        "report",
                        badge.center(),
                        if small { 15. } else { 18. },
                        if bad {
                            RED
                        } else {
                            Color32::from_rgb(145, 145, 159).lerp_to_gamma(RED, badge_hover)
                        },
                    );
                    let origin = rect.min
                        + if small {
                            vec2(32., h / 2. - 9.)
                        } else {
                            vec2(59., h / 2. - 10.)
                        };
                    let cp = p.with_clip_rect(
                        p.clip_rect()
                            .shrink2(vec2(if small { 0. } else { 8. }, 0.))
                            .intersect(Rect::from_min_max(
                                rect.min,
                                rect.max - vec2(if small { 72. } else { 2. }, 0.),
                            )),
                    );
                    let room = rect.right() - origin.x - if small { 75. } else { 78. };
                    for (content, location, size, color, bold) in [
                        (
                            name,
                            origin,
                            if small {
                                13.
                            } else if screen.x >= 900. {
                                16.
                            } else {
                                14.
                            },
                            TEXT,
                            true,
                        ),
                        (
                            sub,
                            origin + vec2(0., if small { 18. } else { 22. }),
                            if screen.x >= 900. && !small { 13. } else { 12. },
                            MUTED,
                            false,
                        ),
                    ] {
                        let g = controls::single_line(ui, content, font(size, bold), color, room);
                        let pos = location - vec2(0., g.size().y * 0.5);
                        if g.elided
                            && res
                                .ctx
                                .pointer_hover_pos()
                                .is_some_and(|p| Rect::from_min_size(pos, g.size()).contains(p))
                        {
                            controls::tooltip(&res, content);
                        }
                        cp.galley(pos, g, color);
                    }
                    let fav_btn = ui
                        .interact(star, ui.id().with(("star", id)), Sense::click())
                        .on_hover_cursor(CursorIcon::PointingHand);
                    let hover = controls::hover(ui.ctx(), fav_btn.id.with("glow"), fav_btn.hovered());
                    if hover > 0. {
                        p.rect_filled(star, 7, Color32::from_rgb(41, 41, 47).gamma_multiply(hover));
                    }
                    self.icon(
                        &p,
                        if has { "starred" } else { "favorites" },
                        star.center(),
                        if small { 15. } else { 18. },
                        if has {
                            Color32::from_rgb(255, 205, 118)
                        } else {
                            Color32::from_rgb(145, 145, 159).lerp_to_gamma(TEXT, hover)
                        },
                    );
                    if fav_btn.clicked() {
                        if has {
                            self.p.favs.remove(id);
                        } else {
                            self.p.favs.insert(id.into());
                        }
                    }
                    if report.clicked() {
                        self.record.private_note = flagged;
                        self.selected = i;
                        self.go("report");
                        break;
                    }
                    let ctrl = ui.input(|k| k.modifiers.command);
                    let mut tab = res.middle_clicked() || res.clicked() && ctrl;
                    if res.clicked() && !ctrl {
                        self.open_tool(i);
                        break;
                    }
                    let mut hide = false;
                    res.context_menu(|ui| {
                        if ui.button(tr(en, "Otevřít v nové kartě", "Open in a new tab")).clicked() {
                            tab = true;
                            ui.close_menu();
                        }
                        let hidden = self.p.look.hidden.contains(id);
                        if ui
                            .button(if hidden {
                                tr(en, "Zobrazit v nabídce", "Show in the menu")
                            } else {
                                tr(en, "Skrýt z nabídky", "Hide from the menu")
                            })
                            .clicked()
                        {
                            hide = true;
                            ui.close_menu();
                        }
                    });
                    if tab {
                        self.tabs.adding = true;
                        self.open_tool(i);
                        break;
                    }
                    if hide && !self.p.look.hidden.remove(id) {
                        self.p.look.hidden.insert(id.into());
                    }
                }
                if count == 0 {
                    ui.add_space(24.);
                    ui.spacing_mut().item_spacing.y = 9.;
                    ui.vertical_centered(|ui| {
                        ui.label(
                            RichText::new(if fav {
                                tr(
                                    en,
                                    "Oblíbené nástroje přidáš hvězdičkou.",
                                    "Use the star to add favorites.",
                                )
                            } else {
                                tr(
                                    en,
                                    "Žádný nástroj neodpovídá hledání.",
                                    "No matching tools.",
                                )
                            })
                            .color(MUTED),
                        );
                        if self.searching
                            && ui
                                .button(tr(en, "Vymazat hledání", "Clear search"))
                                .clicked()
                        {
                            self.search.clear();
                            ui.memory_mut(|m| m.request_focus(search_id()));
                        }
                    });
                }
            },
        );
    }
    pub fn draw(&mut self, ctx: &Context) {
        self.draw_page(ctx);
        if std::mem::take(&mut self.flip) {
            self.switch_mode();
        }
    }
    fn draw_page(&mut self, ctx: &Context) {
        popup::begin_frame(ctx, self.p.en);
        if self.guide.open {
            self.guide_ui(ctx);
            return;
        }
        if self.hello {
            self.hello_ui(ctx);
            return;
        }
        if !self.first
            && ctx.input(|i| {
                !i.viewport().fullscreen.unwrap_or(false)
                    && !i.viewport().minimized.unwrap_or(false)
                    && !i.viewport().maximized.unwrap_or(false)
            })
        {
            if let Some(r) = ctx.input(|i| i.viewport().outer_rect) {
                if self.p.free_size {
                    self.p.compact = ctx.input(|i| i.screen_rect().width()) < resize::NARROW;
                }
                if r.left() > -10000. {
                    self.p.positions[self.p.compact as usize] = Some(r.min.into());
                }
            }
            let d = ctx.input(|i| i.screen_rect().size());
            // Skip the frame that still has the size of the other mode.
            if (resize::fit(self.p.compact, self.p.free_size, d) - d).abs().max_elem() < 1. {
                if self.p.compact {
                    self.p.compact_size = d.into()
                } else {
                    self.p.size = d.into()
                }
            }
        }
        self.limit_window(ctx);
        if self.p.free_size {
            self.free_window(ctx);
        }
        if self.vision.editor(ctx, self.p.en) {
            return;
        }
        if self.preview.is_some() {
            CentralPanel::default()
                .frame(Frame::new().fill(bg()))
                .show(ctx, |ui| self.preview_ui(ui));
            return;
        }
        if self.page == "tool"
            && self.items[self.selected]["id"] == "finder"
            && self.tool.inspecting()
            && ctx.input(|i| i.screen_rect().width() < 580.)
        {
            if ctx.input_mut(|i| i.consume_key(CMD, Key::M)) {
                self.toggle();
                return;
            }
            if ctx.input(|i| i.key_pressed(Key::Escape)) {
                self.tool = Default::default();
                self.notice.clear();
                return;
            }
            CentralPanel::default()
                .frame(Frame::new().fill(bg()).inner_margin(9))
                .show(ctx, |ui| {
                    ui.spacing_mut().item_spacing = vec2(6., 6.);
                    self.feedback_ui(ui);
                    self.tool_ui(ui);
                });
            return;
        }
        if self.page == "library"
            && self.files.dirty
            && self.delete.is_none()
            && self.files.rename.is_none()
            && !self.files.pending
        {
            self.library_load()
        }
        if ctx.input(|i| i.key_pressed(Key::Escape)) {
            if self.click_session.active() {
                clicker::click_stop();
            } else if self.delete.is_some() || self.files.rename.is_some() {
                self.cancel_file_edit();
                self.notice.clear()
            } else if self.page == "library" && !self.files.picked.is_empty() {
                self.files.picked.clear()
            } else if self.page != "tools" || self.searching {
                self.go_back()
            } else if self.tray.is_some() {
                self.a.visible(false)
            }
        }
        let small = self.p.compact || ctx.input(|i| i.screen_rect().width() < 580.);
        if ctx.input_mut(|i| i.consume_key(CMD, Key::K)) {
            if !self.searching {
                self.go("tools");
                self.searching = true;
            }
            let id = search_id();
            ctx.memory_mut(|m| m.request_focus(id));
            if let Some(mut state) = TextEdit::load_state(ctx, id) {
                use eframe::egui::text::{CCursor, CCursorRange};
                state.cursor.set_char_range(Some(CCursorRange::two(
                    CCursor::new(0),
                    CCursor::new(self.search.chars().count()),
                )));
                state.store(ctx, id);
            }
        }
        if ctx.input_mut(|i| i.consume_key(CMD, Key::M)) {
            self.toggle()
        }
        self.tab_keys(ctx);
        let screen = ctx.input(|i| i.screen_rect().size());
        // Sizes slide with the window instead of jumping at fixed widths.
        let pad = if small { 14. } else { roomy(screen.x, 15., 28.) };
        SidePanel::left("nav")
            .exact_width(flow::sidebar(screen, small))
            .resizable(false)
            .frame(Frame::new().fill(if glass() {
                glass_side()
            } else {
                Color32::from_rgb(16, 16, 19)
            }))
            .show(ctx, |ui| self.nav(ui));
        CentralPanel::default()
            .frame(
                Frame::new()
                    .fill(bg())
                    .inner_margin(Margin::symmetric(pad as i8, 0)),
            )
            .show(ctx, |ui| {
                ui.style_mut()
                    .text_styles
                    .insert(TextStyle::Body, font(if small { 13. } else { 14. }, false));
                ui.style_mut()
                    .text_styles
                    .insert(TextStyle::Button, font(if small { 12. } else { 13. }, true));
                ui.spacing_mut().interact_size.y = if small { 26. } else { 34. };
                ui.spacing_mut().item_spacing.y = 0.;
                let r = ui
                    .allocate_space(vec2(
                        ui.available_width(),
                        if small { 45. } else { roomy(screen.x, 57., 81.) },
                    ))
                    .1;
                self.header(ui, r);
                self.tab_strip(ui);
                ui.spacing_mut().item_spacing = if small { vec2(6., 7.) } else { vec2(10., 10.) };
                // Everything below makes room for a notice by sliding.
                let layer = ui.layer_id();
                let shapes = |ctx: &Context| {
                    ctx.graphics(|g| g.get(layer).map(|list| list.next_idx()))
                };
                let slide = self.feedback_ui(ui);
                // A page that starts higher needs content further down.
                let mut region = ui.available_rect_before_wrap();
                region.max.y += (-slide).max(0.);
                let mut page = ui.new_child(UiBuilder::new().max_rect(region));
                let clip = ui.clip_rect();
                page.set_clip_rect(clip.with_max_y(clip.bottom() + (-slide).max(0.)));
                let first = shapes(ctx);
                self.page_ui(&mut page, small);
                if slide != 0.
                    && let (Some(first), Some(last)) = (first, shapes(ctx))
                {
                    let by = eframe::emath::TSTransform::from_translation(vec2(0., slide));
                    ctx.graphics_mut(|g| g.entry(layer).transform_range(first, last, by));
                }
            });
    }
    fn page_ui(&mut self, ui: &mut Ui, small: bool) {
        if self.phone.sharing()
            && (self.page != "tool" || self.items[self.selected]["type"] != "phone")
            && self.phone.banner(ui, self.p.en)
            && let Some(i) = self.items.iter().position(|t| t["type"] == "phone")
        {
            self.open_tool(i);
        }
        let home = self.page == "tools" || self.page == "favorites";
        let limit = if home {
            1296.
        } else if self.page == "library" {
            ui.available_width()
        } else {
            972.
        };
        let mut region = ui.available_rect_before_wrap();
        if region.width() > limit {
            let inset = (region.width() - limit) / 2.;
            region = region.shrink2(vec2(inset, 0.));
        }
        let mut body = ui.new_child(UiBuilder::new().max_rect(region));
        let ui = &mut body;
        if home {
            ui.spacing_mut().item_spacing.y = if small { 1. } else { 10. };
            self.home(ui);
            return;
        }

        if matches!(self.page.as_str(), "capture" | "clipping" | "settings") {
            self.record_tabs(ui);
            if self.page != "settings" || self.record.keys_page {
                self.apply_bar(ui);
            }
        }
        let key = (
            (
                self.page.clone(),
                self.record.keys_page,
                (self.record.status_page, self.record.look_page),
                self.files.filter.clone(),
                self.files.query.clone(),
            ),
            self.selected,
            self.record.tab,
            self.click_session.active(),
            self.click_session.tab,
            self.display.tab,
            self.mixer.tab(),
            (self.phone.sharing(), self.connect.active()),
            self.sorter.screen(),
            (self.share.active(), self.storage.screen()),
        );
        let page = (&key.0.0, key.0.1, key.0.2, &key.0.3, small);
        let page = (page, key.1, key.2, key.3, key.4, key.5, key.6, key.7);
        let page = (page, &key.8, &key.9);
        scroll(ui, page, &key, false, |ui| {
            ui.set_min_width(ui.available_width());
            let card = !small && ui.available_width() > 360. && self.page != "library";
            let frame = if card {
                Frame::new()
                    .fill(panel())
                    .stroke(Stroke::new(1.0_f32, edge()))
                    .corner_radius(12)
                    .inner_margin(Margin::symmetric(
                        24,
                        match self.page.as_str() {
                            "capture" | "clipping" => 12,
                            "settings" => 18,
                            _ => 24,
                        },
                    ))
            } else {
                Frame::NONE
            };
            frame.show(ui, |ui| {
                let allowed = ui.available_width();
                ui.set_min_width(allowed);
                match self.page.as_str() {
                    "settings" if self.record.keys_page => self.record_ui(ui),
                    "settings" if self.record.status_page => self.status_ui(ui),
                    "settings" if self.record.look_page => self.look_ui(ui),
                    "settings" => self.settings(ui),
                    "report" => self.report(ui),
                    "capture" | "clipping" => self.record_ui(ui),
                    "library" => self.library_ui(ui),
                    _ => self.tool_ui(ui),
                }
                #[cfg(test)]
                assert!(
                    ui.min_rect().width() <= allowed + 1.,
                    "overflow {} {} {} {} / {}",
                    self.page,
                    self.selected,
                    self.p.en,
                    ui.min_rect().width(),
                    allowed
                );
            });
            if ui.available_height() < 1. {
                ui.add_space(12.);
            }
        });
    }
}
