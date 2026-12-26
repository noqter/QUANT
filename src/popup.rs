//! Bounded pickers shared by tool forms, settings and recording.
use super::*;
use controls::{font, place, single_line, tooltip};
use eframe::egui::ecolor::{
    gamma_u8_from_linear_f32, hsv_from_rgb, linear_f32_from_gamma_u8, rgb_from_hsv,
};
use layout::{BG, green, LINE, MUTED, PANEL, TEXT, fold, tr};

fn language_key() -> Id {
    Id::new("popup-language")
}
fn english(ui: &Ui) -> bool {
    ui.data(|d| d.get_temp(language_key()).unwrap_or_default())
}

pub fn begin_frame(ctx: &Context, en: bool) {
    ctx.data_mut(|d| d.insert_temp(language_key(), en));
    if ctx.memory(|m| m.any_popup_open()) {
        // Escape belongs to the picker, never to the page underneath.
        let escape = ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::Escape));
        let navigating =
            ctx.input(|i| (if cfg!(target_os = "macos") { i.modifiers.command } else { i.modifiers.ctrl }) && (i.key_pressed(Key::M) || i.key_pressed(Key::K)));
        if escape || navigating || ctx.memory(|m| m.top_modal_layer().is_none()) {
            close(ctx);
        }
    }
    backdrop(ctx);
}
/// A closed picker leaves at once, its dark backdrop fades out behind it.
fn backdrop(ctx: &Context) {
    // The modal layer is still the one of the previous frame here.
    let open = ctx.memory(|m| m.any_popup_open());
    let shade = controls::hover(ctx, Id::new("popup-shade"), open);
    if !open && shade > 0. {
        ctx.layer_painter(LayerId::new(Order::Middle, Id::new("popup-shade")))
            .rect_filled(ctx.screen_rect(), 0, Color32::from_black_alpha(SHADE).gamma_multiply(shade));
    }
}
const SHADE: u8 = 174;
fn close(ctx: &Context) {
    ctx.memory_mut(|m| m.close_popup());
    ctx.request_repaint();
}

fn dialog(ctx: &Context, id: Id, small: bool, width: f32, content: impl FnOnce(&mut Ui) -> bool) {
    let pad = if small { 12 } else { 18 };
    let frame = Frame::new()
        .fill(PANEL)
        .corner_radius(14)
        .stroke(Stroke::new(1_f32, Color32::from_rgb(63, 64, 73)))
        .inner_margin(pad);
    let response = Modal::new(id)
        .area(
            Modal::default_area(id)
                .fade_in(ctx.style().animation_time > 0.)
                .constrain_to(ctx.screen_rect()),
        )
        .backdrop_color(Color32::from_black_alpha(SHADE))
        .frame(frame)
        .show(ctx, |ui| {
            ui.set_width(width.min(ctx.screen_rect().width() - 2. * pad as f32 - 20.));
            ui.spacing_mut().item_spacing = Vec2::splat(if small { 7. } else { 11. });
            ui.spacing_mut().interact_size = vec2(24., if small { 26. } else { 34. });
            ui.style_mut()
                .text_styles
                .insert(TextStyle::Body, font(if small { 13. } else { 14. }, false));
            content(ui)
        });
    if response.inner || response.backdrop_response.clicked() {
        close(ctx);
    }
}
fn heading(ui: &mut Ui, title: &str, small: bool) -> (Rect, bool) {
    let h = if small { 26. } else { 34. };
    let r = ui.allocate_space(vec2(ui.available_width(), h)).1;
    let x = r.with_min_x(r.right() - h);
    let g = single_line(
        ui,
        title,
        font(if small { 16. } else { 18. }, true),
        TEXT,
        r.width() - h - 12.,
    );
    ui.painter()
        .galley(r.left_center() - vec2(0., g.size().y / 2.), g, TEXT);
    let exit = place(
        ui,
        x,
        Button::new(RichText::new("×").size(18.)).frame(false),
    );
    tooltip(&exit, tr(english(ui), "Zavřít (Esc)", "Close (Esc)"));
    (r.with_max_x(x.left() - 10.), exit.clicked())
}

#[derive(Clone, Default)]
struct Filter {
    query: String,
    cursor: Option<usize>,
}
pub fn combo(
    ui: &mut Ui,
    area: Rect,
    id: &str,
    label: &str,
    v: &mut String,
    choices: &[(String, String)],
) {
    let owner = ui.id().with(("select", id));
    let modal = owner.with("menu");
    let small = ui.ctx().screen_rect().height() < 480. || controls::compact(ui);
    let en = english(ui);
    let name = choices
        .iter()
        .find(|(k, _)| k == v)
        .map(|(_, n)| n.as_str())
        .unwrap_or(v.as_str());
    let response = ui
        .interact(area, owner, Sense::click())
        .on_hover_cursor(CursorIcon::PointingHand);
    response.widget_info(|| {
        WidgetInfo::labeled(
            WidgetType::ComboBox,
            ui.is_enabled(),
            format!("{label} {name}"),
        )
    });
    let opening = response.clicked() && !choices.is_empty();
    if opening {
        ui.memory_mut(|m| m.open_popup(modal));
        ui.data_mut(|d| d.insert_temp(modal, Filter::default()));
    }
    let open = ui.memory(|m| m.is_popup_open(modal));
    let focus = open || response.has_focus();
    let over = controls::hover(ui.ctx(), owner, response.hovered());
    let border = if focus {
        green()
    } else {
        Color32::from_rgb(56, 56, 65).lerp_to_gamma(MUTED, over)
    };
    ui.painter().rect(
        area,
        8,
        layout::field_bg().lerp_to_gamma(layout::edge(), over),
        Stroke::new(1_f32, border),
        StrokeKind::Inside,
    );
    let text = single_line(
        ui,
        name,
        font(if small { 13. } else { 14. }, true),
        TEXT,
        area.width() - 41.,
    );
    if text.elided {
        tooltip(&response, name);
    }
    ui.painter().galley(
        area.left_center() + vec2(10., -text.size().y / 2.),
        text,
        TEXT,
    );
    let p = area.right_center() - vec2(16., 0.);
    let y = if open { -2. } else { 2. };
    ui.painter().add(Shape::line(
        vec![p + vec2(-4., -y), p + vec2(0., y), p + vec2(4., -y)],
        Stroke::new(1.6_f32, MUTED),
    ));
    if !open {
        return;
    }
    let mut state = ui.data(|d| d.get_temp::<Filter>(modal)).unwrap_or_default();
    let grid = id == "mega-format";
    let search = choices.len() > 8;
    let title = if !label.is_empty() {
        label
    } else if id == "issue" {
        tr(en, "Nástroj", "Tool")
    } else {
        tr(en, "Vyber možnost", "Select an option")
    };
    let width = if small {
        if grid { 412. } else { 354. }
    } else if grid {
        520.
    } else {
        436.
    };
    dialog(ui.ctx(), modal, small, width, |ui| {
        let (_, exit) = heading(ui, &format!("{}  ·  {}", title, choices.len()), small);
        let mut changed = false;
        let mut enter =
            !search && !opening && ui.input_mut(|i| i.consume_key(Modifiers::NONE, Key::Enter));
        let mut jump = false;
        let cols = if grid { 6 } else { 1 };
        let delta = ui.input_mut(|i| {
            if i.consume_key(Modifiers::NONE, Key::ArrowDown) {
                cols as isize
            } else if i.consume_key(Modifiers::NONE, Key::ArrowUp) {
                -(cols as isize)
            } else if grid
                && state.query.is_empty()
                && i.consume_key(Modifiers::NONE, Key::ArrowRight)
            {
                1
            } else if grid
                && state.query.is_empty()
                && i.consume_key(Modifiers::NONE, Key::ArrowLeft)
            {
                -1
            } else {
                0
            }
        });
        if search {
            let r = ui
                .allocate_space(vec2(ui.available_width(), if small { 30. } else { 36. }))
                .1;
            let edit = place(
                ui,
                r,
                TextEdit::singleline(&mut state.query)
                    .id(modal.with("find"))
                    .margin(Margin::symmetric(10, 4))
                    .vertical_align(Align::Center)
                    .hint_text(if grid {
                        tr(en, "Hledat formát…", "Find a format…")
                    } else {
                        tr(en, "Hledat…", "Search…")
                    }),
            );
            if opening {
                edit.request_focus();
            }
            changed = edit.changed();
            enter = edit.lost_focus() && ui.input(|i| i.key_pressed(Key::Enter));
        }
        let query = fold(state.query.trim());
        let shown: Vec<_> = choices
            .iter()
            .filter(|(_, name)| query.is_empty() || fold(name).contains(&query))
            .collect();
        let selected = shown.iter().position(|(k, _)| k == v);
        if changed {
            state.cursor = (!query.is_empty() && !shown.is_empty()).then_some(0);
        }
        if delta != 0 && !shown.is_empty() {
            state.cursor = Some(
                state
                    .cursor
                    .or(selected)
                    .unwrap_or(0)
                    .saturating_add_signed(delta)
                    .min(shown.len() - 1),
            );
            jump = true;
        }
        let highlight = state.cursor.or(selected).unwrap_or(0);
        if enter && let Some((key, _)) = shown.get(highlight) {
            v.clone_from(key);
            return true;
        }
        let gap = if small { 4. } else { 6. };
        let h = if small {
            if grid { 26. } else { 30. }
        } else {
            36.
        };
        let pitch = h + gap;
        let cap = if small { if search { 6 } else { 7 } } else { 9 };
        let available = ui.ctx().screen_rect().height()
            - if small {
                if search { 118. } else { 80. }
            } else if search {
                154.
            } else {
                106.
            };
        let rows = choices
            .len()
            .div_ceil(cols)
            .min(cap)
            .min(((available + gap) / pitch).floor().max(1.) as usize);
        let height = rows as f32 * pitch - gap;
        ui.spacing_mut().item_spacing = vec2(gap, gap);
        ui.spacing_mut().scroll = eframe::egui::style::ScrollStyle::solid();
        ui.spacing_mut().scroll.bar_width = 7.;
        ui.spacing_mut().scroll.bar_inner_margin = 6.;
        ui.visuals_mut().widgets.inactive.bg_fill = Color32::from_rgb(100, 103, 116);
        let mut list = ScrollArea::vertical()
            .id_salt("options")
            .max_height(height)
            .min_scrolled_height(height)
            .auto_shrink([false, false]);
        if changed || opening || jump {
            let target = if changed {
                0
            } else {
                (highlight / cols).saturating_sub(rows / 2)
            };
            let max = shown.len().div_ceil(cols).saturating_sub(rows);
            list = list.vertical_scroll_offset(target.min(max) as f32 * pitch);
        }
        let mut result = None;
        list.show(ui, |ui| {
            if shown.is_empty() {
                ui.colored_label(MUTED, tr(en, "Nic nenalezeno", "No matches"));
            }
            for (row, items) in shown.chunks(cols).enumerate() {
                let r = ui.allocate_space(vec2(ui.available_width(), h)).1;
                if !ui.is_rect_visible(r) {
                    continue;
                }
                let w = (r.width() + gap) / cols as f32;
                for (col, (key, name)) in items.iter().enumerate() {
                    let i = row * cols + col;
                    let rect =
                        Rect::from_min_size(r.min + vec2(col as f32 * w, 0.), vec2(w - gap, h));
                    let active = key == v;
                    let option = ui
                        .interact(rect, modal.with(("option", key.as_str())), Sense::click())
                        .on_hover_cursor(CursorIcon::PointingHand);
                    let over = option.hovered() || option.has_focus() || state.cursor == Some(i);
                    let (bg, ink) = if active {
                        (green(), BG)
                    } else if over {
                        (Color32::from_rgb(52, 54, 64), TEXT)
                    } else if grid {
                        (Color32::from_rgb(34, 35, 41), TEXT)
                    } else {
                        (PANEL, TEXT)
                    };
                    ui.painter().rect_filled(rect, 6, bg);
                    let g = single_line(
                        ui,
                        name,
                        font(if small { 13. } else { 14. }, active || grid),
                        ink,
                        rect.width() - if grid { 6. } else { 40. },
                    );
                    if g.elided {
                        tooltip(&option, name);
                    }
                    let x = if grid {
                        rect.center().x - g.size().x / 2.
                    } else {
                        rect.left() + 10.
                    };
                    ui.painter()
                        .galley(pos2(x, rect.center().y - g.size().y / 2.), g, ink);
                    if !grid && active {
                        let p = rect.right_center() - vec2(16., 0.);
                        ui.painter().add(Shape::line(
                            vec![p + vec2(-5., 0.), p + vec2(-1., 4.), p + vec2(6., -4.)],
                            Stroke::new(2_f32, BG),
                        ));
                    }
                    if option.clicked() {
                        result = Some(key.clone());
                    }
                }
            }
        });
        if let Some(key) = result {
            *v = key;
            return true;
        }
        exit
    });
    ui.data_mut(|d| d.insert_temp(modal, state));
}

// Keep the hue even for grey/black, where it cannot be reconstructed from RGB.
#[derive(Clone)]
struct Colour {
    hsv: (f32, f32, f32),
    hex: String,
    linear: bool,
    copied: Option<Instant>,
}
fn hex([r, g, b]: [u8; 3]) -> String {
    format!("#{r:02X}{g:02X}{b:02X}")
}
fn parse_hex(text: &str) -> Option<[u8; 3]> {
    let v = text.trim().trim_start_matches('#');
    if v.len() != 6 || !v.bytes().all(|c| c.is_ascii_hexdigit()) {
        return None;
    }
    Some([0, 2, 4].map(|i| u8::from_str_radix(&v[i..i + 2], 16).unwrap()))
}
fn srgb(hsv: (f32, f32, f32)) -> [u8; 3] {
    rgb_from_hsv(hsv).map(|v| (v * 255.).round() as u8)
}
impl Colour {
    fn new(rgb: [u8; 3]) -> Self {
        Self {
            hsv: hsv_from_rgb(rgb.map(|n| n as f32 / 255.)),
            hex: hex(rgb),
            linear: false,
            copied: None,
        }
    }
    fn update(&mut self, rgb: [u8; 3]) {
        let (h, s, v) = hsv_from_rgb(rgb.map(|n| n as f32 / 255.));
        if s > 0. {
            self.hsv.0 = h;
        }
        self.hsv.1 = s;
        self.hsv.2 = v;
        self.copied = None;
    }
}

fn patch(mesh: &mut Mesh, r: Rect, top: Color32, bottom: Color32) {
    let start = mesh.vertices.len() as u32;
    mesh.colored_vertex(r.left_top(), top);
    mesh.colored_vertex(r.right_top(), top);
    mesh.colored_vertex(r.left_bottom(), bottom);
    mesh.colored_vertex(r.right_bottom(), bottom);
    mesh.add_triangle(start, start + 1, start + 2);
    mesh.add_triangle(start + 1, start + 2, start + 3);
}
fn spectrum(ui: &mut Ui, area: Rect, c: &mut Colour) {
    let hue = area.with_min_x(area.right() - 20.);
    let sv = area.with_max_x(hue.left() - 13.);
    let prev = c.hsv;
    let (h, s, v) = &mut c.hsv;
    let bar = ui
        .interact(hue, ui.id().with("hue"), Sense::click_and_drag())
        .on_hover_cursor(CursorIcon::Crosshair);
    if let Some(p) = bar.interact_pointer_pos() {
        *h = ((p.y - hue.top()) / hue.height()).clamp(0., 1.);
    }
    let pad = ui
        .interact(sv, ui.id().with("sv"), Sense::click_and_drag())
        .on_hover_cursor(CursorIcon::Crosshair);
    if let Some(p) = pad.interact_pointer_pos() {
        *s = ((p.x - sv.left()) / sv.width()).clamp(0., 1.);
        *v = ((sv.bottom() - p.y) / sv.height()).clamp(0., 1.);
    }
    let pure = |t| {
        let [r, g, b] = srgb((t, 1., 1.));
        Color32::from_rgb(r, g, b)
    };
    let mut mesh = Mesh::default();
    for i in 0..6 {
        let a = i as f32 / 6.;
        let b = (i + 1) as f32 / 6.;
        patch(
            &mut mesh,
            hue.with_min_y(hue.top() + hue.height() * a)
                .with_max_y(hue.top() + hue.height() * b),
            pure(a),
            pure(b),
        );
    }
    ui.painter().add(mesh);
    // White-to-hue horizontal field, then a black alpha gradient for value.
    let mut field = Mesh::default();
    field.colored_vertex(sv.left_top(), Color32::WHITE);
    field.colored_vertex(sv.right_top(), pure(*h));
    field.colored_vertex(sv.left_bottom(), Color32::WHITE);
    field.colored_vertex(sv.right_bottom(), pure(*h));
    field.add_triangle(0, 1, 2);
    field.add_triangle(1, 2, 3);
    ui.painter().add(field);
    let mut shade = Mesh::default();
    patch(&mut shade, sv, Color32::TRANSPARENT, Color32::BLACK);
    ui.painter().add(shade);
    let cursor = pos2(sv.left() + sv.width() * *s, sv.bottom() - sv.height() * *v);
    ui.painter().circle_stroke(
        cursor,
        6.,
        Stroke::new(4_f32, Color32::from_black_alpha(180)),
    );
    ui.painter()
        .circle_stroke(cursor, 6., Stroke::new(2_f32, TEXT));
    let marker = Rect::from_center_size(
        pos2(hue.center().x, hue.top() + hue.height() * *h),
        vec2(hue.width() + 5., 7.),
    );
    ui.painter().rect_stroke(
        marker.expand(1.),
        3,
        Stroke::new(3_f32, BG),
        StrokeKind::Middle,
    );
    ui.painter()
        .rect_stroke(marker, 2, Stroke::new(2_f32, TEXT), StrokeKind::Middle);
    if prev != c.hsv {
        c.hex = hex(srgb(c.hsv));
        c.copied = None;
    }
}

pub fn color_button(ui: &mut Ui, key: impl std::hash::Hash, rgb: &mut [u8; 3]) -> bool {
    let id = ui.id().with(("colour", key));
    let en = english(ui);
    let small = ui.ctx().screen_rect().height() < 480. || controls::compact(ui);
    let [r, g, b] = *rgb;
    let (rect, res) = ui.allocate_exact_size(ui.spacing().interact_size, Sense::click());
    ui.painter().rect(
        rect,
        7,
        Color32::from_rgb(r, g, b),
        Stroke::new(
            if res.hovered() || res.has_focus() {
                2_f32
            } else {
                1_f32
            },
            if res.hovered() || res.has_focus() {
                TEXT
            } else {
                Color32::from_white_alpha(55)
            },
        ),
        StrokeKind::Inside,
    );
    let res = res.on_hover_cursor(CursorIcon::PointingHand);
    let title = tr(en, "Vybrat barvu", "Choose colour");
    tooltip(&res, title);
    res.widget_info(|| WidgetInfo::labeled(WidgetType::Button, ui.is_enabled(), title));
    if res.clicked() {
        ui.memory_mut(|m| m.open_popup(id));
        ui.data_mut(|d| d.insert_temp(id, Colour::new(*rgb)));
    }
    if !ui.memory(|m| m.is_popup_open(id)) {
        return false;
    }
    let mut c = ui
        .data(|d| d.get_temp::<Colour>(id))
        .unwrap_or_else(|| Colour::new(*rgb));
    let mut applied = false;
    dialog(ui.ctx(), id, small, if small { 404. } else { 474. }, |ui| {
        let (head, exit) = heading(ui, title, small);
        let sample = head.shrink2(vec2(0., 2.)).with_min_x(head.right() - 98.);
        let original = sample.with_max_x(sample.center().x - 2.);
        let current = sample.with_min_x(sample.center().x + 2.);
        let restore = ui
            .interact(original, id.with("restore"), Sense::click())
            .on_hover_cursor(CursorIcon::PointingHand);
        tooltip(
            &restore,
            tr(en, "Vrátit původní barvu", "Restore original colour"),
        );
        if restore.clicked() {
            c = Colour::new(*rgb);
        }
        ui.painter().rect(
            original,
            5,
            Color32::from_rgb(r, g, b),
            Stroke::new(1_f32, if restore.hovered() { TEXT } else { LINE }),
            StrokeKind::Inside,
        );
        let size = if small { 152. } else { 224. };
        let block = ui.allocate_space(vec2(ui.available_width(), size)).1;
        let inputs = block.with_min_x(block.right() - if small { 112. } else { 140. });
        spectrum(
            ui,
            block.with_max_x(inputs.left() - 16.).shrink2(vec2(5., 6.)),
            &mut c,
        );
        let gap = if small { 5. } else { 8. };
        let step = (size + gap) / 5.;
        let row = |i: f32| {
            Rect::from_min_size(
                inputs.min + vec2(0., step * i),
                vec2(inputs.width(), step - gap),
            )
        };
        if controls::choice(
            ui,
            row(0.),
            if c.linear {
                "RGB   0 – 1"
            } else {
                "RGB   0 – 255"
            },
            false,
        )
        .clicked()
        {
            c.linear = !c.linear;
        }
        let mut bytes = srgb(c.hsv);
        let mut edited = false;
        for (i, (ch, col)) in [
            ("R", Color32::from_rgb(255, 136, 145)),
            ("G", green()),
            ("B", Color32::from_rgb(127, 186, 255)),
        ]
        .into_iter()
        .enumerate()
        {
            let slot = row(i as f32 + 1.);
            ui.painter().text(
                slot.left_center() + vec2(3., 0.),
                Align2::LEFT_CENTER,
                ch,
                font(14., true),
                col,
            );
            let number = slot.with_min_x(slot.left() + 24.);
            if c.linear {
                let mut n = linear_f32_from_gamma_u8(bytes[i]);
                if place(
                    ui,
                    number,
                    DragValue::new(&mut n)
                        .speed(0.002)
                        .range(0.0..=1.0)
                        .fixed_decimals(4),
                )
                .changed()
                {
                    bytes[i] = gamma_u8_from_linear_f32(n);
                    edited = true;
                }
            } else if place(ui, number, DragValue::new(&mut bytes[i]).range(0..=255)).changed() {
                edited = true;
            }
        }
        if edited {
            c.update(bytes);
            c.hex = hex(bytes);
        }
        let hex_entry = place(
            ui,
            row(4.),
            TextEdit::singleline(&mut c.hex)
                .char_limit(7)
                .id(id.with("hex"))
                .horizontal_align(Align::Center)
                .vertical_align(Align::Center)
                .hint_text("#RRGGBB")
                .margin(Margin::symmetric(4, 2)),
        );
        let valid = parse_hex(&c.hex);
        if hex_entry.changed()
            && let Some(value) = valid
        {
            c.update(value);
        }
        if valid.is_none() {
            ui.painter().rect_stroke(
                row(4.),
                7,
                Stroke::new(1_f32, layout::RED),
                StrokeKind::Inside,
            );
        }
        let [red, green, blue] = srgb(c.hsv);
        ui.painter().rect(
            current,
            5,
            Color32::from_rgb(red, green, blue),
            Stroke::new(1_f32, LINE),
            StrokeKind::Inside,
        );
        ui.add_space(if small { 2. } else { 4. });
        let mut cancel = false;
        ui.columns(3, |cols| {
            let copied = c
                .copied
                .is_some_and(|t| t.elapsed() < Duration::from_secs(1));
            if layout::action_cell(
                &mut cols[0],
                if copied {
                    tr(en, "Zkopírováno", "Copied")
                } else {
                    tr(en, "Kopírovat RGB", "Copy RGB")
                },
                false,
            ) {
                let text = if c.linear {
                    let [r, g, b] = [red, green, blue].map(linear_f32_from_gamma_u8);
                    format!("{r:.4}, {g:.4}, {b:.4}")
                } else {
                    format!("{red}, {green}, {blue}")
                };
                cols[0].ctx().copy_text(text);
                c.copied = Some(Instant::now());
                cols[0].ctx().request_repaint_after(Duration::from_secs(1));
            }
            cancel = layout::action_cell(&mut cols[1], tr(en, "Zrušit", "Cancel"), false);
            applied = cols[2]
                .add_enabled_ui(valid.is_some(), |ui| {
                    layout::primary(ui, tr(en, "Použít", "Apply"))
                })
                .inner;
        });
        if hex_entry.lost_focus() && ui.input(|i| i.key_pressed(Key::Enter)) && valid.is_some() {
            applied = true;
        }
        if applied {
            *rgb = [red, green, blue];
        }
        exit || cancel || applied
    });
    ui.data_mut(|d| d.insert_temp(id, c));
    applied
}
