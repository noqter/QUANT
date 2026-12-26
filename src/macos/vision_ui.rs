#[path = "../reader.rs"]
mod reader;
#[path = "../region.rs"]
mod region;
#[path = "../translator.rs"]
mod translator;

fn screen_permission(en: bool) -> &'static str {
    tr(
        en,
        "Povol QUANT v Nastavení systému → Soukromí a zabezpečení → Nahrávání obrazovky a zvuku systému.",
        "Allow QUANT in System Settings → Privacy & Security → Screen & System Audio Recording.",
    )
}

impl Still {
    fn new(ctx: &Context, img: image::RgbImage, screen: RECT) -> Self {
        let tex = ctx.load_texture(
            "area",
            ColorImage::from_rgb([img.width() as _, img.height() as _], &img),
            TextureOptions::LINEAR,
        );
        Self {
            img,
            tex,
            screen,
            uv: Rect::from_min_max(Pos2::ZERO, pos2(1., 1.)),
            view: Default::default(),
        }
    }
}
#[derive(Default)]
pub struct Panel {
    display: String,
    editing: Option<Rect>,
    still: Option<Still>,
    file: Option<Still>,
    delay: bool,
    due: Option<Instant>,
    shot: Option<(std::sync::mpsc::Receiver<Result<image::RgbImage>>, RECT)>,
    mode: usize,
    agreed: bool,
    hide_caption: bool,
    pair: translator::Languages,
    detected: String,
    last_reply: Option<translator::Languages>,
    writer: translator::Writer,
    job: Option<reader::Reader>,
    message: String,
    failed: bool,
    source: String,
    result: String,
    preview: Option<TextureHandle>,
}
fn load_file(path: &Path) -> Result<image::RgbImage> {
    let mut reader = image::ImageReader::open(path)
        .map_err(err)?
        .with_guessed_format()
        .map_err(err)?;
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(16384);
    limits.max_image_height = Some(16384);
    limits.max_alloc = Some(160 << 20);
    reader.limits(limits);
    let img = reader.decode().map_err(err)?;
    Ok(if img.width().max(img.height()) > 4096 {
        img.thumbnail(4096, 4096)
    } else {
        img
    }
    .to_rgb8())
}
fn from_clipboard() -> Option<image::RgbImage> {
    let data = arboard::Clipboard::new().ok()?.get_image().ok()?;
    if data.width == 0 || data.height == 0 || data.bytes.len() > 160 << 20 {
        return None;
    }
    let rgba = image::RgbaImage::from_raw(
        data.width as u32,
        data.height as u32,
        data.bytes.into_owned(),
    )?;
    let img = image::DynamicImage::ImageRgba8(rgba);
    Some(
        if img.width().max(img.height()) > 4096 {
            img.thumbnail(4096, 4096)
        } else {
            img
        }
        .to_rgb8(),
    )
}
fn scaled_preview(ui: &mut Ui, tex: &TextureHandle) {
    let size = tex.size_vec2();
    let s = (ui.available_width() / size.x)
        .min(if controls::compact(ui) { 70. } else { 190. } / size.y);
    ui.image((tex.id(), size * s));
}
impl Panel {
    pub fn pause(&mut self) {
        self.job = None;
        self.writer.cancel();
        self.due = None;
        self.shot = None;
    }
    fn clear(&mut self) {
        self.detected.clear();
        self.source.clear();
        self.result.clear();
        self.message.clear();
        self.preview = None;
        self.failed = false
    }
    fn live(&self) -> bool {
        self.job.as_ref().is_some_and(|job| job.live)
    }
    fn receive(&mut self, ctx: &Context, en: bool, translate: bool) {
        let t = |a, b| tr(en, a, b);
        let Some(job) = self.job.as_ref() else { return };
        let Some(result) = job.poll() else { return };
        let live = job.live;
        if !live || result.is_err() {
            self.job = None
        }
        match result {
            Err(e) => {
                self.failed = true;
                self.message = e;
                self.result.clear();
            }
            Ok(data) => {
                if live {
                    if let Some(texture) = &mut self.preview {
                        texture.set(data.frame, TextureOptions::LINEAR)
                    } else {
                        self.preview =
                            Some(ctx.load_texture("live-frame", data.frame, TextureOptions::LINEAR))
                    }
                }
                if !data.detected.is_empty() {
                    self.detected = data.detected;
                }
                self.source = data.source;
                self.result = data.result;
                self.failed = false;
                let label = if self.source.is_empty() {
                    t("Bez textu", "No text detected")
                } else if data.shortened {
                    t("Posledních 1 200 znaků", "Last 1,200 characters")
                } else if translate {
                    t("Překlad", "Translation")
                } else if data.copied {
                    t("Zkopírováno", "Copied")
                } else {
                    t("Schránka je obsazená", "Clipboard busy")
                };
                self.message = if live {
                    format!("{}  ·  #{}  ·  {label}", t("Živě", "Live"), data.count)
                } else {
                    label.into()
                };
            }
        }
    }
    pub fn ui(&mut self, ui: &mut Ui, en: bool, folder: &Path, translate: bool) {
        let t = |cs, en_| tr(en, cs, en_);
        let ctx = ui.ctx().clone();
        let width = ui.available_width();
        let row = |ui: &mut Ui| ui.allocate_space(vec2(width, 32.)).1;
        self.receive(&ctx, en, translate);
        if translate {
            let mut mode = self.mode;
            if controls::tabs(
                ui,
                "translate-mode",
                &mut mode,
                &[
                    t("Obrazovka", "Screen"),
                    t("Odpověď", "Reply"),
                    t("Snímek", "Image"),
                ],
            ) {
                if mode == 1 {
                    let reply = self.pair.reply(&self.detected);
                    if self.last_reply.as_ref() != Some(&reply) {
                        self.writer.set_reply(reply.clone());
                        self.last_reply = Some(reply);
                    }
                }
                if mode == 2 || self.mode == 2 {
                    self.job = None;
                    self.clear();
                }
                self.mode = mode;
                self.due = None;
                self.shot = None;
            }
        }
        let file_mode = self.mode == 2;
        if self.live() {
            let r = row(ui);
            let stop = r.with_min_x(r.right() - 72.);
            if controls::choice(ui, stop, t("Zastavit", "Stop"), false).clicked() {
                self.job = None;
                self.message = t("Zastaveno", "Stopped").into();
                return;
            }
            let info = controls::single_line(
                ui,
                if self.message.is_empty() {
                    "Live …"
                } else {
                    &self.message
                },
                controls::font(13., true),
                green(),
                stop.left() - r.left() - 5.,
            );
            ui.painter()
                .galley(r.left_center() - vec2(0., info.size().y * 0.5), info, green());
        }
        let selected = if file_mode {
            self.file.is_some()
        } else {
            self.still.is_some()
        };
        if translate
            && (!self.agreed
                || (!self.live() && self.job.is_none() && (!selected || self.mode == 1)))
        {
            if controls::checkbox(
                ui,
                &mut self.agreed,
                t(
                    "Povolit překlad textu přes Google",
                    "Allow Google to translate text",
                ),
            )
            .changed()
                && !self.agreed
            {
                self.pause();
                self.clear();
            }
            if !self.agreed {
                ui.colored_label(
                    MUTED,
                    t(
                        "Snímek zůstane na Macu. Při živém překladu se odesílá jen změněný text.",
                        "Images stay on your Mac. Live sends text changes automatically.",
                    ),
                );
            }
        }
        if translate && self.mode == 1 {
            self.writer.ui(ui, en, self.agreed);
            if self.live() && !self.result.is_empty() {
                ui.separator();
                ui.add(Label::new(&self.result).wrap());
            }
            return;
        }
        if !self.live() {
            if translate {
                let old = self.pair.clone();
                self.pair.ui(ui, en, "translator");
                if old != self.pair {
                    self.clear();
                    self.job = None;
                }
            }
            if file_mode && self.job.is_none() {
                let dropped = ui.input(|i| i.raw.dropped_files.iter().find_map(|f| f.path.clone()));
                let clicked = if self.file.is_none() {
                    let r = ui.allocate_space(vec2(width, 58.)).1;
                    controls::choice(
                        ui,
                        r,
                        t("Vyber nebo přetáhni snímek", "Choose or drop a screenshot"),
                        false,
                    )
                    .clicked()
                } else {
                    false
                };
                if self.file.is_none() {
                    let r = row(ui);
                    if controls::choice(
                        ui,
                        r,
                        t(
                            "Vložit snímek ze schránky",
                            "Paste screenshot from clipboard",
                        ),
                        false,
                    )
                    .clicked()
                    {
                        self.clear();
                        if let Some(img) = from_clipboard() {
                            self.file = Some(Still::new(&ctx, img, RECT::default()));
                        } else {
                            self.message = t(
                                "Ve schránce není použitelný obrázek.",
                                "No usable image in the clipboard.",
                            )
                            .into();
                            self.failed = true;
                        }
                    }
                }
                if let Some(path) = dropped.or_else(|| {
                    if clicked {
                        rfd::FileDialog::new()
                            .add_filter("Image", &["jpg", "jpeg", "png", "bmp", "webp", "gif"])
                            .pick_file()
                    } else {
                        None
                    }
                }) {
                    self.clear();
                    self.file = None;
                    match load_file(&path) {
                        Ok(img) => self.file = Some(Still::new(&ctx, img, RECT::default())),
                        Err(e) => {
                            self.failed = true;
                            self.message = e
                        }
                    }
                }
            }
            if !file_mode && self.still.is_none() {
                if self.display.is_empty() {
                    self.display = "0".into()
                }
                let r = row(ui);
                controls::combo(ui, r, "screen", "", &mut self.display, &screens(en));
                controls::checkbox(
                    ui,
                    &mut self.delay,
                    t(
                        "Odpočet 3 s pro přepnutí okna",
                        "3 second delay to switch windows",
                    ),
                );
                if let Some(due) = self.due {
                    ctx.request_repaint_after(Duration::from_millis(60));
                    if ui.button(t("Zrušit", "Cancel")).clicked() {
                        self.due = None
                    } else if Instant::now() >= due {
                        self.due = None;
                        ctx.request_repaint();
                        if let Some(&screen) =
                            monitors().get(self.display.parse::<usize>().unwrap_or(0))
                        {
                            let (tx, rx) = std::sync::mpsc::channel();
                            std::thread::spawn(move || tx.send(grab(screen, 4096)));
                            self.shot = Some((rx, screen));
                        }
                    }
                } else if let Some((rx, screen)) = &self.shot {
                    ctx.request_repaint_after(Duration::from_millis(30));
                    let screen = *screen;
                    match rx.try_recv() {
                        Ok(Ok(img)) => {
                            self.shot = None;
                            self.still = Some(Still::new(&ctx, img, screen));
                            self.clear();
                        }
                        Ok(Err(e)) => {
                            self.shot = None;
                            self.failed = true;
                            self.message = e;
                        }
                        Err(std::sync::mpsc::TryRecvError::Empty) => {}
                        Err(_) => self.shot = None,
                    }
                } else {
                    let r = row(ui);
                    if controls::button(ui, r, t("Vyfotit obrazovku", "Capture screen"), true, true)
                        .clicked()
                    {
                        if quant::mac::allowed(quant::mac::Permission::Screen, true) {
                            self.due = Some(
                                Instant::now()
                                    + Duration::from_secs(if self.delay { 3 } else { 0 }),
                            );
                        } else {
                            self.failed = true;
                            self.message = screen_permission(en).into();
                        }
                        ctx.request_repaint();
                    }
                }
                ui.colored_label(
                    MUTED,
                    t(
                        "Tažením označ text. Živý překlad poběží i po minimalizaci.",
                        "Drag over text in the preview. Live follows the area even when minimized.",
                    ),
                );
            }
            let still = if file_mode {
                &mut self.file
            } else {
                &mut self.still
            };
            if let Some(still) = still {
                let old = still.uv;
                let height = ctx.screen_rect().height()
                    * if controls::compact(ui) {
                        if translate { 0.33 } else { 0.42 }
                    } else {
                        0.46
                    };
                if still.select(ui, en, height, false) {
                    self.job = None;
                    self.editing = Some(still.uv);
                    ctx.request_repaint();
                    return;
                }
                if old != still.uv {
                    self.job = None;
                    self.detected.clear();
                    self.source.clear();
                    self.result.clear();
                    self.message.clear();
                }
                let r = row(ui);
                let third = (width + 5.) / 3.;
                let part = |i: f32, n: f32| {
                    Rect::from_min_size(r.min + vec2(third * i, 0.), vec2(third * n - 5., 32.))
                };
                if controls::choice(ui, part(0., 1.), t("Nový", "New"), false).clicked() {
                    self.job = None;
                    self.clear();
                    if file_mode {
                        self.file = None
                    } else {
                        self.still = None
                    };
                    return;
                }
                let allowed = (!translate || self.agreed) && self.job.is_none();
                let (single, live) = ui
                    .add_enabled_ui(allowed, |ui| {
                        let live = !file_mode
                            && controls::choice(ui, part(1., 1.), t("Živě", "Live"), false)
                                .clicked();
                        let single = controls::button(
                            ui,
                            if file_mode {
                                part(1., 2.)
                            } else {
                                part(2., 1.)
                            },
                            if self.job.is_some() {
                                "…"
                            } else if translate {
                                t("Přeložit", "Translate")
                            } else {
                                "OCR"
                            },
                            true,
                            true,
                        )
                        .clicked();
                        (single, live)
                    })
                    .inner;
                if allowed && (live || single) {
                    self.job = Some(reader::Reader::start(
                        ctx.clone(),
                        still,
                        live,
                        translate.then(|| self.pair.clone()),
                        en,
                        !self.hide_caption,
                    ));
                    self.clear();
                    ctx.request_repaint();
                    return;
                }
                if translate && !file_mode {
                    let mut visible = !self.hide_caption;
                    if controls::checkbox(
                        ui,
                        &mut visible,
                        t(
                            "Zobrazovat titulky nad hrou",
                            "Show subtitles over the game",
                        ),
                    )
                    .changed()
                    {
                        self.hide_caption = !visible
                    }
                } else if !translate
                    && ui
                        .button(t("Uložit výřez PNG", "Save crop as PNG"))
                        .clicked()
                {
                    let folder = folder.join("Images");
                    let target = folder.join(format!(
                        "QUANT OCR {}.png",
                        chrono::Local::now().format("%Y-%m-%d %H-%M-%S-%f")
                    ));
                    self.message = match fs::create_dir_all(&folder)
                        .map_err(err)
                        .and_then(|_| still.crop().save(&target).map_err(err))
                    {
                        Ok(_) => t("Uloženo do knihovny", "Saved to library").into(),
                        Err(e) => e,
                    };
                }
                if self.source.is_empty() {
                    ui.colored_label(
                        MUTED,
                        t(
                            "Kolečkem přibliž, pravým tlačítkem posuň náhled. Tažením za rohy uprav výběr.",
                            "Scroll to zoom, right-drag to pan. Drag the corners to resize.",
                        ),
                    );
                }
            }
        } else if let Some(tex) = &self.preview {
            scaled_preview(ui, tex)
        }
        if !self.live() && !self.message.is_empty() {
            ui.colored_label(if self.failed { RED } else { green() }, &self.message);
        }
        let output = if translate {
            &self.result
        } else {
            &self.source
        };
        if !output.is_empty() {
            let r = row(ui);
            if controls::choice(ui, r, t("Kopírovat výsledek", "Copy result"), false).clicked() {
                ctx.copy_text(output.clone())
            }
            ui.add(Label::new(output).wrap().selectable(true));
        }
        if translate && !self.source.is_empty() {
            ui.collapsing(t("Původní text", "Original text"), |ui| {
                ui.add(Label::new(&self.source).wrap().selectable(true));
            });
        }
        if self.live() {
            ctx.request_repaint_after(Duration::from_millis(300));
        }
    }
}

#[cfg(test)]
impl Panel {
    pub fn demo(&mut self, ctx: &Context, name: &str) {
        *self = Default::default();
        if matches!(name, "area" | "region" | "reply" | "shot") {
            self.agreed = true;
            self.mode = match name {
                "shot" => 2,
                "reply" => 1,
                _ => 0,
            };
            if matches!(name, "area" | "region") {
                let Some(path) = std::env::var_os("QUANT_OCR_FIXTURE") else {
                    return;
                };
                let mut img = image::RgbImage::new(900, 510);
                image::imageops::overlay(&mut img, &image::open(path).unwrap().to_rgb8(), 70, 240);
                let mut still = Still::new(ctx, img, RECT::default());
                still.uv = Rect::from_min_max(pos2(0.06, 0.44), pos2(0.88, 0.76));
                if name == "region" {
                    self.editing = Some(still.uv);
                }
                self.still = Some(still);
            }
        }
    }
}
