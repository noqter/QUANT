//! Render decoded frames in the same surface as the timeline. AVPlayer owns
//! the playback clock and audio. No video window is put above the canvas.
use super::*;
use quant::mac::player::Reader;

pub(super) struct Frames {
    request: Option<mpsc::Sender<f64>>,
    output: mpsc::Receiver<Result<ColorImage>>,
    worker: Option<std::thread::JoinHandle<()>>,
    texture: Option<TextureHandle>,
    last: f64,
    failed: bool,
}
impl Drop for Frames {
    fn drop(&mut self) {
        self.request.take();
        self.output = mpsc::channel().1;
        if let Some(t) = self.worker.take() {
            let _ = t.join();
        }
    }
}
impl Frames {
    pub(super) fn start(path: PathBuf, ctx: Context) -> Self {
        let (request, input) = mpsc::channel::<f64>();
        let (tx, output) = mpsc::sync_channel(1);
        let worker = std::thread::spawn(move || {
            let run = || -> Result<()> {
                let mut reader = Reader::open(&path)?;
                while let Ok(mut at) = input.recv() {
                    while let Ok(newest) = input.try_recv() {
                        at = newest;
                    }
                    if let Some((w, h, rgba)) = reader.read(at)?
                        && tx.send(Ok(ColorImage::from_rgba_premultiplied([w, h], &rgba))).is_ok()
                    {
                        ctx.request_repaint();
                    }
                }
                Ok(())
            };
            if let Err(e) = run() {
                let _ = tx.send(Err(e));
                ctx.request_repaint();
            }
        });
        Self {
            request: Some(request),
            output,
            worker: Some(worker),
            texture: None,
            last: -1.,
            failed: false,
        }
    }
    pub(super) fn paint(&mut self, ui: &mut Ui, r: Rect, seconds: f64) -> bool {
        if self.last != seconds {
            self.last = seconds;
            let _ = self.request.as_ref().unwrap().send(seconds);
        }
        match self.output.try_recv() {
            Ok(Ok(img)) => {
                if let Some(tex) = &mut self.texture {
                    tex.set(img, TextureOptions::LINEAR)
                } else {
                    self.texture =
                        Some(ui.ctx().load_texture("movie", img, TextureOptions::LINEAR));
                }
            }
            Ok(Err(_)) | Err(mpsc::TryRecvError::Disconnected) => self.failed = true,
            _ => {}
        }
        if self.failed {
            return false;
        }
        if let Some(tex) = &self.texture {
            let d = tex.size_vec2();
            let size = d * (r.width() / d.x).min(r.height() / d.y);
            ui.painter().image(
                tex.id(),
                Rect::from_center_size(r.center(), size),
                Rect::from_min_max(Pos2::ZERO, pos2(1., 1.)),
                Color32::WHITE,
            );
        } else {
            controls::place(
                ui,
                Rect::from_center_size(r.center(), Vec2::splat(22.)),
                Spinner::new(),
            );
        }
        true
    }
}

#[cfg(test)]
pub(super) fn check_clip(path: &Path) {
    let mut reader = Reader::open(path).unwrap();
    let (w, h, first) = reader.read(0.).unwrap().unwrap();
    assert_eq!([w, h], [640, 360]);
    let (_, _, second) = reader.read(2.4).unwrap().unwrap();
    assert!(first[1] > 70 && second[1] > 70);
    assert_ne!(first[..4], second[..4]);
}
