use super::capture::Options;
use quant::mac::audio;
use std::{
    collections::VecDeque,
    io::Write,
    thread,
    time::{Duration, Instant},
};

type Res<T> = Result<T, Box<dyn std::error::Error>>;

/// (id, name, is a microphone), outputs first.
pub fn devices() -> Vec<(String, String, bool)> {
    let all = audio::devices();
    let list = |mic: bool| {
        let mut found: Vec<_> = all.iter().filter(|d| if mic { d.input } else { d.output }).collect();
        // Tools take the first one when nothing is chosen, and macOS often lists an iPhone first.
        found.sort_by_key(|d| !(if mic { d.default_input } else { d.default_output }));
        found.into_iter().map(move |d| (d.uid.clone(), d.name.clone(), mic))
    };
    list(false).chain(list(true)).collect()
}

// The quietest nonzero f32 sample is already above full scale after
// 920 dB. Bound the exponent, preserving silence even at huge settings.
#[derive(Clone, Copy)]
pub struct MicGain(f64);
impl MicGain {
    pub fn new(db: f32) -> Self {
        let db = if db.is_finite() {
            db.clamp(0., 920.)
        } else {
            0.
        };
        Self(10_f64.powf(f64::from(db) / 20.))
    }
    pub fn sample(self, x: f32) -> f32 {
        if !x.is_finite() {
            return 0.;
        }
        if self.0 == 1. {
            return x;
        }
        let y = f64::from(x) * self.0;
        // A soft knee limits the boosted mic before adding any system sound
        // or scaling by the independent listening volume.
        let excess = y.abs() - 0.75;
        if excess <= 0. {
            return y as f32;
        }
        (y.signum() * (1. - 0.25 / (1. + 4. * excess))) as f32
    }
}
struct Input {
    boost: MicGain,
    stream: audio::Stream,
    samples: VecDeque<f32>,
    gain: f32,
}
impl Input {
    /// "" is the default device. Without `mic` it records what plays on an output.
    fn open(id: &str, mic: bool, volume: u16) -> Res<Self> {
        let stream = if mic { audio::Stream::microphone(id)? } else { audio::Stream::system(id)? };
        Ok(Self {
            boost: MicGain::new(0.),
            stream,
            gain: volume as f32 / 100.,
            samples: VecDeque::with_capacity(12000),
        })
    }
    fn poll(&mut self) -> Res<()> {
        self.stream.read(&mut self.samples)?;
        let excess = self.samples.len().saturating_sub(9600);
        self.samples.drain(..excess);
        Ok(())
    }
}

fn mix_into(dst: &mut [f32], samples: &mut VecDeque<f32>, gain: f32, boost: MicGain) {
    for value in dst {
        let Some(sample) = samples.pop_front() else {
            break;
        };
        *value += boost.sample(sample) * gain;
    }
}
/// Pause between attempts to open a device that is gone.
const RETRY: Duration = Duration::from_secs(2);
/// One input that may disappear at any time, for example an unplugged microphone.
struct Source<T> {
    input: Option<T>,
    retry: Option<Instant>,
    told: bool,
}
impl<T> Default for Source<T> {
    fn default() -> Self {
        Self { input: None, retry: None, told: false }
    }
}
impl<T> Source<T> {
    /// Opens the device when needed and reads from it. True when it is lost and nobody was told.
    fn step(
        &mut self,
        now: Instant,
        open: impl FnOnce() -> Res<T>,
        poll: impl FnOnce(&mut T) -> Res<()>,
    ) -> bool {
        if self.input.is_none() {
            if self.retry.is_some_and(|at| now < at) {
                return false;
            }
            self.input = open().ok();
        }
        if self.input.as_mut().is_some_and(|i| poll(i).is_ok()) {
            self.retry = None;
            self.told = false;
            return false;
        }
        self.input = None;
        self.retry = Some(now + RETRY);
        !self.told
    }
}
// Drive both endpoints from the same clock, including when a silent loopback device sends no packets.
pub fn stream(
    mut pipe: impl Write,
    cfg: &Options,
    alive: &std::sync::atomic::AtomicBool,
    levels: impl Fn() -> (bool, u16, bool, u16),
    mic_extra: impl Fn(&str) -> f32,
    // Called when a device stops working, until it answers that the user was told. True for the microphone.
    lost: impl Fn(bool) -> bool,
) -> Res<()> {
    let mut inputs: [Source<Input>; 2] = Default::default();
    let start = Instant::now();
    let mut count = 0u64;
    let mut out = [0u8; 7680];
    while alive.load(std::sync::atomic::Ordering::Relaxed) {
        let (system, output, mic, voice) = levels();
        for (index, on, gain, device, is_mic) in [
            (0, system, output, &cfg.output_device, false),
            (1, mic, voice, &cfg.mic_device, true),
        ] {
            if !on {
                inputs[index] = Source::default();
                continue;
            }
            // Without the device its part stays silent. The clock below keeps going.
            if inputs[index].step(
                Instant::now(),
                || Input::open(device, is_mic, gain),
                |input| {
                    input.gain = gain as f32 / 100.;
                    if is_mic {
                        input.boost = MicGain::new(mic_extra(&input.stream.uid));
                    }
                    input.poll()
                },
            ) {
                inputs[index].told = lost(is_mic);
            }
        }
        let ticks = start.elapsed().as_millis() as u64 / 20;
        while count < ticks {
            let mut mixed = [0f32; 1920];
            for i in inputs.iter_mut().filter_map(|s| s.input.as_mut()) {
                mix_into(&mut mixed, &mut i.samples, i.gain, i.boost);
            }
            for (dst, s) in out.chunks_exact_mut(4).zip(mixed) {
                dst.copy_from_slice(&s.clamp(-1., 1.).to_le_bytes())
            }
            // FFmpeg may close stdin first when the display changes. Let the supervisor read its diagnostic.
            if let Err(e) = pipe.write_all(&out) {
                if e.kind() == std::io::ErrorKind::BrokenPipe {
                    return Ok(());
                }
                return Err(e.into());
            }
            count += 1;
        }
        thread::sleep(
            (start + Duration::from_millis((count + 1) * 20))
                .saturating_duration_since(Instant::now()),
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    #[test]
    fn mixes_voice_with_system_and_mutes_independently() {
        let mut frame = [0.; 4];
        super::mix_into(
            &mut frame,
            &mut [0.5, -0.5, 0.2, 0.2].into(),
            0.5,
            super::MicGain::new(0.),
        );
        super::mix_into(
            &mut frame,
            &mut [0.25, 0.25].into(),
            1.,
            super::MicGain::new(0.),
        );
        super::mix_into(
            &mut frame,
            &mut [1., 1., 1., 1.].into(),
            0.,
            super::MicGain::new(0.),
        );
        assert_eq!(frame, [0.5, 0., 0.1, 0.1]);
    }
    #[test]
    fn a_lost_device_is_reported_once_and_opened_again() {
        use super::{RETRY, Source};
        use std::time::Instant;
        let mut s = Source::default();
        let now = Instant::now();
        assert!(!s.step(now, || Ok(1), |_| Ok(())));
        // Unplugged while recording.
        assert!(s.step(now, || Ok(1), |_| Err("gone".into())));
        assert!(s.input.is_none());
        // Not told yet, because macOS was still asking: the next failure reports it again.
        let now = now + RETRY;
        assert!(s.step(now, || Err("still gone".into()), |_| Ok(())));
        s.told = true;
        // No new attempt before the pause ends, and no second report.
        assert!(!s.step(now, || panic!("too early"), |_| Ok(())));
        let now = now + RETRY;
        assert!(!s.step(now, || Err("still gone".into()), |_| Ok(())));
        let now = now + RETRY;
        assert!(!s.step(now, || Ok(2), |_| Ok(())));
        assert_eq!(s.input, Some(2));
        assert!(s.step(now, || Ok(2), |_| Err("gone again".into())));
    }
    #[test]
    fn the_default_device_comes_first() {
        for mic in [false, true] {
            if let Ok(uid) = super::audio::resolve("", mic) {
                assert_eq!(super::devices().iter().find(|d| d.2 == mic).unwrap().0, uid);
            }
        }
    }
    /// Stops the stream after 200 ms of sound.
    struct Pipe<'a>(Vec<u8>, &'a std::sync::atomic::AtomicBool);
    impl std::io::Write for Pipe<'_> {
        fn write(&mut self, b: &[u8]) -> std::io::Result<usize> {
            self.0.extend(b);
            let more = self.0.len() < 7680 * 10;
            self.1.store(more, std::sync::atomic::Ordering::Relaxed);
            Ok(b.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    #[test]
    fn a_missing_microphone_leaves_silence() {
        let cfg = super::Options {
            mic_device: "not a device".into(),
            ..Default::default()
        };
        let alive = std::sync::atomic::AtomicBool::new(true);
        let mut pipe = Pipe(vec![], &alive);
        let lost = std::cell::RefCell::new(vec![]);
        let levels = || (false, 100, true, 100);
        super::stream(&mut pipe, &cfg, &alive, levels, |_| 0., |mic| {
            lost.borrow_mut().push(mic);
            true
        }).unwrap();
        assert!(pipe.0.len() >= 7680 * 10 && pipe.0.iter().all(|b| *b == 0));
        assert_eq!(*lost.borrow(), [true]);
    }
    #[test]
    #[ignore = "requires an output device and System Audio Recording"]
    fn open_loopback_without_reading() {
        let _device = super::Input::open("", false, 100).unwrap();
    }
}

// Stereo PCM16 blocks for a paired phone, independent of the recorder.
pub fn speaker(alive: &std::sync::atomic::AtomicBool, mut send: impl FnMut(&[u8])) -> Res<()> {
    let mut device = Input::open("", false, 100)?;
    let mut bytes = Vec::with_capacity(1920);
    while alive.load(std::sync::atomic::Ordering::SeqCst) {
        device.poll()?;
        while device.samples.len() >= 960 {
            bytes.clear();
            for sample in device.samples.drain(..960) {
                bytes.extend(((sample.clamp(-1., 1.) * 32767.) as i16).to_le_bytes());
            }
            send(&bytes);
        }
        thread::sleep(Duration::from_millis(4));
    }
    Ok(())
}

// Interleaved stereo f32 at 48 kHz from one microphone until `alive` turns false.
pub fn microphone(
    id: &str,
    alive: &std::sync::atomic::AtomicBool,
    mut each: impl FnMut(&mut VecDeque<f32>),
) -> Res<()> {
    let mut device = Input::open(id, true, 100)?;
    while alive.load(std::sync::atomic::Ordering::Relaxed) {
        device.poll()?;
        each(&mut device.samples);
        thread::sleep(Duration::from_millis(10));
    }
    Ok(())
}
