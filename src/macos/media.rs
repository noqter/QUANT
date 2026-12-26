use super::*;
use layout::*;
use quant::mac::player::{self, Player};
use std::sync::{Arc, atomic::AtomicBool};
#[path = "frames.rs"]
mod frames;
// The last chosen playback volume, kept while QUANT runs.
static VOLUME: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0x3f80_0000);
type Copied = Result<(PathBuf, tempfile::TempDir)>;
struct Video {
    window: isize,
    frames: Option<frames::Frames>,
    player: Option<Player>,
    /// The file that is played: the original, or a copy of one AVFoundation cannot open.
    source: PathBuf,
    copy: Option<tempfile::TempDir>,
    job: Option<(mpsc::Receiver<Copied>, Arc<AtomicBool>)>,
    last: Option<Rect>,
}
impl Drop for Video {
    fn drop(&mut self) {
        if let Some((_, cancel)) = &self.job {
            cancel.store(true, SeqCst);
        }
        // The readers go before the copy is deleted.
        self.frames = None;
        self.player = None;
    }
}
impl Video {
    fn load(window: isize, path: &Path, audio: bool, ctx: &Context) -> Result<Self> {
        if !path.is_file() {
            return Err("missing".into());
        }
        let mut v = Self {
            window,
            frames: None,
            player: None,
            source: path.to_owned(),
            copy: None,
            job: None,
            last: None,
        };
        v.player = Player::open(path, !audio);
        if v.player.is_some() {
            v.start();
        } else {
            let (tx, rx) = mpsc::channel();
            let cancel = Arc::new(AtomicBool::new(false));
            let (file, stop, ctx) = (path.to_owned(), cancel.clone(), ctx.clone());
            std::thread::spawn(move || {
                let copied = tempfile::tempdir().map_err(err).and_then(|folder| {
                    let ffmpeg = engine::tool("ffmpeg");
                    player::playable_copy(&ffmpeg, &file, folder.path(), !audio, &stop)
                        .map(|path| (path, folder))
                });
                let _ = tx.send(copied);
                ctx.request_repaint();
            });
            v.job = Some((rx, cancel));
        }
        Ok(v)
    }
    fn start(&self) {
        if let Some(p) = &self.player {
            let volume = f32::from_bits(VOLUME.load(SeqCst));
            p.volume(volume, false);
            p.play(true);
        }
    }
    /// Takes the converted copy once it is ready.
    fn poll(&mut self, audio: bool) -> Result<()> {
        let Some((rx, _)) = &self.job else {
            return Ok(());
        };
        let copied = match rx.try_recv() {
            Err(mpsc::TryRecvError::Empty) => return Ok(()),
            result => result.map_err(err).and_then(|r| r),
        };
        self.job = None;
        let (path, folder) = copied?;
        self.player = Player::open(&path, !audio);
        (self.source, self.copy) = (path, Some(folder));
        self.start();
        Ok(())
    }
    fn paint(&mut self, ui: &mut Ui, r: Rect, seconds: f64, large: bool) {
        if self.player.is_none() {
            controls::place(
                ui,
                Rect::from_center_size(r.center(), Vec2::splat(22.)),
                Spinner::new(),
            );
            return;
        }
        if large {
            let frames = self
                .frames
                .get_or_insert_with(|| frames::Frames::start(self.source.clone(), ui.ctx().clone()));
            if frames.paint(ui, r, seconds) {
                if self.last.take().is_some()
                    && let Some(p) = &self.player
                {
                    p.place(self.window, None);
                }
                return;
            }
        } else {
            self.frames = None;
        }
        let scale = ui.ctx().zoom_factor();
        let rect = Rect::from_min_size((r.min.to_vec2() * scale).to_pos2(), r.size() * scale);
        if self.last != Some(rect)
            && let Some(p) = &self.player
        {
            let area = [rect.left(), rect.top(), rect.width(), rect.height()];
            p.place(self.window, Some(area.map(f64::from)));
            self.last = Some(rect);
        }
    }
}
pub struct Preview {
    path: PathBuf,
    image: Option<TextureHandle>,
    video: Option<Video>,
    part: timeline::Cut,
    audio: bool,
    fullscreen: bool,
    pub trim: bool,
}
impl Preview {
    #[cfg(test)]
    pub fn demo() -> Self {
        Self {
            path: "QUANT Clip 2026-12-13 11-18-11.mp4".into(),
            image: None,
            video: None,
            part: timeline::Cut::demo(),
            audio: false,
            fullscreen: false,
            trim: false,
        }
    }
    fn new(a: &AppHandle, e: &engine::Entry) -> Result<Self> {
        let mut view = Preview {
            path: e.path.clone(),
            image: None,
            video: None,
            part: Default::default(),
            audio: matches!(e.kind, "audio" | "voice"),
            fullscreen: false,
            trim: false,
        };
        if e.kind == "image" {
            let img = engine::open_picture(&e.path)?
                .thumbnail(1500, 1000)
                .into_rgba8();
            view.image = Some(a.ctx.load_texture(
                "preview",
                ColorImage::from_rgba_unmultiplied([img.width() as _, img.height() as _], &img),
                Default::default(),
            ));
        } else {
            view.video = Some(Video::load(a.hwnd, &e.path, view.audio, &a.ctx)?)
        }
        Ok(view)
    }
}
#[derive(Default)]
pub struct FileUI {
    pub filter: String,
    pub query: String,
    sort: String,
    searching: bool,
    /// Each picture with the last frame that showed it.
    thumbs: HashMap<ThumbKey, (Option<TextureHandle>, u64)>,
    loading: Option<mpsc::Receiver<(ThumbKey, Option<ColorImage>)>>,
    /// Selected files. Paths keep the selection when the order of the list changes.
    pub picked: HashSet<PathBuf>,
    /// Where a Shift selection starts.
    anchor: Option<PathBuf>,
    /// Files in the open recycle dialog when there are more of them.
    batch: Vec<engine::Entry>,
    pub rename: Option<(usize, String)>,
    pub feedback: Option<(String, Instant)>,
    pub pending: bool,
    pub dirty: bool,
    focus: bool,
}
type ThumbKey = (PathBuf, u64, u64);
const THUMBS: usize = 96;
impl FileUI {
    /// Ctrl switches one file, Shift takes everything from the last clicked one.
    fn pick(&mut self, order: &[&Path], at: usize, keys: Modifiers) {
        if !keys.shift {
            let path = order[at].to_owned();
            if !self.picked.remove(&path) {
                self.picked.insert(path.clone());
            }
            self.anchor = Some(path);
            return;
        }
        let anchor = self.anchor.as_deref();
        let from = order.iter().position(|p| Some(*p) == anchor).unwrap_or(at);
        self.anchor = Some(order[from].to_owned());
        if !keys.command {
            self.picked.clear();
        }
        let range = from.min(at)..=from.max(at);
        self.picked.extend(order[range].iter().map(|p| p.to_path_buf()));
    }
    fn thumb(&mut self, ctx: &Context, e: &engine::Entry, live: bool) -> Option<TextureHandle> {
        if matches!(e.kind, "audio" | "voice") {
            return None;
        }
        let key = (e.path.clone(), e.modified, e.size);
        if let Some((texture, used)) = self.thumbs.get_mut(&key) {
            *used = ctx.cumulative_pass_nr();
            return texture.clone();
        }
        if live && self.loading.is_none() {
            let (tx, rx) = mpsc::channel();
            self.loading = Some(rx);
            let ctx = ctx.clone();
            std::thread::spawn(move || {
                let img = engine::thumbnail(&key.0, &dir().join("thumbs"))
                    .ok()
                    .and_then(|path| image::open(path).ok())
                    .map(|img| {
                        let rgb = img.thumbnail(360, 204).to_rgb8();
                        ColorImage::from_rgb([rgb.width() as _, rgb.height() as _], &rgb)
                    });
                let _ = tx.send((key, img));
                ctx.request_repaint();
            });
        }
        None
    }
    #[cfg(test)]
    pub(super) fn sort_by(&mut self, order: &str) {
        self.sort = order.into();
    }
    #[cfg(test)]
    pub(super) fn sample_video(&mut self, ctx: &Context, entries: &[engine::Entry]) {
        let tmp = tempfile::tempdir().unwrap();
        let file = tmp.path().join("sample.mp4");
        let ok = engine::hidden(std::process::Command::new(engine::tool("ffmpeg")))
            .args([
                "-loglevel",
                "error",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=size=480x270:rate=10:duration=2",
                "-c:v",
                "libx264",
            ])
            .arg(&file)
            .status()
            .unwrap();
        assert!(ok.success());
        let img = image::open(engine::thumbnail(&file, tmp.path()).unwrap())
            .unwrap()
            .to_rgb8();
        let tex = ctx.load_texture(
            "offline-thumbnail",
            ColorImage::from_rgb([img.width() as _, img.height() as _], &img),
            TextureOptions::LINEAR,
        );
        for entry in entries {
            self.thumbs.insert(
                (entry.path.clone(), entry.modified, entry.size),
                (Some(tex.clone()), 0),
            );
        }
    }
    fn receive_thumbnail(&mut self, ctx: &Context) {
        if let Some(rx) = &self.loading {
            match rx.try_recv() {
                Ok((id, img)) => {
                    // Clearing everything would load the visible rows again.
                    if self.thumbs.len() >= THUMBS
                        && let Some(oldest) = self
                            .thumbs
                            .iter()
                            .min_by_key(|(_, (_, used))| *used)
                            .map(|(key, _)| key.clone())
                    {
                        self.thumbs.remove(&oldest);
                    }
                    let texture =
                        img.map(|c| ctx.load_texture("thumbnail", c, TextureOptions::LINEAR));
                    self.thumbs.insert(id, (texture, ctx.cumulative_pass_nr()));
                    self.loading = None;
                }
                Err(mpsc::TryRecvError::Disconnected) => self.loading = None,
                _ => {}
            }
        }
    }
}
fn count(en: bool, n: usize) -> String {
    let word = match n {
        1 => tr(en, "soubor", "file"),
        2..=4 => tr(en, "soubory", "files"),
        _ => tr(en, "souborů", "files"),
    };
    format!("{n} {word}")
}
fn icon_button(
    ui: &mut Ui,
    icons: &HashMap<String, TextureHandle>,
    rect: Rect,
    key: &str,
    hint: &str,
    accent: Color32,
) -> bool {
    let resp = ui
        .interact(rect, ui.id().with(("icon", key, hint)), Sense::click())
        .on_hover_cursor(CursorIcon::PointingHand);
    controls::tooltip(&resp, hint);
    let hover = controls::hover(ui.ctx(), resp.id.with("hover"), resp.hovered());
    ui.painter().rect_filled(
        rect,
        7,
        accent.gamma_multiply(if resp.is_pointer_button_down_on() {
            0.18
        } else {
            0.10 * hover
        }),
    );
    if let Some(texture) = icons.get(key) {
        ui.painter().image(
            texture.id(),
            Rect::from_center_size(
                rect.center(),
                Vec2::splat(if matches!(key, "rename" | "trash") {
                    if controls::compact(ui) { 19. } else { 23. }
                } else if controls::compact(ui) {
                    16.
                } else {
                    19.
                }),
            ),
            Rect::from_min_max(Pos2::ZERO, pos2(1., 1.)),
            MUTED.lerp_to_gamma(accent, hover),
        );
    }
    resp.clicked()
}
impl App {
    pub fn success(&mut self, label: &str) {
        self.notice.clear();
        self.files.feedback = Some((label.into(), Instant::now()));
        self.a.ctx.request_repaint();
    }
    pub fn cancel_file_edit(&mut self) {
        self.files.rename = None;
        self.delete = None;
        self.files.batch.clear();
        self.files.focus = false;
    }
    pub fn trashed(&mut self, total: usize, failed: usize, msg: &str) {
        let en = self.p.en;
        if failed == 0 {
            let done = tr(en, "Přesunuto do koše", "Moved to Trash");
            return self.success(&if total > 1 {
                format!("{done} · {}", count(en, total))
            } else {
                done.into()
            });
        }
        self.notice = record::message(en, msg);
        if total > 1 {
            let part = tr(en, "Nepřesunuto", "Not moved");
            self.notice = format!("{part}: {failed} / {total} · {}", self.notice);
        }
    }
    pub fn open_output(&mut self) {
        if let Err(e) = system::explore(&self.p.folder, false) {
            self.notice = record::message(self.p.en, &e)
        }
    }
    fn copy_media(&mut self, paths: &[PathBuf]) {
        let en = self.p.en;
        match system::copy_files(self.a.hwnd, paths) {
            Ok(()) if paths.len() > 1 => self.success(&format!(
                "{}: {} · {}",
                tr(en, "Zkopírováno", "Copied"),
                count(en, paths.len()),
                tr(en, "vlož přes ⌘V", "paste with ⌘V"),
            )),
            Ok(()) => self.success(tr(
                en,
                "Zkopírováno · vlož přes ⌘V",
                "File copied · paste with ⌘V",
            )),
            Err(msg) => self.notice = record::message(self.p.en, &msg),
        }
    }
    /// Draws the notice above a page. The page below is laid out in its final
    /// place. Shift its shapes by the returned distance to slide it there.
    pub fn feedback_ui(&mut self, ui: &mut Ui) -> f32 {
        let top = ui.cursor().top();
        let height = if controls::compact(ui) { 34. } else { 40. };
        let ctx = ui.ctx().clone();
        // Work that ends at once must not flash a spinner.
        let started = Id::new("work-started");
        let now = ctx.input(|i| i.time);
        let working = if self.files.pending || self.busy {
            let since = ctx.data_mut(|d| *d.get_temp_mut_or_insert_with(started, || now));
            let wait = 0.1 - (now - since);
            if wait > 0. {
                ctx.request_repaint_after(Duration::from_secs_f64(wait));
            }
            wait <= 0.
        } else {
            ctx.data_mut(|d| d.remove::<f64>(started));
            false
        };
        let shown = working
            || !self.notice.is_empty()
            || self
                .files
                .feedback
                .as_ref()
                .is_some_and(|(_, time)| time.elapsed() < Duration::from_secs(3));
        let space = if shown { height + ui.spacing().item_spacing.y } else { 0. };
        let open = controls::glide(&ctx, Id::new("feedback-space"), space);
        // Uncovered from above by the sliding page, never drawn under it.
        let clip = ui.clip_rect();
        ui.set_clip_rect(clip.with_max_y(clip.bottom().min(top + open)));
        self.feedback_banner(ui, working, height);
        ui.set_clip_rect(clip);
        controls::snap(&ctx, open - space)
    }
    fn feedback_banner(&mut self, ui: &mut Ui, working: bool, height: f32) {
        let en = self.p.en;
        let error = !self.notice.is_empty();
        let (msg, color) = if working {
            (
                if self.files.pending {
                    tr(en, "Přesouvám do koše…", "Moving to Trash…")
                } else {
                    tr(en, "Zpracovávám…", "Working…")
                },
                TEXT,
            )
        } else if error {
            self.files.feedback = None;
            (self.notice.as_str(), RED)
        } else if let Some((msg, time)) = &self.files.feedback {
            let left = Duration::from_secs(3).saturating_sub(time.elapsed());
            if left.is_zero() {
                self.files.feedback = None;
                return;
            }
            ui.ctx().request_repaint_after(left);
            (msg.as_str(), green())
        } else {
            return;
        };
        let small = controls::compact(ui);
        let r = ui.allocate_space(vec2(ui.available_width(), height)).1;
        ui.painter().rect(
            r,
            8,
            panel().lerp_to_gamma(color, if working { 0.025 } else { 0.055 }),
            Stroke::new(1.0_f32, edge().lerp_to_gamma(color, 0.12)),
            StrokeKind::Inside,
        );
        let pos = r.left_center() + vec2(18., 0.);
        if working {
            ui.put(
                Rect::from_center_size(pos, Vec2::splat(16.)),
                Spinner::new().size(14.),
            );
        } else if error {
            ui.painter()
                .circle_stroke(pos, 7., Stroke::new(1.35_f32, color));
            ui.painter().text(
                pos,
                Align2::CENTER_CENTER,
                "!",
                controls::font(12., true),
                color,
            );
        } else {
            self.icon(ui.painter(), "check", pos, 16., green())
        }
        let right = if self.busy { 86. } else { 38. };
        let g = controls::single_line(
            ui,
            msg,
            controls::font(if small { 12. } else { 13. }, false),
            TEXT,
            r.width() - 33. - right,
        );
        if g.elided {
            ui.interact(
                r.shrink2(vec2(right, 0.)),
                ui.id().with("msg"),
                Sense::hover(),
            )
            .on_hover_text(msg);
        }
        ui.painter()
            .galley(r.left_center() + vec2(33., -g.size().y * 0.5), g, TEXT);
        if self.busy {
            if ui
                .put(
                    Rect::from_center_size(r.right_center() - vec2(42., 0.), vec2(74., 25.)),
                    Button::new(tr(en, "Zrušit", "Cancel")),
                )
                .clicked()
            {
                self.cancel.store(true, SeqCst)
            }
        } else if !working
            && icon_button(
                ui,
                &self.icons,
                Rect::from_center_size(r.right_center() - vec2(18., 0.), Vec2::splat(26.)),
                "hide",
                tr(en, "Zavřít", "Dismiss"),
                TEXT,
            )
        {
            self.files.feedback = None;
            self.notice.clear();
        }
    }
    fn file_dialog(&mut self, ui: &mut Ui, i: usize) {
        let en = self.p.en;
        let trash = self.delete.is_some();
        let Some(e) = self.lib.get(i).cloned() else {
            self.cancel_file_edit();
            return;
        };
        let batch = self.files.batch.len();
        let small = controls::compact(ui);
        let mut accept = false;
        let mut cancel = false;
        let width = ui.available_width().min(620.);
        let inset = (ui.available_width() - width) / 2.;
        ui.add_space(if small { 3. } else { 46. });
        let rect = ui.available_rect_before_wrap().shrink2(vec2(inset, 0.));
        ui.scope_builder(UiBuilder::new().max_rect(rect), |ui| {
            Frame::new()
                .fill(panel())
                .stroke(Stroke::new(1.0_f32, edge()))
                .corner_radius(12)
                .inner_margin(if small { 17 } else { 30 })
                .show(ui, |ui| {
                    ui.set_min_width(ui.available_width());
                    ui.spacing_mut().item_spacing =
                        if small { vec2(9., 10.) } else { vec2(14., 16.) };
                    let head = ui
                        .allocate_space(vec2(ui.available_width(), if small { 30. } else { 40. }))
                        .1;
                    self.icon(
                        ui.painter(),
                        if trash { "trash" } else { "rename" },
                        head.left_center() + vec2(14., 0.),
                        if small { 22. } else { 27. },
                        if trash { RED } else { TEXT },
                    );
                    ui.painter().text(
                        head.left_center() + vec2(if small { 34. } else { 42. }, 0.),
                        Align2::LEFT_CENTER,
                        if batch > 0 {
                            tr(en, "Přesunout {} do koše?", "Move {} to Trash?")
                                .replace("{}", &count(en, batch))
                        } else if trash {
                            tr(en, "Přesunout do koše?", "Move to Trash?").into()
                        } else {
                            tr(en, "Přejmenovat soubor", "Rename file").to_owned()
                        },
                        controls::font(if small { 18. } else { 23. }, true),
                        TEXT,
                    );
                    ui.add_space(2.);
                    if let Some((_, name)) = &mut self.files.rename {
                        let ext = e.path.extension().and_then(|v| v.to_str()).unwrap_or("mp4");
                        ui.horizontal(|ui| {
                            let field = ui.add(
                                TextEdit::singleline(name)
                                    .desired_width(
                                        ui.available_width() - if small { 76. } else { 94. },
                                    )
                                    .font(controls::font(if small { 16. } else { 19. }, false))
                                    .margin(Margin::symmetric(11, 12)),
                            );
                            if self.files.focus {
                                self.files.focus = false;
                                field.request_focus();
                                use eframe::egui::text::{CCursor, CCursorRange};
                                if let Some(mut state) = TextEdit::load_state(ui.ctx(), field.id) {
                                    state.cursor.set_char_range(Some(CCursorRange::two(
                                        CCursor::new(0),
                                        CCursor::new(name.chars().count()),
                                    )));
                                    state.store(ui.ctx(), field.id);
                                }
                            }
                            accept = field.lost_focus() && ui.input(|k| k.key_pressed(Key::Enter));
                            ui.colored_label(MUTED, format!(".{ext}"));
                        });
                    } else {
                        let names = self.files.batch.iter().map(|e| e.name.as_str());
                        let names = names.collect::<Vec<_>>().join("\n");
                        let mut name = e.name.clone();
                        if batch > 1 {
                            name += &format!(" + {}", count(en, batch - 1));
                        }
                        ui.add(
                            Label::new(
                                RichText::new(name)
                                    .font(controls::font(if small { 16. } else { 19. }, true))
                                    .color(TEXT),
                            )
                            .truncate(),
                        )
                        .on_hover_text(if batch > 0 { &names } else { &e.name });
                        ui.colored_label(
                            MUTED,
                            if batch > 1 {
                                tr(
                                    en,
                                    "Soubory můžeš obnovit z koše.",
                                    "You can restore these files from the Trash.",
                                )
                            } else {
                                tr(
                                    en,
                                    "Soubor můžeš obnovit z koše.",
                                    "You can restore this file from the Trash.",
                                )
                            },
                        );
                    }
                    ui.add_space(if small { 8. } else { 16. });
                    ui.columns(2, |cols| {
                        let button = |u: &mut Ui, label: &str, fill: Color32, fg: Color32| {
                            let w = u.available_width();
                            u.add_sized(
                                vec2(w, if small { 44. } else { 53. }),
                                Button::new(
                                    RichText::new(label)
                                        .font(controls::font(if small { 15. } else { 17. }, true))
                                        .color(fg),
                                )
                                .fill(fill)
                                .corner_radius(9),
                            )
                            .on_hover_cursor(CursorIcon::PointingHand)
                            .clicked()
                        };
                        cancel = button(&mut cols[0], tr(en, "Zrušit", "Cancel"), edge(), TEXT);
                        accept |= button(
                            &mut cols[1],
                            if trash {
                                tr(en, "Do koše", "Move to Trash")
                            } else {
                                tr(en, "Uložit", "Save")
                            },
                            if trash { RED } else { TEXT },
                            BG,
                        );
                    });
                });
        });
        if cancel {
            self.cancel_file_edit();
            self.notice.clear()
        } else if accept {
            if trash {
                let mut list = std::mem::take(&mut self.files.batch);
                if list.is_empty() {
                    list.push(e);
                }
                self.cancel_file_edit();
                self.files.pending = true;
                let folder = self.p.folder.clone();
                let a = self.a.clone();
                std::thread::spawn(move || {
                    let thumbs = dir().join("thumbs");
                    let errors: Vec<String> = list
                        .iter()
                        .filter_map(|e| {
                            engine::trash_entry(&folder, &e.path, e.size, e.modified, &thumbs).err()
                        })
                        .collect();
                    let first = errors.first().cloned().unwrap_or_default();
                    let _ = a.emit("trash-done", (list.len(), errors.len(), first));
                });
            } else if let Some((_, name)) = &self.files.rename {
                match engine::rename_entry(&self.p.folder, &e, name, &dir().join("thumbs")) {
                    Ok(path) => {
                        if self.files.picked.remove(&e.path) {
                            self.files.picked.insert(path);
                        }
                        self.library_load();
                        self.success(tr(en, "Soubor přejmenován", "File renamed"))
                    }
                    Err(e) => self.notice = record::message(en, &e),
                }
            }
        }
    }
    pub fn library_load(&mut self) {
        self.cancel_file_edit();
        self.files.dirty = false;
        self.lib = engine::library(&self.p.folder);
        let lib: HashSet<&PathBuf> = self.lib.iter().map(|e| &e.path).collect();
        self.files.picked.retain(|p| lib.contains(p));
    }
    fn export(&mut self, files: Vec<PathBuf>) {
        if let Some(folder) = rfd::FileDialog::new().pick_folder() {
            self.work(move |cancel| engine::export(&files, &folder, cancel));
        }
    }
    /// Actions for the selected files. It stays at the bottom while the list scrolls.
    fn selection_bar(&mut self, ui: &mut Ui, order: &[usize], small: bool) -> Option<&'static str> {
        let en = self.p.en;
        let files = order.iter().map(|&i| &self.lib[i]);
        let picked = files.filter(|e| self.files.picked.contains(&e.path));
        let (n, size) = picked.fold((0, 0), |(n, size), e| (n + 1, size + e.size));
        if n == 0 {
            return None;
        }
        let view = ui.clip_rect();
        let h = if small { 40. } else { 50. };
        let r = Rect::from_x_y_ranges(ui.max_rect().x_range(), view.bottom() - h - 8.0..=view.bottom() - 8.);
        // Files under the bar must not react.
        ui.interact(r, ui.id().with("selection"), Sense::click());
        ui.painter().rect(
            r,
            10,
            Color32::from_rgb(38, 38, 44),
            Stroke::new(1.0_f32, Color32::from_rgb(70, 70, 80)),
            StrokeKind::Inside,
        );
        let mut action = None;
        let side = if small { 30. } else { 36. };
        let mut x = r.right() - 6.;
        for (key, icon, hint, color) in [
            ("clear", "hide", tr(en, "Zrušit výběr · Esc", "Clear selection · Esc"), TEXT),
            ("trash", "trash", tr(en, "Přesunout vybrané do koše", "Move selected to Trash"), RED),
            ("export", "download", tr(en, "Exportovat do složky", "Export to folder"), TEXT),
            ("share", "share", tr(en, "Sdílet · kopírovat vybrané", "Share · copy selected"), TEXT),
        ] {
            let at = Rect::from_center_size(pos2(x - side / 2., r.center().y), Vec2::splat(side));
            x -= side + 3.;
            // One job at a time. Its progress is shown at the top.
            let enabled = key != "export" || !self.busy;
            ui.add_enabled_ui(enabled, |ui| {
                if icon_button(ui, &self.icons, at, icon, hint, color) && enabled {
                    action = Some(key)
                }
            });
        }
        if n < order.len() {
            let label = tr(en, "Vybrat vše", "Select all");
            let w = if small { 82. } else { 104. };
            let at = Rect::from_min_size(pos2(x - w, r.center().y - side / 2.), vec2(w, side));
            if controls::choice(ui, at, label, false).clicked() {
                action = Some("all")
            }
            x -= w + 6.;
        }
        let mut text = format!("{}: {n}", tr(en, "Vybráno", "Selected"));
        if !small {
            text += &format!("  ·  {}", share::bytes(size));
        }
        let font = controls::font(if small { 12.5 } else { 14. }, true);
        let g = controls::single_line(ui, &text, font, TEXT, x - r.left() - 14.);
        ui.painter().galley(pos2(r.left() + 14., r.center().y - g.size().y / 2.), g, TEXT);
        action
    }
    pub fn library_ui(&mut self, ui: &mut Ui) {
        let en = self.p.en;
        if self.files.pending {
            return;
        }
        if let Some(i) = self
            .delete
            .or_else(|| self.files.rename.as_ref().map(|(i, _)| *i))
        {
            self.file_dialog(ui, i);
            return;
        }
        let small = controls::compact(ui);
        let r = ui
            .allocate_space(vec2(ui.available_width(), if small { 29. } else { 36. }))
            .1;
        let t = |cs, en_| tr(en, cs, en_);
        let w = (r.width() - 102.) * 0.5;
        let kinds = [
            ("", t("Vše", "All")),
            ("clip", t("Klipy", "Clips")),
            ("recording", t("Záznamy", "Recordings")),
            ("voice", t("Hlas", "Voice")),
            ("video", t("Videa", "Videos")),
            ("image", t("Obrázky", "Images")),
            ("audio", t("Zvuk", "Audio")),
        ]
        .map(|(k, n)| (k.to_owned(), n.to_owned()));
        let sorts = [
            ("", t("Nejnovější", "Newest")),
            ("old", t("Nejstarší", "Oldest")),
            ("name", t("Název", "Name")),
            ("size", t("Velikost", "Size")),
        ]
        .map(|(k, n)| (k.to_owned(), n.to_owned()));
        let r1 = r.with_max_x(r.left() + w);
        controls::combo(ui, r1, "kind", "", &mut self.files.filter, &kinds);
        controls::combo(
            ui,
            r1.translate(vec2(w + 6., 0.)),
            "sort",
            "",
            &mut self.files.sort,
            &sorts,
        );
        for (i, key, hint) in [
            (0, "folder", t("Otevřít složku", "Open folder")),
            (1, "refresh", t("Obnovit", "Refresh")),
            (2, "glass", t("Hledat", "Search")),
        ] {
            let area = Rect::from_center_size(
                r.right_center() - vec2(15. + i as f32 * 32., 0.),
                vec2(30., r.height()),
            );
            if icon_button(
                ui,
                &self.icons,
                area,
                key,
                hint,
                if i == 2 && self.files.searching {
                    green()
                } else {
                    TEXT
                },
            ) {
                match i {
                    0 => self.open_output(),
                    1 => {
                        self.files.thumbs.clear();
                        self.library_load()
                    }
                    _ => {
                        self.files.searching = !self.files.searching;
                        self.files.query.clear();
                        if self.files.searching {
                            ui.memory_mut(|m| m.request_focus(Id::new("library-search")))
                        }
                    }
                }
            }
        }
        if self.files.searching {
            ui.add(
                TextEdit::singleline(&mut self.files.query)
                    .id(Id::new("library-search"))
                    .desired_width(f32::INFINITY)
                    .hint_text(t("Název souboru", "Search by filename")),
            );
        }
        let q = self.files.query.trim().to_lowercase();
        let mut order: Vec<usize> = (0..self.lib.len())
            .filter(|&i| {
                let e = &self.lib[i];
                (self.files.filter.is_empty() || self.files.filter == e.kind)
                    && e.name.to_lowercase().contains(&q)
            })
            .collect();
        match self.files.sort.as_str() {
            "old" => order.reverse(),
            "size" => order.sort_by_key(|&i| std::cmp::Reverse(self.lib[i].size)),
            "name" => order.sort_by_cached_key(|&i| self.lib[i].name.to_lowercase()),
            _ => {}
        }
        if order.is_empty() {
            ui.add_space(12.);
            ui.colored_label(
                MUTED,
                if self.lib.is_empty() {
                    t(
                        "Zde uvidíš uložené klipy a další média.",
                        "Saved clips and media will appear here.",
                    )
                } else {
                    t("Žádné výsledky.", "No matching files.")
                },
            );
        }
        self.files.receive_thumbnail(ui.ctx());
        let selecting = order.iter().any(|&i| self.files.picked.contains(&self.lib[i].path));
        let typing = ui.ctx().wants_keyboard_input();
        let mut all = !typing && ui.input_mut(|i| i.consume_key(Modifiers::COMMAND, Key::A));
        let mut action = None;
        for &i in &order {
            let e = &self.lib[i];
            let picked = self.files.picked.contains(&e.path);
            ui.push_id(i, |ui| {
                let r = ui
                    .allocate_space(vec2(ui.available_width(), if small { 94. } else { 100. }))
                    .1;
                if !ui.is_rect_visible(r) {
                    return;
                }
                let side = if small { 31. } else { 38. };
                let bin = Rect::from_center_size(
                    r.right_center() - vec2(side * 0.5 + 7., if small { -25. } else { 0. }),
                    Vec2::splat(side),
                );
                let step = vec2(-side - 5., 0.);
                let folder = bin.translate(step);
                let share = folder.translate(step);
                let rename = share.translate(step);
                let body = if small {
                    r.with_max_y(rename.top() - 1.)
                } else {
                    r.with_max_x(rename.left() - 4.)
                };
                let area = Rect::from_min_size(
                    r.min + vec2(7., 7.),
                    vec2(if small { 105. } else { 152. }, r.height() - 14.),
                );
                let mut open = ui.interact(body, ui.id().with("open-file"), Sense::click());
                if small {
                    open = open.union(ui.interact(
                        area.with_min_y(body.bottom()),
                        ui.id().with("open-thumb"),
                        Sense::click(),
                    ));
                }
                let open = open.on_hover_cursor(CursorIcon::PointingHand);
                let hover = controls::hover(ui.ctx(), open.id.with("hover"), open.hovered());
                let bg = panel().lerp_to_gamma(raised(), hover);
                let line = if picked { Stroke::new(1.5_f32, green()) } else { Stroke::new(1.0_f32, edge()) };
                ui.painter().rect(r, 9, bg, line, StrokeKind::Inside);
                ui.painter().rect_filled(area, 6, Color32::from_gray(8));
                if let Some(tex) = self.files.thumb(ui.ctx(), e, self.a.hwnd != 0) {
                    let size = tex.size_vec2();
                    let factor = (area.width() / size.x).min(area.height() / size.y);
                    ui.painter().image(
                        tex.id(),
                        Rect::from_center_size(area.center(), size * factor),
                        Rect::from_min_max(Pos2::ZERO, pos2(1., 1.)),
                        Color32::WHITE,
                    );
                } else {
                    if let Some(icon) = self.icons.get(match e.kind {
                        "audio" | "voice" => "audio",
                        "image" => "image",
                        _ => "play",
                    }) {
                        ui.painter().image(
                            icon.id(),
                            Rect::from_center_size(area.center(), Vec2::splat(22.)),
                            Rect::from_min_max(Pos2::ZERO, pos2(1., 1.)),
                            MUTED,
                        );
                    }
                }
                // Kind label in the top left corner, coloured like the rest of QUANT.
                let (kind, dot) = match e.kind {
                    "clip" => (t("Klip", "Clip"), green()),
                    "recording" => (t("Záznam", "Recording"), Color32::from_rgb(255, 92, 108)),
                    "voice" => (t("Hlas", "Voice"), Color32::from_rgb(196, 140, 255)),
                    "video" => (t("Video", "Video"), Color32::from_rgb(125, 194, 255)),
                    "audio" => (t("Zvuk", "Audio"), Color32::from_rgb(255, 196, 90)),
                    _ => (t("Obrázek", "Image"), Color32::from_rgb(110, 220, 210)),
                };
                let label = ui.painter().layout_no_wrap(
                    kind.to_owned(),
                    controls::font(if small { 10.5 } else { 11. }, true),
                    TEXT,
                );
                let badge = Rect::from_min_size(
                    area.left_top() + vec2(5., 5.),
                    vec2(label.size().x + 23., if small { 17. } else { 19. }),
                );
                ui.painter().rect(
                    badge,
                    badge.height() / 2.,
                    Color32::from_rgba_unmultiplied(14, 14, 17, 225),
                    Stroke::new(1.0_f32, Color32::from_white_alpha(28)),
                    StrokeKind::Inside,
                );
                ui.painter()
                    .circle_filled(badge.left_center() + vec2(9., 0.), 3., dot);
                ui.painter().galley(
                    pos2(badge.left() + 16., badge.center().y - label.size().y / 2.),
                    label,
                    TEXT,
                );
                let x = area.right() + 10.;
                let title = controls::single_line(
                    ui,
                    &e.name,
                    controls::font(if small { 13. } else { 15. }, true),
                    TEXT,
                    body.right() - x - 7.,
                );
                if title.elided {
                    controls::tooltip(&open, &e.name);
                }
                ui.painter()
                    .galley(pos2(x, body.center().y - 18.), title, TEXT);
                let stamp = chrono::DateTime::from_timestamp_millis(e.modified as i64)
                    .map(|d| {
                        d.with_timezone(&chrono::Local)
                            .format("%d.%m.%y  %H:%M")
                            .to_string()
                    })
                    .unwrap_or_default();
                let meta = controls::single_line(
                    ui,
                    &format!("{}  ·  {}", stamp, share::bytes(e.size)),
                    controls::font(12., false),
                    MUTED,
                    body.right() - x - 5.,
                );
                ui.painter()
                    .galley(pos2(x, body.center().y + 4.), meta, MUTED);
                let keys = ui.input(|i| i.modifiers);
                if open.clicked() {
                    // While files are selected, a click changes the selection.
                    let pick = selecting || keys.command || keys.shift;
                    action = Some((i, if pick { "pick" } else { "preview" }))
                }
                if selecting || ui.rect_contains_pointer(r) {
                    let at = Rect::from_center_size(area.right_top() + vec2(-15., 15.), Vec2::splat(28.));
                    let label = tr(en, "Vybrat", "Select");
                    if controls::checkbox_at(ui, at, &mut picked.clone(), label).clicked() {
                        action = Some((i, "pick"))
                    }
                }
                for (bounds, icon, hint, fg) in [
                    (rename, "rename", tr(en, "Přejmenovat", "Rename"), TEXT),
                    (
                        share,
                        "share",
                        tr(en, "Sdílet · kopírovat soubor", "Share · copy file"),
                        TEXT,
                    ),
                    (
                        folder,
                        "folder",
                        tr(en, "Zobrazit ve složce", "Show in folder"),
                        TEXT,
                    ),
                    (
                        bin,
                        "trash",
                        tr(en, "Přesunout do koše", "Move to Trash"),
                        RED,
                    ),
                ] {
                    if icon_button(ui, &self.icons, bounds, icon, hint, fg) {
                        action = Some((i, icon))
                    }
                }
            });
        }
        let bar = self.selection_bar(ui, &order, small);
        if selecting {
            // The last file can scroll above the bar.
            ui.add_space(if small { 50. } else { 62. });
        }
        let chosen = |app: &Self| -> Vec<engine::Entry> {
            let files = order.iter().map(|&i| app.lib[i].clone());
            files.filter(|e| app.files.picked.contains(&e.path)).collect()
        };
        let paths = |app: &Self| chosen(app).into_iter().map(|e| e.path).collect::<Vec<_>>();
        match bar {
            Some("clear") => self.files.picked.clear(),
            Some("share") => self.copy_media(&paths(self)),
            Some("export") => self.export(paths(self)),
            Some("trash") => {
                let list = chosen(self);
                self.notice.clear();
                self.files.feedback = None;
                self.delete = self.lib.iter().position(|e| e.path == list[0].path);
                self.files.batch = list;
            }
            Some(_) => all = true,
            None => {}
        }
        if all {
            self.files.picked.extend(order.iter().map(|&i| self.lib[i].path.clone()));
        }
        if let Some((i, "pick")) = action {
            let list: Vec<&Path> = order.iter().map(|&i| self.lib[i].path.as_path()).collect();
            let at = order.iter().position(|&n| n == i).unwrap();
            self.files.pick(&list, at, ui.input(|i| i.modifiers));
        } else if let Some((i, what)) = action {
            self.notice.clear();
            self.files.feedback = None;
            let e = &self.lib[i];
            match what {
                "trash" => self.delete = Some(i),
                "rename" => {
                    self.files.rename = Some((
                        i,
                        e.path
                            .file_stem()
                            .unwrap_or_default()
                            .to_string_lossy()
                            .into(),
                    ));
                    self.files.focus = true
                }
                "share" => self.copy_media(std::slice::from_ref(&e.path.clone())),
                "folder" => {
                    if let Err(msg) = system::explore(&e.path, true) {
                        self.notice = record::message(en, &msg)
                    }
                }
                _ => match Preview::new(&self.a, e) {
                    Ok(v) => self.preview = Some(v),
                    Err(msg) => {
                        self.notice = format!(
                            "{} · {msg}",
                            tr(en, "Soubor se nepodařilo otevřít", "Can't open file")
                        )
                    }
                },
            }
        }
    }
    pub fn close_preview(&mut self) {
        if let Some(v) = self.preview.take()
            && v.fullscreen
        {
            self.a
                .ctx
                .send_viewport_cmd(ViewportCommand::Fullscreen(false));
        }
    }
    pub fn preview_ui(&mut self, ui: &mut Ui) {
        let en = self.p.en;
        let small = controls::compact(ui);
        let v = self.preview.as_mut().unwrap();
        let bounds = ui.available_rect_before_wrap();
        let escape = ui.input(|i| i.key_pressed(Key::Escape));
        let full = v.fullscreen;
        let mut close = escape && !full && !v.trim;
        if escape && !full {
            v.trim = false
        }
        let mut toggle = ui.input(|i| {
            i.key_pressed(Key::F11)
                || (i.modifiers.ctrl && i.modifiers.mac_cmd && i.key_pressed(Key::F))
        }) || (escape && full);
        let mut copy = false;
        let mut cut = false;
        let d = if small { 30. } else { 36. };
        let pad = if small { 10. } else { 22. };
        let top = if full {
            0.
        } else if small {
            39.
        } else {
            54.
        };
        let bottom = if small { 43. } else { 56. };
        // A strip with pictures and a row with numbers.
        let (strip, row) = if small { (40., 40.) } else { (54., 48.) };
        let trim = if v.trim { 12. + strip + row } else { 0. };
        let rect = |x, y| Rect::from_center_size(pos2(x, y), Vec2::splat(d));
        let icon = |ui: &mut Ui, key: &str, x, y, hint: &str| {
            icon_button(ui, &self.icons, rect(x, y), key, hint, TEXT)
        };
        let left = bounds.left() + pad + d / 2.;
        let right = bounds.right() - pad - d / 2.;
        let mut flash = false;
        let mut message = None;
        if !self.notice.is_empty() {
            message = Some((self.notice.as_str(), RED))
        } else if let Some((s, t)) = &self.files.feedback {
            let left = Duration::from_secs(3).saturating_sub(t.elapsed());
            if !left.is_zero() {
                message = Some((s.as_str(), green()));
                ui.ctx().request_repaint_after(left);
            }
        }
        if !full {
            let y = bounds.top() + top / 2.;
            close |= icon(
                ui,
                "back",
                left,
                y,
                tr(en, "Zpět do knihovny", "Back to library"),
            );
            copy = icon(
                ui,
                "share",
                right - d - 3.,
                y,
                tr(en, "Sdílet · kopírovat soubor", "Share · copy file"),
            );
            close |= icon_button(
                ui,
                &self.icons,
                rect(right, y),
                "hide",
                tr(en, "Zavřít", "Close"),
                RED,
            );
            let name = v.path.file_name().unwrap_or_default().to_string_lossy();
            let (title, color) = message.unwrap_or((&name, TEXT));
            let x = left + d / 2. + 7.;
            let space = right - 1.5 * d - x - 9.;
            let drag = ui.interact(
                Rect::from_min_size(pos2(x, bounds.top()), vec2(space, top)),
                ui.id().with("drag-player"),
                Sense::drag(),
            );
            if drag.drag_started() {
                quant::mac::window_drag()
            }
            let g = controls::single_line(
                ui,
                title,
                controls::font(if small { 13. } else { 15. }, true),
                color,
                space,
            );
            if g.elided {
                controls::tooltip(&drag, title)
            }
            ui.painter().galley(pos2(x, y - g.size().y / 2.), g, color);
            flash = message.is_some();
        }
        let stage = bounds
            .with_min_y(bounds.top() + top)
            .with_max_y(bounds.bottom() - bottom - trim);
        let margin = if full {
            0.
        } else if small {
            20.
        } else {
            46.
        };
        let r = stage.shrink2(vec2(margin, 0.));
        close |= !full
            && ui.input(|i| {
                i.pointer.primary_clicked()
                    && i.pointer
                        .interact_pos()
                        .is_some_and(|p| stage.contains(p) && !r.contains(p))
            });
        ui.painter().rect_filled(stage, 0, Color32::BLACK);
        let y = bounds.bottom() - bottom / 2.;
        toggle |= icon(
            ui,
            if full { "exitfull" } else { "expand" },
            right,
            y,
            if full {
                tr(en, "Zpět do okna · Esc", "Exit fullscreen · Esc")
            } else {
                tr(en, "Celá obrazovka · ⌃⌘F", "Fullscreen · ⌃⌘F")
            },
        );
        if let Some(tex) = &v.image {
            let size = tex.size_vec2();
            let fit = size * (r.width() / size.x).min(r.height() / size.y);
            ui.painter().image(
                tex.id(),
                Rect::from_center_size(r.center(), fit),
                Rect::from_min_max(Pos2::ZERO, pos2(1., 1.)),
                Color32::WHITE,
            );
            close |= !full
                && ui.input(|i| {
                    i.pointer.primary_clicked()
                        && i.pointer.interact_pos().is_some_and(|p| {
                            r.contains(p) && !Rect::from_center_size(r.center(), fit).contains(p)
                        })
                });
            if !full {
                ui.painter().text(
                    pos2(left - d / 2. + 6., y),
                    Align2::LEFT_CENTER,
                    tr(en, "Náhled", "Preview"),
                    controls::font(13., false),
                    MUTED,
                );
            }
        } else {
            if v.audio {
                if let Some(tex) = self.icons.get("audio") {
                    ui.painter().image(
                        tex.id(),
                        Rect::from_center_size(r.center(), Vec2::splat(52.)),
                        Rect::from_min_max(Pos2::ZERO, pos2(1., 1.)),
                        TEXT,
                    );
                }
            }
            let audio = v.audio;
            if let Some(video) = &mut v.video
                && video.poll(audio).is_err()
            {
                self.notice = record::message(en, "playFailed");
            }
            let player = v.video.as_ref().and_then(|video| video.player.as_ref());
            let (playing, mut pos, duration, muted, volume) = match (&v.video, player) {
                (_, Some(p)) => {
                    let s = p.state();
                    (s.playing, s.position, s.duration, s.muted, s.volume)
                }
                // Still being converted.
                (Some(_), None) => (false, 0., 0., false, f32::from_bits(VOLUME.load(SeqCst))),
                (None, None) => (true, 9., 30., false, 0.8),
            };
            if v.part.end == 0. {
                v.part.end = duration
            }
            let play = icon(
                ui,
                if playing { "pause" } else { "play" },
                left,
                y,
                if playing {
                    tr(en, "Pozastavit", "Pause")
                } else {
                    tr(en, "Přehrát", "Play")
                },
            ) || (!ui.ctx().wants_keyboard_input()
                && ui.input(|i| i.key_pressed(Key::Space)));
            let mute = icon(
                ui,
                if muted { "mute" } else { "volume" },
                right - d - 3.,
                y,
                if muted {
                    tr(en, "Zapnout zvuk", "Unmute")
                } else {
                    tr(en, "Ztlumit", "Mute")
                },
            );
            // Order from the right: mute, volume, trim, then the time and seek bar.
            let show_cut = !v.audio && !full;
            let level_w = if small { 46. } else { 64. };
            let level_right = right - d - 3. - d / 2. - 4.;
            let level_left = level_right - level_w;
            let cut_x = level_left - 8. - d / 2.;
            if show_cut && icon(ui, "cut", cut_x, y, tr(en, "Střih", "Trim")) {
                v.trim = !v.trim
            }
            let w = if duration >= 3600. { 65. } else { 46. };
            let start = left + d / 2. + w + 6.;
            let end = if show_cut { cut_x - d / 2. } else { level_left - 4. } - w - 6.;
            let rail = Rect::from_min_max(pos2(start, y - 13.), pos2(end, y + 13.));
            // Volume: drag or scroll. Silence also mutes, any level unmutes.
            let level_rail = Rect::from_min_max(pos2(level_left, y - 13.), pos2(level_right, y + 13.));
            let level = ui
                .interact(level_rail, ui.id().with("volume"), Sense::click_and_drag())
                .on_hover_cursor(CursorIcon::PointingHand);
            controls::tooltip(&level, tr(en, "Hlasitost", "Volume"));
            let mut new_volume = None;
            if (level.clicked() || level.dragged())
                && let Some(p) = level.interact_pointer_pos()
            {
                new_volume = Some(((p.x - level_rail.left()) / level_rail.width()).clamp(0., 1.));
            }
            if level.hovered() {
                let scroll = ui.input(|i| i.smooth_scroll_delta.y);
                if scroll != 0. {
                    new_volume = Some((volume + scroll / 500.).clamp(0., 1.));
                }
            }
            let shown = if muted { 0. } else { new_volume.unwrap_or(volume) };
            let level_bar = Rect::from_center_size(level_rail.center(), vec2(level_w, 4.));
            ui.painter()
                .rect_filled(level_bar, 2, Color32::from_rgb(59, 59, 65));
            ui.painter().rect_filled(
                level_bar.with_max_x(level_bar.left() + level_w * shown),
                2,
                TEXT,
            );
            let over = controls::hover(ui.ctx(), level.id, level.hovered() || level.dragged());
            controls::knob(
                ui.painter(),
                pos2(level_bar.left() + level_w * shown, y),
                4.5,
                over,
            );
            let seek = ui
                .interact(rail, ui.id().with("seek"), Sense::click_and_drag())
                .on_hover_cursor(CursorIcon::PointingHand);
            let mut change = false;
            if (seek.clicked() || seek.dragged())
                && let Some(p) = seek.interact_pointer_pos()
            {
                pos = ((p.x - start) / rail.width()).clamp(0., 1.) as f64 * duration;
                change = true;
            }
            if !ui.ctx().wants_keyboard_input()
                && ui.input(|k| k.key_pressed(Key::ArrowLeft) || k.key_pressed(Key::ArrowRight))
            {
                pos = (pos
                    + if ui.input(|k| k.key_pressed(Key::ArrowRight)) {
                        5.
                    } else {
                        -5.
                    })
                .clamp(0., duration);
                change = true;
            }
            if v.trim {
                if let Some(video) = v.video.as_ref().filter(|video| video.player.is_some()) {
                    v.part.load(&video.source, ui.ctx());
                }
                let area = Rect::from_min_size(
                    pos2(bounds.left() + pad, stage.bottom() + 12.),
                    vec2(bounds.width() - 2. * pad, strip),
                );
                if let Some(t) = v.part.timeline(ui, en, area, duration, pos) {
                    pos = t;
                    change = true;
                }
            }
            // While trimming only the part to keep is played.
            let (from, to) = if v.trim { (v.part.start, v.part.end) } else { (0., duration) };
            if let Some(p) = player {
                if play && !playing && (pos >= to - 0.03 || pos < from - 0.03) {
                    pos = from;
                    change = true
                }
                if v.trim && playing && !play && pos >= to {
                    p.play(false);
                }
                if change && duration > 0. {
                    p.seek(pos);
                }
                if play {
                    p.play(!playing);
                }
                if mute {
                    p.volume(volume, !muted);
                }
                if let Some(v) = new_volume {
                    VOLUME.store(v.max(0.05).to_bits(), SeqCst);
                    p.volume(v, v <= 0.001);
                }
            }
            if !v.audio
                && let Some(video) = &mut v.video
            {
                video.paint(ui, r, pos, full || !small);
            }
            let time = |t: f64| {
                let s = t as u64;
                if duration >= 3600. {
                    format!("{}:{:02}:{:02}", s / 3600, s / 60 % 60, s % 60)
                } else {
                    format!("{:02}:{:02}", s / 60, s % 60)
                }
            };
            for (x, t, c) in [
                (start - w / 2. - 3., pos, TEXT),
                (end + w / 2. + 3., duration, MUTED),
            ] {
                ui.painter().text(
                    pos2(x, y),
                    Align2::CENTER_CENTER,
                    time(t),
                    controls::font(if small { 12. } else { 13. }, false),
                    c,
                );
            }
            let bar = Rect::from_center_size(rail.center(), vec2(rail.width(), 4.));
            let x = start + rail.width() * (pos / duration.max(0.01)).clamp(0., 1.) as f32;
            ui.painter()
                .rect_filled(bar, 2, Color32::from_rgb(59, 59, 65));
            ui.painter().rect_filled(bar.with_max_x(x), 2, TEXT);
            let over = controls::hover(ui.ctx(), seek.id, seek.hovered() || seek.dragged());
            controls::knob(ui.painter(), pos2(x, y), 5., over);
            if playing || change || play || duration == 0. || mute || new_volume.is_some() {
                ui.ctx()
                    .request_repaint_after(Duration::from_millis(if full || !small {
                        25
                    } else {
                        95
                    }));
            }
            if trim > 0. {
                let area = Rect::from_min_size(
                    pos2(bounds.left() + pad, stage.bottom() + trim - row),
                    vec2(bounds.width() - 2. * pad, row),
                );
                ui.scope_builder(
                    UiBuilder::new()
                        .max_rect(area)
                        .layout(Layout::left_to_right(Align::Center)),
                    |ui| {
                        ui.spacing_mut().item_spacing.x = 7.;
                        ui.colored_label(MUTED, tr(en, "Od", "From"));
                        ui.add(
                            DragValue::new(&mut v.part.start)
                                .range(0.0..=duration)
                                .fixed_decimals(1)
                                .speed(0.1)
                                .suffix(" s"),
                        );
                        ui.colored_label(MUTED, tr(en, "Do", "To"));
                        ui.add(
                            DragValue::new(&mut v.part.end)
                                .range(0.0..=duration)
                                .fixed_decimals(1)
                                .speed(0.1)
                                .suffix(" s"),
                        );
                        cut = ui
                            .add_enabled(
                                !self.busy && v.part.end > v.part.start,
                                Button::new(tr(en, "Uložit výřez", "Save trim")),
                            )
                            .clicked();
                    },
                );
            }
        }
        if toggle {
            v.fullscreen = !full;
            ui.ctx().request_repaint();
            v.trim = false;
            ui.ctx()
                .send_viewport_cmd(ViewportCommand::Fullscreen(v.fullscreen));
        }
        let file = v.path.clone();
        let (start, end) = (v.part.start, v.part.end);
        if copy {
            self.copy_media(std::slice::from_ref(&file))
        }
        if cut || close {
            self.close_preview();
            if flash {
                self.notice.clear();
                self.files.feedback = None;
            }
            if cut {
                self.work(move |_| match engine::trim(&file, start, end) {
                    Ok(p) => (vec![p], String::new()),
                    Err(e) => (vec![], e),
                })
            }
        }
    }
}

#[test]
fn a_full_thumbnail_cache_drops_only_the_oldest() {
    let ctx = Context::default();
    let mut files = FileUI::default();
    let entry = |i: usize| engine::Entry {
        path: format!("{i}.mp4").into(),
        name: String::new(),
        kind: "video",
        size: 0,
        modified: 0,
    };
    let key = |i: usize| (entry(i).path, 0, 0);
    let add = |files: &mut FileUI, i: usize| {
        let _ = ctx.run(Default::default(), |ctx| {
            // The first row stays on the screen the whole time.
            files.thumb(ctx, &entry(0), false);
            let (tx, rx) = mpsc::channel();
            tx.send((key(i), Some(ColorImage::new([1, 1], Color32::RED)))).unwrap();
            files.loading = Some(rx);
            files.receive_thumbnail(ctx);
        });
    };
    for i in 0..THUMBS + 10 {
        add(&mut files, i);
    }
    assert_eq!(files.thumbs.len(), THUMBS);
    assert!(files.thumbs.contains_key(&key(0)));
    for i in 1..=10 {
        assert!(!files.thumbs.contains_key(&key(i)), "{i}");
    }
    assert!((11..THUMBS + 10).all(|i| files.thumbs.contains_key(&key(i))));
}
#[cfg(test)]
pub(crate) fn check_clip_frame(path: &Path) {
    frames::check_clip(path);
}
