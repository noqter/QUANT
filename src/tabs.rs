//! Several tools open at once. The state of the tab in front lives in `App`, as if
//! it were the only one. Switching swaps it with the state stored in the tab.
use super::*;
use layout::*;

/// Every tab still fits as an icon in the compact window.
const MAX: usize = 8;

struct Tab {
    id: u64,
    tool: usize,
    form: tools::Form,
    paths: Vec<PathBuf>,
    notice: String,
    busy: bool,
    cancel: Arc<AtomicBool>,
    /// A job finished while another tab was in front.
    done: bool,
}
#[derive(Default)]
pub struct Tabs {
    list: Vec<Tab>,
    active: usize,
    next: u64,
    /// The next chosen tool opens in a new tab.
    pub adding: bool,
}
impl Tabs {
    fn push(&mut self, tool: usize) {
        self.list.push(Tab {
            id: self.next,
            tool,
            form: Default::default(),
            paths: vec![],
            notice: String::new(),
            busy: false,
            cancel: Default::default(),
            done: false,
        });
        self.next += 1;
    }
    /// Jobs return to the tab that started them. 0 is also the state before any tab.
    pub fn current(&self) -> u64 {
        self.list.get(self.active).map_or(0, |t| t.id)
    }
    /// A job runs in a tab that is not in front.
    pub fn busy(&self) -> bool {
        self.list.iter().any(|t| t.busy)
    }
    pub fn cancel(&self) {
        self.list.iter().for_each(|t| t.cancel.store(true, SeqCst));
    }
    /// Result of a job from a tab that is not in front. A closed tab has none.
    pub fn finish(&mut self, id: u64, paths: Vec<PathBuf>, notice: String) {
        if let Some(t) = self.list.iter_mut().find(|t| t.id == id) {
            (t.busy, t.done, t.paths, t.notice) = (false, true, paths, notice);
        }
    }
    pub fn has(&self, tool: impl Fn(usize) -> bool) -> bool {
        self.visible() && self.list.iter().any(|t| tool(t.tool))
    }
    pub fn visible(&self) -> bool {
        self.list.len() > 1 || self.adding && !self.list.is_empty()
    }
    fn reorder(&mut self, from: usize, to: usize) {
        let current = self.current();
        let tab = self.list.remove(from);
        self.list.insert(to, tab);
        self.active = self.list.iter().position(|t| t.id == current).unwrap();
    }
}
#[cfg(test)]
impl Tabs {
    pub fn tools(&self) -> Vec<usize> {
        self.list.iter().map(|t| t.tool).collect()
    }
    pub fn active(&self) -> usize {
        self.active
    }
}
impl App {
    fn swap_tab(&mut self) {
        if let Some(t) = self.tabs.list.get_mut(self.tabs.active) {
            std::mem::swap(&mut self.tool, &mut t.form);
            std::mem::swap(&mut self.paths, &mut t.paths);
            std::mem::swap(&mut self.notice, &mut t.notice);
            std::mem::swap(&mut self.busy, &mut t.busy);
            std::mem::swap(&mut self.cancel, &mut t.cancel);
            t.done = false;
        }
    }
    /// Makes room for a tool. False when an open tab was shown or there is no room.
    pub(super) fn tab_for(&mut self, tool: usize) -> bool {
        let new = self.tabs.visible();
        if new && let Some(n) = self.tabs.list.iter().position(|t| t.tool == tool) {
            self.show_tab(n);
            return false;
        }
        if new && self.tabs.list.len() >= MAX {
            self.notice = tr(
                self.p.en,
                "Otevřeno je 8 karet. Nejdřív některou zavři.",
                "8 tabs are open. Close one first.",
            )
            .into();
            return false;
        }
        if new {
            self.swap_tab();
            self.tabs.push(tool);
            self.tabs.active = self.tabs.list.len() - 1;
            self.swap_tab();
        } else if let Some(t) = self.tabs.list.first_mut() {
            // Without tabs a tool replaces the previous one.
            t.tool = tool;
        } else {
            self.tabs.push(tool);
        }
        true
    }
    pub(super) fn tool_page(&self, tool: usize) -> &'static str {
        match self.items[tool]["id"].as_str() {
            Some("capture") => "capture",
            Some("clipping") => "clipping",
            _ => "tool",
        }
    }
    fn on_tool(&self) -> bool {
        matches!(self.page.as_str(), "tool" | "capture" | "clipping")
    }
    fn show_tab(&mut self, n: usize) {
        if n != self.tabs.active {
            self.swap_tab();
            self.tabs.active = n;
            self.swap_tab();
        }
        self.selected = self.tabs.list[n].tool;
        let notice = std::mem::take(&mut self.notice);
        self.go(self.tool_page(self.selected));
        self.notice = notice;
    }
    fn close_tab(&mut self, n: usize) {
        let front = n == self.tabs.active;
        if front {
            self.swap_tab();
        }
        self.tabs.list.remove(n).cancel.store(true, SeqCst);
        if n < self.tabs.active || self.tabs.active == self.tabs.list.len() {
            self.tabs.active = self.tabs.active.saturating_sub(1);
        }
        if front {
            self.swap_tab();
            if self.on_tool() {
                self.show_tab(self.tabs.active);
            }
        }
    }
    pub(super) fn new_tab(&mut self) {
        self.go("tools");
        self.tabs.adding = true;
    }
    pub(super) fn tab_keys(&mut self, ctx: &Context) {
        let pressed = |modifiers, key| ctx.input_mut(|i| i.consume_key(modifiers, key));
        if self.on_tool() && pressed(CMD, Key::T) {
            self.new_tab();
        }
        let n = self.tabs.list.len();
        if n < 2 {
            return;
        }
        // The more specific shortcut goes first.
        if pressed(Modifiers::CTRL | Modifiers::SHIFT, Key::Tab) {
            self.show_tab((self.tabs.active + n - 1) % n);
        } else if pressed(Modifiers::CTRL, Key::Tab) {
            self.show_tab((self.tabs.active + 1) % n);
        } else if self.on_tool() && pressed(CMD, Key::W) {
            self.close_tab(self.tabs.active);
        }
    }
    /// Offers the first extra tab. Later the strip has the same button.
    pub(super) fn tab_button(&mut self, ui: &mut Ui, r: Rect) {
        let hint = another(self.p.en);
        if plus(ui, r, "header-new-tab", hint, false) {
            self.new_tab();
        }
    }
    pub(super) fn can_add_tab(&self) -> bool {
        self.on_tool() && !self.tabs.visible() && !self.searching
    }
    pub(super) fn tab_strip(&mut self, ui: &mut Ui) {
        if !self.tabs.visible() {
            return;
        }
        let en = self.p.en;
        let small = controls::compact(ui);
        let h = if small { 28. } else { 34. };
        let r = ui.allocate_space(vec2(ui.available_width(), h)).1;
        ui.add_space(if small { 6. } else { 10. });
        let n = self.tabs.list.len();
        let step = ((r.width() - h) / n as f32).min(190.);
        // Below this width only the icon fits.
        let wide = step >= 74.;
        let (mut show, mut close, mut moved) = (None, None, None);
        for (i, t) in self.tabs.list.iter().enumerate() {
            let area = Rect::from_min_size(r.min + vec2(step * i as f32, 0.), vec2(step - 4., h));
            let name = self.items[t.tool]["title"].as_str().unwrap_or_default();
            let front = i == self.tabs.active && self.on_tool();
            let busy = if i == self.tabs.active { self.busy } else { t.busy };
            let res = ui
                .interact(area, Id::new(("tool-tab", t.id)), Sense::click_and_drag())
                .on_hover_cursor(CursorIcon::PointingHand);
            res.widget_info(|| WidgetInfo::selected(WidgetType::SelectableLabel, true, front, name));
            let hover = ui.ctx().animate_bool(res.id.with("hover"), res.contains_pointer());
            let fill = if front { Color32::from_rgb(41, 41, 47) } else { panel() };
            ui.painter().rect(
                area,
                8,
                fill.lerp_to_gamma(Color32::from_rgb(48, 48, 55), hover),
                Stroke::new(1.0_f32, if front || res.has_focus() { Color32::from_rgb(92, 92, 103) } else { edge() }),
                StrokeKind::Inside,
            );
            let size = if small { 14. } else { 16. };
            let ink = if front { TEXT } else { MUTED.lerp_to_gamma(TEXT, hover) };
            let x = if wide { area.left() + 9. + size / 2. } else { area.center().x };
            let over = res.contains_pointer() || res.has_focus();
            // A narrow tab in front swaps its icon for the button.
            let button = if wide { front || over } else { front && over };
            if busy {
                let at = Rect::from_center_size(pos2(x, area.center().y), Vec2::splat(size));
                ui.put(at, Spinner::new().size(size - 1.));
            } else if wide || !button {
                let id = self.items[t.tool]["id"].as_str().unwrap_or_default();
                self.icon(ui.painter(), id, pos2(x, area.center().y), size, ink);
            }
            if t.done {
                ui.painter().circle_filled(area.right_top() + vec2(-7., 7.), 3., green());
            }
            if wide {
                let left = x + size / 2. + 7.;
                let space = area.right() - left - if button { 24. } else { 8. };
                let font = controls::font(if small { 12. } else { 13. }, front);
                let g = controls::single_line(ui, name, font, ink, space.max(8.));
                ui.painter().galley(pos2(left, area.center().y - g.size().y / 2.), g, ink);
            }
            controls::tooltip(&res, name);
            if res.clicked() {
                show = Some(i);
            }
            if res.middle_clicked() {
                close = Some(i);
            }
            res.context_menu(|ui| {
                if ui.button(tr(en, "Zavřít kartu", "Close tab")).clicked() {
                    close = Some(i);
                    ui.close_menu();
                }
            });
            if res.dragged()
                && let Some(p) = res.interact_pointer_pos()
            {
                let to = (((p.x - r.left()) / step).max(0.) as usize).min(n - 1);
                if to != i {
                    moved = Some((i, to));
                }
            }
            if button {
                let at = if wide { area.right() - 13. } else { x };
                let at = Rect::from_center_size(pos2(at, area.center().y), Vec2::splat(20.));
                let x = ui
                    .interact(at, res.id.with("close"), Sense::click())
                    .on_hover_cursor(CursorIcon::PointingHand);
                let hint = if busy {
                    tr(en, "Zavřít a zrušit úlohu", "Close and cancel the job")
                } else {
                    tr(en, "Zavřít kartu", "Close tab")
                };
                x.widget_info(|| WidgetInfo::labeled(WidgetType::Button, true, hint));
                controls::tooltip(&x, hint);
                if x.hovered() {
                    ui.painter().rect_filled(at, 5, Color32::from_rgb(70, 70, 79));
                }
                self.icon(ui.painter(), "hide", at.center(), 12., if x.hovered() { TEXT } else { MUTED });
                if x.clicked() {
                    (show, close) = (None, Some(i));
                }
            }
        }
        let at = Rect::from_min_size(r.min + vec2(step * n as f32, 0.), Vec2::splat(h));
        let hint = another(en);
        if plus(ui, at, "strip-new-tab", hint, self.tabs.adding) {
            if self.tabs.adding {
                self.tabs.adding = false;
            } else {
                self.new_tab();
            }
        } else if let Some((from, to)) = moved {
            self.tabs.reorder(from, to);
        } else if let Some(i) = close {
            // The last tab stays as the only open tool.
            if n > 1 {
                self.close_tab(i);
            } else {
                self.tabs.adding = false;
            }
        } else if let Some(i) = show
            && !(i == self.tabs.active && self.on_tool())
        {
            self.show_tab(i);
        }
    }
}
fn plus(ui: &mut Ui, r: Rect, id: &str, hint: &str, on: bool) -> bool {
    let res = ui
        .interact(r, Id::new(id), Sense::click())
        .on_hover_cursor(CursorIcon::PointingHand);
    res.widget_info(|| WidgetInfo::labeled(WidgetType::Button, true, hint));
    controls::tooltip(&res, hint);
    let hover = ui.ctx().animate_bool(res.id.with("hover"), res.hovered() || on);
    ui.painter().rect_filled(r, 8, Color32::from_rgb(41, 41, 47).gamma_multiply(hover));
    let stroke = Stroke::new(1.5_f32, MUTED.lerp_to_gamma(TEXT, hover));
    let c = r.center();
    ui.painter().hline(c.x - 5.0..=c.x + 5., c.y, stroke);
    ui.painter().vline(c.x, c.y - 5.0..=c.y + 5., stroke);
    res.clicked()
}
fn another(en: bool) -> &'static str {
    if cfg!(target_os = "macos") {
        tr(en, "Otevřít další nástroj · ⌘T", "Open another tool · ⌘T")
    } else {
        tr(en, "Otevřít další nástroj · Ctrl+T", "Open another tool · Ctrl+T")
    }
}
