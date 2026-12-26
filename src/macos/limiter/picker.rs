use super::*;
// Cumulative received bytes per process, as macOS counts them. No admin rights needed.
fn totals(csv: &str) -> HashMap<u32, u64> {
    csv.lines()
        .filter_map(|line| {
            let mut fields = line.trim_end_matches(',').rsplitn(3, ',');
            fields.next()?;
            let received = fields.next()?.parse().ok()?;
            let pid = fields.next()?.rsplit_once('.')?.1.parse().ok()?;
            Some((pid, received))
        })
        .collect()
}
pub(super) fn measure() -> Option<HashMap<u32, u64>> {
    let out = Command::new("/usr/bin/nettop")
        .args([
            "-P",
            "-L",
            "1",
            "-x",
            "-n",
            "-t",
            "external",
            "-J",
            "bytes_in,bytes_out",
        ])
        .output()
        .ok()
        .filter(|o| o.status.success())?;
    Some(totals(&String::from_utf8_lossy(&out.stdout)))
}
#[derive(Default)]
pub(super) struct Picker {
    pub open: bool,
    tab: usize,
    search: String,
    measuring: Option<mpsc::Receiver<Option<HashMap<u32, u64>>>>,
    previous: Option<(Instant, HashMap<u32, u64>)>,
    refreshed: Option<Instant>,
    rows: Vec<Row>,
    measured: bool,
    error: Option<String>,
    #[cfg(test)]
    demo: bool,
}
#[derive(Clone, Default)]
struct Row {
    name: String,
    pid: u32,
    path: String,
    count: usize,
    speed: u64,
}
fn list(rows: &[Row], individual: bool, query: &str) -> Vec<Row> {
    let q = query.trim().to_lowercase();
    let mut out: Vec<Row> = vec![];
    let mut groups = HashMap::<String, usize>::new();
    for r in rows {
        let key = r.name.to_lowercase();
        if !key.contains(&q) && !(individual && r.pid.to_string().contains(&q)) {
            continue;
        }
        if individual {
            out.push(r.clone());
            continue;
        }
        if let Some(&i) = groups.get(&key) {
            out[i].count += 1;
            out[i].speed += r.speed;
        } else {
            groups.insert(key, out.len());
            out.push(Row {
                name: r.name.clone(),
                count: 1,
                speed: r.speed,
                ..Default::default()
            });
        }
    }
    out.sort_by_cached_key(|r| (std::cmp::Reverse(r.speed), r.name.to_lowercase(), r.pid));
    out
}
fn speed(bytes: u64, s: &Settings) -> String {
    let rate = bytes as f64 / 125. / s.divisor();
    if rate > 0. && rate < 0.01 {
        format!("<0.01 {}", s.unit())
    } else {
        format!("{rate:.2} {}", s.unit())
    }
}
impl Picker {
    fn refresh(&mut self, ui: &Ui, en: bool) {
        #[cfg(test)]
        if self.demo {
            return;
        }
        ui.ctx().request_repaint_after(Duration::from_millis(500));
        let answer = self.measuring.as_ref().map(|rx| rx.try_recv());
        match answer {
            Some(Err(mpsc::TryRecvError::Empty)) => return,
            Some(Ok(Some(totals))) => {
                self.measuring = None;
                self.error = None;
                let now = Instant::now();
                let mut rates = HashMap::new();
                if let Some((then, old)) = &self.previous {
                    let seconds = now.duration_since(*then).as_secs_f64().max(0.1);
                    for (pid, bytes) in &totals {
                        if let Some(before) = old.get(pid) {
                            let rate = bytes.saturating_sub(*before) as f64 / seconds;
                            rates.insert(*pid, rate as u64);
                        }
                    }
                    self.measured = true;
                }
                self.previous = Some((now, totals));
                // Rows stay put while the pointer is down.
                if !ui.input(|i| i.pointer.any_down()) {
                    self.rows = quant::mac::processes()
                        .into_iter()
                        .map(|(pid, exe)| Row {
                            name: target::app(pid, &exe),
                            pid,
                            path: exe.to_string_lossy().into_owned(),
                            speed: rates.get(&pid).copied().unwrap_or_default(),
                            count: 1,
                        })
                        .collect();
                }
            }
            Some(_) => {
                self.measuring = None;
                self.measured = false;
                self.error = Some(
                    tr(
                        en,
                        "macOS rychlosti nezměřil.",
                        "macOS could not measure the rates.",
                    )
                    .into(),
                );
            }
            None => {}
        }
        if self
            .refreshed
            .is_some_and(|t| t.elapsed() < Duration::from_millis(1500))
        {
            return;
        }
        self.refreshed = Some(Instant::now());
        let (tx, rx) = mpsc::channel();
        self.measuring = Some(rx);
        std::thread::spawn(move || {
            let _ = tx.send(measure());
        });
    }
}
impl Panel {
    pub fn leave(&mut self) {
        self.picker = Picker::default();
    }
    pub(super) fn target_row(
        &mut self,
        ui: &mut Ui,
        en: bool,
        s: &Settings,
        live: bool,
        pending: bool,
    ) {
        let name = if let Some(t) = &self.target {
            format!("PID {} · {}", t.pid, t.name)
        } else if s.image.is_empty() {
            tr(en, "Celý Mac", "Whole Mac").into()
        } else {
            s.image.clone()
        };
        let can_select = !live && !pending;
        let small = controls::compact(ui);
        let r = ui
            .allocate_space(vec2(ui.available_width(), if small { 30. } else { 40. }))
            .1;
        let right = r.with_min_x(r.right() - if small { 112. } else { 155. });
        let left = r.with_max_x(right.left() - ui.spacing().item_spacing.x);
        let resp = ui.interact(
            left,
            ui.id().with("choose-target"),
            if can_select {
                Sense::click()
            } else {
                Sense::hover()
            },
        );
        ui.painter().rect(
            left,
            8,
            layout::field_bg(),
            Stroke::new(1_f32, if resp.hovered() { MUTED } else { layout::edge() }),
            StrokeKind::Inside,
        );
        let text = controls::single_line(
            ui,
            &name,
            controls::font(if small { 12. } else { 14. }, true),
            TEXT,
            left.width() - 35.,
        );
        ui.painter().galley(
            left.left_center() + vec2(10., -text.size().y / 2.),
            text,
            TEXT,
        );
        if can_select {
            let p = left.right_center() - vec2(14., 0.);
            ui.painter().add(Shape::line(
                vec![p + vec2(-4., -2.), p + vec2(0., 2.), p + vec2(4., -2.)],
                Stroke::new(1.5_f32, MUTED),
            ));
            if resp
                .clone()
                .on_hover_cursor(CursorIcon::PointingHand)
                .clicked()
            {
                self.picker.open = true;
                self.picker.tab = usize::from(self.target.is_some());
            }
        }
        resp.on_hover_text(name);
        if !pending && controls::choice(ui, right, tr(en, "Kdo stahuje?", "Downloads"), false)
            .on_hover_text(tr(
                en,
                "Živé rychlosti podle aplikací a PID",
                "Live rates by app and PID",
            ))
            .clicked()
        {
            self.picker.open = true;
            self.picker.tab = 1;
        }
    }
    pub(super) fn picker_ui(&mut self, ui: &mut Ui, en: bool, s: &mut Settings, live: bool) {
        let small = controls::compact(ui);
        let p = &mut self.picker;
        p.refresh(ui, en);
        let r = ui
            .allocate_space(vec2(ui.available_width(), if small { 30. } else { 40. }))
            .1;
        let back = r.with_max_x(r.left() + if small { 59. } else { 80. });
        if controls::choice(ui, back, tr(en, "Zpět", "Back"), false).clicked()
            || ui.input(|i| i.key_pressed(Key::Escape))
        {
            self.leave();
            return;
        }
        let search = r.with_min_x(back.right() + ui.spacing().item_spacing.x);
        controls::place(
            ui,
            search,
            TextEdit::singleline(&mut p.search)
                .vertical_align(Align::Center)
                .margin(Margin::symmetric(8, 5))
                .desired_width(search.width() - 16.)
                .hint_text(tr(en, "Název aplikace nebo PID", "App name or PID")),
        );
        if !p.search.is_empty() && p.search.bytes().all(|c| c.is_ascii_digit()) {
            p.tab = 1
        }
        controls::tabs(
            ui,
            "scope",
            &mut p.tab,
            &[tr(en, "Aplikace", "Apps"), tr(en, "Procesy", "Processes")],
        );
        // tabs uses an exact-height row without trailing item spacing.
        ui.add_space(ui.spacing().item_spacing.y);
        if let Some(e) = &p.error {
            ui.colored_label(RED, e);
        }
        let r = ui
            .allocate_space(vec2(ui.available_width(), if small { 30. } else { 40. }))
            .1;
        let all = r.with_max_x(r.left() + if small { 116. } else { 156. });
        if !live && controls::choice(ui, all, tr(en, "Celý Mac", "Whole Mac"), false).clicked() {
            self.target = None;
            s.image.clear();
            self.failure = None;
            self.leave();
            return;
        }
        if live {
            ui.painter().text(
                all.left_center(),
                Align2::LEFT_CENTER,
                tr(en, "Limit je zapnutý", "Limit active"),
                controls::font(12., true),
                green(),
            );
        }
        ui.painter().text(
            r.right_center(),
            Align2::RIGHT_CENTER,
            if p.measured {
                tr(en, "↓  Podle stahování", "↓  Download rate")
            } else {
                tr(en, "Měřím…", "Measuring…")
            },
            controls::font(12., true),
            green(),
        );
        let rows = list(&p.rows, p.tab == 1, &p.search);
        let peak = rows.first().map_or(0, |r| r.speed);
        if rows.is_empty() {
            ui.label(tr(en, "Žádná shoda", "No matches"));
            return;
        }
        let height = if small { 36. } else { 41. };
        let visible = if small { 3. } else { 6. };
        let max_height = visible * height + (visible - 1.) * ui.spacing().item_spacing.y;
        let mut selected = None;
        ScrollArea::vertical()
            .id_salt(("traffic", p.tab, p.search.clone()))
            .max_height(max_height)
            .auto_shrink([false, true])
            .show_rows(ui, height, rows.len(), |ui, range| {
                for idx in range {
                    let row = &rows[idx];
                    let r = ui.allocate_space(vec2(ui.available_width() - 5., height)).1;
                    let resp = ui.interact(
                        r,
                        ui.id().with((&row.name, row.pid)),
                        if live { Sense::hover() } else { Sense::click() },
                    );
                    let bg = if resp.hovered() && !live {
                        layout::edge()
                    } else {
                        layout::field_bg()
                    };
                    ui.painter().rect_filled(r, 7, bg);
                    if row.speed > 0 {
                        let fraction = row.speed as f32 / peak as f32;
                        let bar = r.with_max_x(r.left() + (r.width() * fraction).max(3.));
                        ui.painter().rect_filled(
                            bar,
                            7,
                            green().gamma_multiply(0.12),
                        );
                    }
                    let label = if row.pid != 0 {
                        format!("PID {}", row.pid)
                    } else {
                        format!("× {}", row.count)
                    };
                    let font = controls::font(if small { 11. } else { 13. }, false);
                    let inset = if small { 10. } else { 14. };
                    let right = r.right() - inset;
                    let x = if p.measured {
                        right - if small { 96. } else { 130. }
                    } else {
                        right
                    };
                    let w = (x - r.left() - if small { 86. } else { 113. }).max(28.);
                    let title = controls::single_line(
                        ui,
                        &row.name,
                        controls::font(if small { 12. } else { 14. }, true),
                        TEXT,
                        w,
                    );
                    ui.painter().galley(
                        r.left_center() + vec2(inset, -title.size().y / 2.),
                        title,
                        TEXT,
                    );
                    ui.painter().text(
                        pos2(x, r.center().y),
                        Align2::RIGHT_CENTER,
                        label,
                        font,
                        MUTED,
                    );
                    if p.measured {
                        ui.painter().text(
                            pos2(right, r.center().y),
                            Align2::RIGHT_CENTER,
                            speed(row.speed, s),
                            controls::font(if small { 11. } else { 13. }, true),
                            if row.speed > 0 { green() } else { MUTED },
                        );
                    }
                    if !live && resp.clicked() {
                        selected = Some(row.clone());
                    }
                    resp.on_hover_text(if row.path.is_empty() {
                        &row.name
                    } else {
                        &row.path
                    });
                }
            });
        if let Some(row) = selected {
            if row.pid == 0 {
                s.image = row.name;
                self.target = None;
            } else {
                let Some(target) = Target::process(row.name, row.pid) else {
                    p.error = Some(
                        tr(
                            en,
                            "Proces skončil nebo je chráněný. Vyber aplikaci.",
                            "Process exited or is protected. Choose the app.",
                        )
                        .into(),
                    );
                    return;
                };
                self.target = Some(target);
            }
            self.failure = None;
            self.leave();
        }
    }
    #[cfg(test)]
    pub fn demo(&mut self, show: bool) {
        self.leave();
        if show {
            let p = &mut self.picker;
            p.open = true;
            p.demo = true;
            p.measured = true;
            p.tab = 1;
            p.rows = [
                ("Steam", 6284, 7_250_000),
                ("Chrome", 4316, 2_050_000),
                ("Chrome", 9456, 55000),
                ("Discord", 7820, 12000),
                ("Chrome", 4152, 0),
                ("Finder", 4096, 0),
            ]
            .into_iter()
            .map(|(name, pid, speed)| Row {
                name: name.into(),
                pid,
                speed,
                ..Default::default()
            })
            .collect();
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn separate_and_group() {
        let mut p = Panel::default();
        p.demo(true);
        let rows = &p.picker.rows;
        let by_pid = list(rows, true, "chrome");
        assert_eq!(by_pid.len(), 3);
        assert_eq!(by_pid[0].pid, 4316);
        assert_eq!(list(rows, true, "9456")[0].speed, 55000);
        let by_app = list(rows, false, "Chrome");
        assert_eq!(by_app.len(), 1);
        assert_eq!(by_app[0].speed, 2105000);
        assert_eq!(by_app[0].count, 3);
    }
    #[test]
    fn nettop_output() {
        let csv = ",bytes_in,bytes_out,\nlaunchd.1,0,0,\nGoogle Chrome H.582,2009510,3258852,\nodd, name.9,5,6,\n";
        let t = totals(csv);
        assert_eq!(t.len(), 3);
        assert_eq!(t[&582], 2009510);
        assert_eq!(t[&9], 5);
    }
    #[test]
    fn nettop_runs_without_admin() {
        assert!(!measure().unwrap().is_empty());
    }
}
