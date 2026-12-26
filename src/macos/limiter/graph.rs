use super::*;

const WINDOW: f32 = 30.;
const INTERVAL: Duration = Duration::from_millis(500);

#[derive(Clone, Copy, Default)]
struct Counter {
    id: u64,
    bytes: u64,
}
fn adapters() -> Option<Vec<Counter>> {
    let list = quant::mac::tools::received()?;
    Some(
        list.into_iter()
            .map(|(id, bytes)| Counter { id, bytes })
            .collect(),
    )
}

#[derive(Default)]
pub(super) struct Graph {
    previous: Option<(Instant, Vec<Counter>)>,
    rates: VecDeque<(Instant, f32)>,
    unavailable: bool,
}
impl Graph {
    fn sample(&mut self, now: Instant, counters: Vec<Counter>) {
        if let Some((then, old)) = &self.previous {
            let elapsed = now.duration_since(*then).as_secs_f32();
            if elapsed < INTERVAL.as_secs_f32() {
                return;
            }
            // Never join unrelated periods or count an adapter's lifetime total
            // when it reconnects, changes or resets its counters.
            if elapsed > 2. {
                self.rates.clear();
            } else {
                let bytes: u64 = counters
                    .iter()
                    .filter_map(|c| {
                        let before = old.iter().find(|p| p.id == c.id)?;
                        c.bytes.checked_sub(before.bytes)
                    })
                    .sum();
                self.rates.push_back((now, bytes as f32 / elapsed / 125.));
                self.rates
                    .retain(|(t, _)| now.duration_since(*t).as_secs_f32() <= WINDOW);
            }
        }
        self.previous = Some((now, counters));
    }
    /// What the limited app received by process, or None for the whole Mac.
    pub(super) fn update(&mut self, ui: &Ui, limited: Option<Vec<(u64, u64)>>) {
        let now = Instant::now();
        if self
            .previous
            .as_ref()
            .is_none_or(|(t, _)| now.duration_since(*t) >= INTERVAL)
        {
            let data = limited.map(|l| l.into_iter().map(|(id, bytes)| Counter { id, bytes }).collect());
            if let Some(data) = data.or_else(adapters) {
                self.unavailable = false;
                self.sample(now, data);
            } else {
                *self = Self {
                    unavailable: true,
                    ..Default::default()
                };
            }
        }
        ui.ctx().request_repaint_after(
            self.previous
                .as_ref()
                .map_or(INTERVAL, |(t, _)| INTERVAL.saturating_sub(t.elapsed())),
        );
    }
    fn peak(&self) -> f32 {
        self.rates.iter().map(|(_, v)| *v).fold(0., f32::max)
    }
}

fn display(kbps: f32, s: &Settings) -> String {
    let rate = f64::from(kbps) / s.divisor();
    if rate > 0. && rate < 0.01 {
        format!("<0.01 {}", s.unit())
    } else {
        format!("{rate:.2} {}", s.unit())
    }
}

impl Panel {
    #[cfg(test)]
    pub(crate) fn preview_traffic(&mut self) {
        let end = Instant::now();
        self.graph = Graph::default();
        for i in 0..=60 {
            let t = i as f32;
            let rate = 13000. + 7000. * (t * 0.3).sin() + 3000. * (t * 1.8).cos();
            self.graph
                .rates
                .push_back((end - INTERVAL * (60 - i), rate));
        }
        self.graph.previous = Some((end, vec![]));
    }

    pub(super) fn draw_graph(&self, ui: &mut Ui, en: bool, s: &Settings, small: bool) {
        let (r, response) = ui.allocate_exact_size(
            vec2(ui.available_width(), if small { 66. } else { 142. }),
            Sense::hover(),
        );
        let p = ui.painter();
        let live = self.session.is_some();
        let g = &self.graph;
        let tight = small || r.width() < 470.;
        let label = if g.unavailable {
            tr(en, "Bez měření", "Unavailable")
        } else if !live {
            tr(en, "Celý Mac", "Whole Mac")
        } else {
            tr(en, "Limit aktivní", "Limit active")
        };
        let ink = green();
        p.rect(
            r,
            10,
            layout::panel().lerp_to_gamma(ink, 0.03),
            Stroke::new(1_f32, layout::edge().lerp_to_gamma(ink, 0.12)),
            StrokeKind::Inside,
        );
        let x = r.left() + if tight { 10. } else { 18. };
        let y = r.top() + if small { 18. } else { 28. };
        p.circle_filled(pos2(x + 3., y), 3., ink);
        p.text(
            pos2(x + 13., y),
            Align2::LEFT_CENTER,
            label,
            controls::font(if tight { 12. } else { 14. }, true),
            ink,
        );
        let speed = g
            .rates
            .back()
            .map_or_else(|| "—".into(), |(_, v)| display(*v, s));
        let width = if tight { 132. } else { 199. };
        let size = if tight { 16. } else { 24. };
        let tw = p
            .layout_no_wrap(speed.clone(), controls::font(size, true), TEXT)
            .size()
            .x;
        p.text(
            pos2(x, y + if small { 26. } else { 38. }),
            Align2::LEFT_CENTER,
            speed,
            controls::font(size * ((width - 8.) / tw.max(1.)).min(1.), true),
            TEXT,
        );
        if !small {
            p.text(
                pos2(x, r.bottom() - 29.),
                Align2::LEFT_CENTER,
                format!("{}  {}", tr(en, "Max.", "Peak"), display(g.peak(), s)),
                controls::font(if tight { 11. } else { 13. }, false),
                MUTED,
            );
        }
        let chart = Rect::from_min_max(
            pos2(x + width, r.top() + if small { 10. } else { 18. }),
            r.right_bottom() - vec2(if tight { 11. } else { 19. }, if small { 10. } else { 33. }),
        );
        for i in 0..=3 {
            let y = chart.top() + chart.height() * i as f32 / 3.;
            p.line_segment(
                [pos2(chart.left(), y), pos2(chart.right(), y)],
                Stroke::new(1_f32, LINE),
            );
        }
        if !small {
            for (at, align, text) in [
                (chart.left(), Align2::LEFT_CENTER, "−30 s"),
                (chart.center().x, Align2::CENTER_CENTER, "−15 s"),
                (chart.right(), Align2::RIGHT_CENTER, tr(en, "Teď", "Now")),
            ] {
                p.text(
                    pos2(at, r.bottom() - 17.),
                    align,
                    text,
                    controls::font(11., false),
                    MUTED,
                );
            }
        }
        let Some(&(end, _)) = g.rates.back() else {
            return;
        };
        let peak = g.peak().max(1.);
        // Only include the limit in the scale when it is close to actual traffic.
        let cap = s.kbps as f32;
        let show_cap = live && cap <= peak * 1.5;
        let scale = if show_cap { cap.max(peak) } else { peak } * 1.1;
        let y = |v: f32| chart.bottom() - v / scale * chart.height();
        if show_cap {
            let a = pos2(chart.left(), y(cap));
            let b = pos2(chart.right(), y(cap));
            p.extend(Shape::dashed_line(
                &[a, b],
                Stroke::new(1_f32, Color32::from_rgb(241, 189, 116)),
                5.,
                4.,
            ));
        }
        let points: Vec<_> = g
            .rates
            .iter()
            .map(|(t, v)| {
                pos2(
                    chart.right() - chart.width() * end.duration_since(*t).as_secs_f32() / WINDOW,
                    y(*v),
                )
            })
            .collect();
        let mut fill = Mesh::default();
        for (i, &v) in points.iter().enumerate() {
            fill.colored_vertex(v, ink.gamma_multiply(0.31));
            fill.colored_vertex(pos2(v.x, chart.bottom()), Color32::TRANSPARENT);
            if i > 0 {
                let j = (2 * i) as u32;
                fill.add_triangle(j - 2, j - 1, j);
                fill.add_triangle(j, j - 1, j + 1);
            }
        }
        p.add(Shape::mesh(fill));
        p.circle_filled(*points.last().unwrap(), 3., ink);
        if let Some(mouse) = response.hover_pos().filter(|pos| chart.contains(*pos)) {
            if let Some((i, &point)) = points
                .iter()
                .enumerate()
                .min_by(|(_, a), (_, b)| (a.x - mouse.x).abs().total_cmp(&(b.x - mouse.x).abs()))
                && (point.x - mouse.x).abs() < 10.
            {
                p.circle_filled(point, 3., TEXT);
                let (t, v) = g.rates[i];
                response.on_hover_text(format!(
                    "−{:.1} s   ·   {}",
                    end.duration_since(t).as_secs_f32(),
                    display(v, s)
                ));
            }
        }
        p.add(Shape::line(points, Stroke::new(1.9_f32, ink)));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rates_and_resets() {
        let mut g = Graph::default();
        let t = Instant::now();
        let c = |id, bytes| Counter { id, bytes };
        g.sample(t, vec![c(1, 100), c(2, 500)]);
        g.sample(t + INTERVAL, vec![c(1, 62600), c(2, 0), c(3, 999999)]);
        assert_eq!(g.peak(), 1000.);
        assert_eq!(display(g.peak(), &Settings::default()), "1.00 Mb/s");
        for i in 2..=63 {
            g.sample(t + INTERVAL * i, vec![c(1, 62600)]);
        }
        assert_eq!(g.peak(), 0.);
        assert_eq!(g.rates.len(), 61);
        g.sample(t + Duration::from_secs(40), vec![c(1, 1234567)]);
        assert!(g.rates.is_empty());
    }
    #[test]
    fn mac_counters() {
        let mut g = Graph::default();
        g.sample(Instant::now(), adapters().expect("sysctl"));
        std::thread::sleep(INTERVAL);
        let data = adapters().expect("sysctl");
        g.sample(Instant::now(), data.clone());
        assert_eq!(g.rates.len(), 1);
        println!(
            "Current network speed: {}",
            display(g.peak(), &Settings::default())
        );
        assert!(data.iter().all(|c| c.id != 0));
        println!(
            "{} interfaces, {} received bytes",
            data.len(),
            data.iter().map(|c| c.bytes).sum::<u64>()
        );
    }
}
