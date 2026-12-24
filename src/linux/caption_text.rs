//! Paints one caption: up to three centred lines of white text on a dark
//! rounded box. Handles right-to-left text, colour emoji and scripts the main
//! font lacks.
use super::Picture;
use cosmic_text::{
    Align, Attrs, AttrsList, Buffer, BufferLine, Family, FontSystem, LineEnding, Metrics, Shaping,
    SwashCache, SwashContent, Weight, fontdb,
};
use std::panic::{AssertUnwindSafe, catch_unwind};

const LINES: usize = 3;
const LINE_HEIGHT: f64 = 1.35;
const PAD_X: f64 = 0.7;
const PAD_Y: f64 = 0.4;
const RADIUS: f64 = 0.5;
/// Blue, green, red, alpha, not yet premultiplied.
const BOX: [u32; 4] = [25, 21, 16, 232];
/// Sizes in pixels past these are mistakes, not captions.
const MAX_LETTER: f64 = 512.0;
const MAX_WIDTH: f64 = 16384.0;

/// The rest of the app asks for the first three in this order, the others are
/// what desktops without them come with.
const SANS: &[&str] = &[
    "Inter",
    "Noto Sans",
    "DejaVu Sans",
    "Adwaita Sans",
    "Cantarell",
    "Ubuntu Sans",
    "Ubuntu",
    "Open Sans",
    "Roboto",
    "Liberation Sans",
    "FreeSans",
];

const RTL_MARK: char = '\u{200F}';
const LTR_MARK: char = '\u{200E}';
/// The word joiner keeps the ellipsis on the line of the word it belongs to.
const ELLIPSIS: &str = "…\u{2060}";

/// Tallest box paint() can return, in units, for that letter size.
pub fn tallest(size: f64) -> f64 {
    size * (LINES as f64 * LINE_HEIGHT + 2.0 * PAD_Y)
}

pub struct Painter {
    fonts: FontSystem,
    glyphs: SwashCache,
    /// The family for plain text.
    main: String,
    /// Families in order of preference.
    families: Vec<String>,
    /// For every character the first family that has it, counted from 1.
    best: Vec<u16>,
    emoji: Option<String>,
    chinese: Option<String>,
    japanese: Option<String>,
}

/// One line of the source text and the mark that sets its base direction.
struct Paragraph {
    mark: char,
    text: String,
}

/// All in pixels.
struct Spec {
    size: f32,
    inner: f32,
    japanese: bool,
}

impl Painter {
    pub fn new() -> Self {
        let mut db = fontdb::Database::new();
        db.load_system_fonts();
        Self::with_fonts(db)
    }

    fn with_fonts(all: fontdb::Database) -> Self {
        let (mut db, families, best) = useful(all);
        let plain = usize::from(best['a' as usize]).saturating_sub(1);
        let main = families.get(plain).cloned().unwrap_or_default();
        db.set_sans_serif_family(&main);
        let emoji = db.faces().find(|f| colour_emoji(f)).map(family);
        // The same character is drawn differently in Taiwan, Hong Kong, the
        // rest of China and Japan.
        let language = ["LC_ALL", "LC_CTYPE", "LANG"]
            .iter()
            .find_map(|key| std::env::var(key).ok().filter(|v| !v.is_empty()))
            .unwrap_or_default();
        let chinese = match language.get(..5) {
            Some("zh_TW") => ["Noto Sans CJK TC", "Noto Sans TC"],
            Some("zh_HK") => ["Noto Sans CJK HK", "Noto Sans HK"],
            _ => ["Noto Sans CJK SC", "Noto Sans SC"],
        };
        Self {
            glyphs: SwashCache::new(),
            emoji: emoji.map(String::from),
            chinese: installed(&db, &chinese),
            japanese: installed(&db, &["Noto Sans CJK JP", "Noto Sans JP"]),
            fonts: FontSystem::new_with_locale_and_db("en-US".into(), db),
            main,
            families,
            best,
        }
    }

    /// `size` is the letter size, `width` the widest box, both in desktop
    /// units; `scale` is pixels per unit. None when there is nothing to draw.
    pub fn paint(&mut self, text: &str, size: f64, width: f64, scale: f64) -> Option<Picture> {
        let letter = size * scale;
        let width = (width * scale).clamp(0.0, MAX_WIDTH);
        let inner = width - 2.0 * PAD_X * letter;
        // Below two letters per line there is no room to wrap. NaN fails too.
        if !((1.0..=MAX_LETTER).contains(&letter) && inner >= 2.0 * letter) {
            return None;
        }
        // Without a single font, shaping panics.
        if self.fonts.db().is_empty() {
            return None;
        }
        let paragraphs = paragraphs(text);
        if paragraphs.is_empty() {
            return None;
        }
        let spec = Spec {
            size: letter as f32,
            inner: inner as f32,
            japanese: text.chars().any(kana),
        };
        // The text comes from OCR and a translator, and shaping it goes through
        // font files: a missed caption is better than a dead caption thread.
        catch_unwind(AssertUnwindSafe(|| {
            let buffer = self.fit(paragraphs, &spec)?;
            self.draw(&buffer, letter, width, inner)
        }))
        .ok()
        .flatten()
    }

    /// The character, or a box when no font has it.
    fn drawable(&self, c: char) -> char {
        if self.best[c as usize] > 0 || c.is_whitespace() || invisible(c) {
            c
        } else if self.best['□' as usize] > 0 {
            '□'
        } else {
            '?'
        }
    }

    /// Lays the text out, dropping its start when it needs more than three
    /// lines: in live captions the latest words matter most.
    fn fit(&mut self, mut paragraphs: Vec<Paragraph>, spec: &Spec) -> Option<Buffer> {
        // Nothing that far from the end can show, so don't shape it.
        let room = LINES * 6 * (spec.inner / spec.size) as usize + 64;
        let capped = keep_end(&mut paragraphs, room);
        for p in &mut paragraphs {
            if !p.text.is_ascii() {
                p.text = p.text.chars().map(|c| self.drawable(c)).collect();
            }
        }
        let full = self.lay(&paragraphs, None, spec);
        let runs: Vec<_> = full.layout_runs().collect();
        if !capped && runs.len() <= LINES {
            return Some(full);
        }

        // Wrapping again from the fourth line from the end gives four lines,
        // so the cut lies after its start. Glyphs mark where a cut is safe:
        // never inside a ligature, an accented letter or a joined emoji.
        let mut cuts: Vec<(usize, usize)> = runs[runs.len().saturating_sub(LINES + 1)..]
            .iter()
            .flat_map(|run| run.glyphs.iter().map(|g| (run.line_i, g.start)))
            .filter_map(|(i, at)| Some((i, at.checked_sub(RTL_MARK.len_utf8())?)))
            .filter(|&(i, at)| {
                let rest = paragraphs[i].text.get(at..);
                rest.is_some_and(|r| r.starts_with(|c: char| !c.is_whitespace()))
            })
            .collect();
        cuts.sort_unstable();
        cuts.dedup();

        let mut best = None;
        let (mut low, mut high) = (0, cuts.len());
        while low < high {
            let mid = (low + high) / 2;
            let buffer = self.lay(&paragraphs, Some(cuts[mid]), spec);
            if buffer.layout_runs().count() <= LINES {
                best = Some(buffer);
                high = mid;
            } else {
                low = mid + 1;
            }
        }

        // Start at a whole word, unless the word is so long that skipping it
        // would waste the line.
        let word = cuts[low..]
            .iter()
            .take(24)
            .position(|&(i, at)| starts_word(&paragraphs[i].text, at));
        if let Some(skip @ 1..) = word {
            let buffer = self.lay(&paragraphs, Some(cuts[low + skip]), spec);
            if buffer.layout_runs().count() <= LINES {
                best = Some(buffer);
            }
        }
        best
    }

    /// Wraps the paragraphs, or what follows the cut (paragraph and byte).
    fn lay(&mut self, all: &[Paragraph], cut: Option<(usize, usize)>, spec: &Spec) -> Buffer {
        let line_height = spec.size * LINE_HEIGHT as f32;
        let mut buffer = Buffer::new_empty(Metrics::new(spec.size, line_height));
        let (first, at) = cut.unwrap_or_default();
        for (i, p) in all.iter().enumerate().skip(first) {
            let mut text = String::from(p.mark);
            if i == first && cut.is_some() {
                text.push_str(ELLIPSIS);
                text.push_str(&p.text[at..]);
            } else {
                text.push_str(&p.text);
            }
            let attrs = self.attrs(&text, spec);
            let mut line = BufferLine::new(text, LineEnding::None, attrs, Shaping::Advanced);
            line.set_align(Some(Align::Center));
            buffer.lines.push(line);
        }
        buffer.set_size(Some(spec.inner), None);
        buffer.shape_until_scroll(&mut self.fonts, false);
        buffer
    }

    /// Names the font of each character. Left alone, cosmic-text tries its way
    /// through hundreds of fonts for scripts it has no preference for, on
    /// every caption.
    fn attrs(&self, text: &str, spec: &Spec) -> AttrsList {
        let bold = Attrs::new().weight(Weight::BOLD);
        let mut list = AttrsList::new(&bold);
        let main = self.main.as_str();
        let own = |c: char| match self.best[c as usize] {
            0 => main,
            n => &self.families[usize::from(n) - 1],
        };
        let shared = if spec.japanese {
            &self.japanese
        } else {
            &self.chinese
        };
        let left_to_right = |c: char| c.is_alphanumeric() && !rtl(c);
        let (mut last, mut start) = (main, 0);
        let (mut in_emoji, mut in_other) = (false, false);
        let mut whole = None;
        let mut chars = text.char_indices().peekable();
        while let Some((at, c)) = chars.next() {
            // cosmic-text mixes up the order of right-to-left text when the
            // fonts change inside it, so its spaces, brackets and dots have to
            // follow its letters.
            let other = !left_to_right(c);
            if other && !in_other {
                let mut stretch = text[at..].chars().take_while(|&c| !left_to_right(c));
                whole = stretch.find(|&c| rtl(c)).map(own);
            }
            in_other = other;
            let next = chars.peek().map(|&(_, c)| c);
            let after_emoji = in_emoji;
            in_emoji = self.emoji.is_some() && emoji(c, next, in_emoji);

            let family = if in_emoji {
                self.emoji.as_deref().unwrap_or(main)
            } else if c.is_ascii_alphanumeric() {
                main
            } else if han(c) || kana(c) {
                shared.as_deref().unwrap_or(own(c))
            } else if !other {
                own(c)
            } else if after_emoji && c.is_ascii_punctuation() {
                last
            } else if let Some(family) = whole {
                family
            } else if c.is_whitespace() {
                main
            } else if last != main && !after_emoji {
                // Accents and joiners only work in the font of their letter.
                last
            } else {
                own(c)
            };
            if family != last {
                list.add_span(start..at, &bold.clone().family(Family::Name(last)));
                (last, start) = (family, at);
            }
        }
        list.add_span(start..text.len(), &bold.clone().family(Family::Name(last)));
        list
    }

    fn draw(&mut self, buffer: &Buffer, letter: f64, width: f64, inner: f64) -> Option<Picture> {
        let mut lines = 0;
        let mut longest = 0f32;
        for run in buffer.layout_runs() {
            lines += 1;
            longest = longest.max(run.line_w);
        }
        let longest = f64::from(longest).min(inner);
        if lines == 0 || longest <= 0.0 {
            return None;
        }
        let line_height = letter * LINE_HEIGHT;
        let w = (longest + 2.0 * PAD_X * letter).min(width).ceil() as u32;
        let h = (lines as f64 * line_height + 2.0 * PAD_Y * letter).ceil() as u32;
        let mut picture = rounded(w, h, letter * RADIUS);

        // Subpixel positions make a few images per letter; hours of captions
        // must not pile them up.
        if self.glyphs.image_cache.len() > 4096 {
            self.glyphs.image_cache.clear();
        }
        let left = PAD_X * letter - (inner - longest) / 2.0;
        for (i, run) in buffer.layout_runs().enumerate() {
            // Baselines ignore each font's own metrics, or lines would jump
            // when a word brings in another font. 0.36 centres capitals.
            let middle = PAD_Y * letter + (i as f64 + 0.5) * line_height;
            let baseline = (middle + 0.36 * letter).round();
            for glyph in run.glyphs {
                let glyph = glyph.physical((left as f32, baseline as f32), 1.0);
                let image = self.glyphs.get_image(&mut self.fonts, glyph.cache_key);
                let Some(image) = image else { continue };
                let x = glyph.x + image.placement.left;
                let y = glyph.y - image.placement.top;
                let columns = image.placement.width as usize;
                if columns == 0 {
                    continue;
                }
                match image.content {
                    SwashContent::Color => {
                        for (n, p) in image.data.chunks_exact(4).enumerate() {
                            let [r, g, b, a] = [p[0], p[1], p[2], p[3]];
                            let at = (x + (n % columns) as i32, y + (n / columns) as i32);
                            blend(&mut picture, at, [b, g, r], a);
                        }
                    }
                    SwashContent::Mask => {
                        for (n, &a) in image.data.iter().enumerate() {
                            let at = (x + (n % columns) as i32, y + (n / columns) as i32);
                            blend(&mut picture, at, [255; 3], a);
                        }
                    }
                    SwashContent::SubpixelMask => {}
                }
            }
        }
        Some(picture)
    }
}

/// Picks the faces worth having: the best one for each character, all marked
/// as bold. Also returns their families and, for every character, the first
/// family that has it, counted from 1.
fn useful(all: fontdb::Database) -> (fontdb::Database, Vec<String>, Vec<u16>) {
    let main = installed(&all, SANS);
    let mut faces: Vec<_> = all.faces().cloned().collect();
    faces.sort_by_cached_key(|f| {
        let name = family(f);
        let class = if main.as_deref() == Some(name) {
            0
        } else if name == "Noto Sans" {
            1
        } else if f.monospaced || name.contains("Mono") || name.contains("Serif") {
            5
        } else if name.starts_with("Noto Sans") {
            2
        } else if name.contains("Sans") {
            3
        } else {
            4
        };
        let slanted = f.style != fontdb::Style::Normal;
        let stretch = f.stretch.to_number().abs_diff(5);
        let weight = f.weight.0.abs_diff(Weight::BOLD.0);
        (class, slanted, stretch, weight, name.to_string())
    });

    let mut all = FontSystem::new_with_locale_and_db("en-US".into(), all);
    let mut db = fontdb::Database::new();
    let mut families: Vec<String> = Vec::new();
    let mut best = vec![0u16; char::MAX as usize + 1];
    for mut face in faces {
        let Ok(number) = u16::try_from(families.len() + 1) else {
            break;
        };
        let Some(font) = all.get_font(face.id, Weight::BOLD) else {
            continue;
        };
        let mut adds = false;
        font.as_swash().charmap().enumerate(|c, glyph| {
            if let Some(best) = best.get_mut(c as usize)
                && *best == 0
                && glyph != 0
            {
                *best = number;
                adds = true;
            }
        });
        let name = family(&face).to_string();
        // These cover what others do too, but look right for their language.
        let special =
            (colour_emoji(&face) || name.starts_with("Noto Sans CJK")) && !families.contains(&name);
        if adds || special {
            families.push(name);
            // cosmic-text passes over preferred fonts that have no bold. For
            // variable fonts this comes true.
            face.weight = Weight::BOLD;
            db.push_face_info(face);
        }
    }
    (db, families, best)
}

fn family(face: &fontdb::FaceInfo) -> &str {
    face.families.first().map_or("", |(name, _)| name)
}

fn colour_emoji(face: &fontdb::FaceInfo) -> bool {
    face.post_script_name.contains("Emoji") && face.post_script_name.contains("Color")
}

fn installed(db: &fontdb::Database, names: &[&str]) -> Option<String> {
    let has = |name: &str| {
        db.faces()
            .any(|f| f.families.iter().any(|(n, _)| n == name))
    };
    names.iter().find(|n| has(n)).map(|n| n.to_string())
}

/// Splits into lines, without blank ones, control characters or characters
/// that would override the direction of the text after them.
fn paragraphs(text: &str) -> Vec<Paragraph> {
    let breaks = |c| matches!(c, '\n'..='\r' | '\u{85}' | '\u{2028}' | '\u{2029}');
    text.split(breaks)
        .filter_map(|line| {
            let mut text = String::with_capacity(line.len());
            for c in line.chars() {
                let c = if c.is_control() { ' ' } else { c };
                let spaced = text.is_empty() || text.ends_with(char::is_whitespace);
                if directional(c) || (c.is_whitespace() && spaced) {
                    continue;
                }
                text.push(c);
            }
            text.truncate(text.trim_end().len());
            let visible = text.chars().any(|c| !c.is_whitespace() && !invisible(c));
            visible.then(|| Paragraph {
                mark: direction(&text),
                text,
            })
        })
        .collect()
}

/// Goes by most letters, not the first one: an Arabic sentence may well start
/// with a Latin name.
fn direction(text: &str) -> char {
    let letters = || text.chars().filter(|c| c.is_alphabetic());
    if letters().filter(|&c| rtl(c)).count() * 2 > letters().count() {
        RTL_MARK
    } else {
        LTR_MARK
    }
}

/// From the scripts written right to left, Hebrew and Arabic above all.
fn rtl(c: char) -> bool {
    matches!(c, '\u{590}'..='\u{8FF}' | '\u{FB1D}'..='\u{FDFF}' | '\u{FE70}'..='\u{FEFE}'
        | '\u{10800}'..='\u{10FFF}' | '\u{1E800}'..='\u{1EFFF}')
}

/// Keeps the last `room` characters. True if that dropped any.
fn keep_end(paragraphs: &mut Vec<Paragraph>, mut room: usize) -> bool {
    for i in (0..paragraphs.len()).rev() {
        let text = &mut paragraphs[i].text;
        let count = text.chars().count();
        if count > room {
            let start = text.char_indices().nth(count - room).map(|(at, _)| at);
            text.drain(..start.unwrap_or(text.len()));
            // An emptied paragraph goes too.
            paragraphs.drain(..i + usize::from(room == 0));
            return true;
        }
        room -= count;
    }
    false
}

/// Whether a caption may start here without splitting a word.
fn starts_word(text: &str, at: usize) -> bool {
    let next = text[at..].chars().next();
    match (text[..at].chars().next_back(), next) {
        (Some(before), Some(next)) => {
            before.is_whitespace()
                || ((unspaced(before) || unspaced(next))
                    && !"、。，．！？：；」』）】》〉ー".contains(next))
        }
        _ => true,
    }
}

/// Characters shown as colour emoji unless asked otherwise, and what joins or
/// modifies them.
fn emoji(c: char, next: Option<char>, inside: bool) -> bool {
    match next {
        Some('\u{FE0F}') => return true,
        Some('\u{FE0E}') => return false,
        _ => {}
    }
    match c {
        '\u{1F000}'..='\u{1FAFF}' => true,
        '\u{FE0F}' | '\u{200D}' | '\u{20E3}' | '\u{E0020}'..='\u{E007F}' => inside,
        '⌚'
        | '⌛'
        | '⏩'..='⏬'
        | '⏰'
        | '⏳'
        | '◽'
        | '◾'
        | '☔'
        | '☕'
        | '♈'..='♓'
        | '♿'
        | '⚓'
        | '⚡'
        | '⚪'
        | '⚫'
        | '⚽'
        | '⚾'
        | '⛄'
        | '⛅'
        | '⛎'
        | '⛔'
        | '⛪'
        | '⛲'
        | '⛳'
        | '⛵'
        | '⛺'
        | '⛽'
        | '✅'
        | '✊'
        | '✋'
        | '✨'
        | '❌'
        | '❎'
        | '❓'..='❕'
        | '❗'
        | '➕'..='➗'
        | '➰'
        | '➿'
        | '⬛'
        | '⬜'
        | '⭐'
        | '⭕' => true,
        _ => false,
    }
}

fn kana(c: char) -> bool {
    // Not the shared marks, such as the middle dot.
    matches!(c, '\u{3041}'..='\u{3096}' | '\u{30A1}'..='\u{30FA}' | '\u{FF66}'..='\u{FF9D}')
}

/// Characters shared by Chinese and Japanese, with their punctuation.
fn han(c: char) -> bool {
    matches!(c, '\u{2E80}'..='\u{30FF}' | '\u{3400}'..='\u{9FFF}' | '\u{F900}'..='\u{FAFF}'
        | '\u{FF00}'..='\u{FFEF}' | '\u{20000}'..='\u{3FFFF}')
}

/// Scripts written without spaces between words.
fn unspaced(c: char) -> bool {
    // Thai, Lao, Myanmar and Khmer after the ideographs.
    han(c) || matches!(c, '\u{E00}'..='\u{EFF}' | '\u{1000}'..='\u{109F}' | '\u{1780}'..='\u{17FF}')
}

fn directional(c: char) -> bool {
    matches!(c, '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')
}

/// Takes no space on its own.
fn invisible(c: char) -> bool {
    matches!(c, '\u{AD}' | '\u{34F}' | '\u{61C}' | '\u{180B}'..='\u{180F}' | '\u{200B}'..='\u{200F}'
        | '\u{2060}'..='\u{206F}' | '\u{FE00}'..='\u{FE0F}' | '\u{FEFF}' | '\u{E0000}'..='\u{E0FFF}')
}

fn rounded(width: u32, height: u32, radius: f64) -> Picture {
    let (w, h) = (f64::from(width), f64::from(height));
    let radius = radius.min(w / 2.0).min(h / 2.0);
    let mut data = Vec::with_capacity(width as usize * height as usize * 4);
    for y in 0..height {
        for x in 0..width {
            // How far the pixel's middle lies into the corner square.
            let into = |at: u32, size: f64| {
                let at = f64::from(at) + 0.5;
                (radius - at).max(at - (size - radius)).max(0.0)
            };
            let distance = into(x, w).hypot(into(y, h));
            let alpha = (radius + 0.5 - distance).clamp(0.0, 1.0) * f64::from(BOX[3]);
            let alpha = alpha.round() as u32;
            data.extend([BOX[0], BOX[1], BOX[2], 255].map(|c| (c * alpha / 255) as u8));
        }
    }
    Picture {
        width,
        height,
        data,
    }
}

fn blend(picture: &mut Picture, (x, y): (i32, i32), colour: [u8; 3], alpha: u8) {
    if alpha == 0 || x < 0 || y < 0 || x as u32 >= picture.width || y as u32 >= picture.height {
        return;
    }
    let at = (y as usize * picture.width as usize + x as usize) * 4;
    let [b, g, r] = colour;
    // Same rounding for all four, so no colour ends up above its alpha.
    for (old, new) in picture.data[at..at + 4].iter_mut().zip([b, g, r, 255]) {
        let (new, a) = (u32::from(new), u32::from(alpha));
        *old = ((new * a + u32::from(*old) * (255 - a) + 127) / 255) as u8;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// None on a machine without fonts for English, where there is nothing to check.
    fn painter() -> Option<Painter> {
        let painter = Painter::new();
        (painter.best['a' as usize] > 0).then_some(painter)
    }

    /// For letters of 20 pixels in a box of the given width.
    fn fit(painter: &mut Painter, text: &str, width: f32) -> Buffer {
        let spec = Spec {
            size: 20.0,
            inner: width - 28.0,
            japanese: text.chars().any(kana),
        };
        painter.fit(paragraphs(text), &spec).unwrap()
    }

    #[test]
    fn boxes_stay_within_their_limits() {
        let Some(mut painter) = painter() else { return };
        let long = "A caption with quite a few words in it. ".repeat(30);
        let word = "abcdefghij".repeat(120);
        for text in [
            "Hi",
            "One\n\nTwo\nThree\nFour",
            &long,
            &word,
            "🎉 مرحبا 日本語",
        ] {
            for scale in [1.0, 1.5] {
                let p = painter.paint(text, 20.0, 400.0, scale).unwrap();
                assert!(f64::from(p.width) <= 400.0 * scale, "{text}");
                assert!(f64::from(p.height) <= (tallest(20.0) * scale).ceil());
                assert_eq!(p.data.len(), (p.width * p.height * 4) as usize);
                assert!(p.data.chunks(4).all(|c| c[0].max(c[1]).max(c[2]) <= c[3]));
                // Corners are clear, the middle of an edge is not.
                let last = p.data.len() - 1;
                assert_eq!((p.data[3], p.data[last]), (0, 0));
                assert_eq!(p.data[(p.width / 2 * 4 + 3) as usize], 232);
            }
        }
        let short = painter.paint("Hi", 20.0, 400.0, 1.0).unwrap();
        assert!(short.width < 80 && short.height == 43);
    }

    #[test]
    fn letters_that_share_a_drawing_are_found() {
        let Some(painter) = painter() else { return };
        // The first font with Greek or Cyrillic may reuse the Latin A.
        for (one, other) in [('Β', 'Α'), ('Б', 'А')] {
            let has = |c: char| painter.best[c as usize] > 0;
            assert_eq!(has(one), has(other));
        }
    }

    #[test]
    fn long_text_keeps_its_end() {
        let Some(mut painter) = painter() else { return };
        let numbers: Vec<_> = (0..240).map(|n| n.to_string()).collect();
        let cases = [
            numbers.join(" "),
            "字".repeat(1199) + "終",
            "x".repeat(1199) + "y",
            "كلمة ".repeat(240) + "نهاية",
            format!("{}\nlast", "line\n".repeat(20)),
        ];
        for text in cases {
            let buffer = fit(&mut painter, &text, 400.0);
            assert_eq!(buffer.layout_runs().count(), LINES);
            assert!(buffer.lines[0].text()[3..].starts_with(ELLIPSIS));
            let end = buffer.lines.last().unwrap().text();
            let last = text.chars().last().map(|c| painter.drawable(c));
            assert_eq!(end.chars().last(), last);
            // Lines are full, so no more was dropped than needed.
            if buffer.lines.len() == 1 {
                assert!(buffer.layout_runs().all(|run| run.line_w > 280.0));
            }
        }
        let buffer = fit(&mut painter, &numbers.join(" "), 400.0);
        let first = buffer.lines[0].text()[3 + ELLIPSIS.len()..]
            .split(' ')
            .next();
        assert_eq!(first.map(str::len), Some(3), "starts at a whole word");
    }

    #[test]
    fn base_direction_follows_most_letters() {
        for (text, mark) in [
            ("QUANT 3 هو تطبيق جديد", RTL_MARK),
            ("3 שלום לכולם", RTL_MARK),
            ("مرحبا means hello in Arabic", LTR_MARK),
            ("12:30", LTR_MARK),
        ] {
            assert_eq!(paragraphs(text)[0].mark, mark, "{text}");
        }
    }

    #[test]
    fn arabic_is_joined_and_runs_right_to_left() {
        let Some(mut painter) = painter() else { return };
        if painter.best['ب' as usize] == 0 {
            return;
        }
        let ids = |painter: &mut Painter, text| -> Vec<u16> {
            let buffer = fit(painter, text, 400.0);
            let run = buffer.layout_runs().next().unwrap();
            let letters = run
                .glyphs
                .iter()
                .filter(|g| run.text[g.start..].starts_with(rtl));
            letters.map(|g| g.glyph_id).collect()
        };
        let joined = ids(&mut painter, "ببب");
        let isolated = ids(&mut painter, "ب ب ب");
        assert_eq!(isolated.len(), 3);
        assert_ne!(joined, isolated);

        // Brackets, quotes and Latin inside must not disturb the order.
        let text = "QUANT 3 قال «QUANT» (الإصدار ٣) إنه أسرع، رائع! (نسخة 2.5).";
        let buffer = fit(&mut painter, text, 1000.0);
        let run = buffer.layout_runs().next().unwrap();
        assert!(run.rtl);
        let mut own: Vec<_> = run
            .glyphs
            .iter()
            .filter(|g| g.level.number() == 1)
            .collect();
        own.sort_by_key(|g| g.start);
        assert!(
            own.windows(2)
                .all(|g| g[0].start == g[1].start || g[0].x >= g[1].x)
        );
        let latin = run
            .glyphs
            .iter()
            .find(|g| run.text[g.start..].starts_with('Q'));
        assert!(
            latin.unwrap().x > run.line_w / 2.0,
            "the first word is on the right"
        );
    }

    #[test]
    fn both_directions_are_centred() {
        let Some(mut painter) = painter() else { return };
        for text in ["wwwwwwwwwwwwwwww\nw", "ههههههههههههههههه\nه"] {
            let p = painter.paint(text, 20.0, 400.0, 1.0).unwrap();
            let lit = |x: &u32| {
                (p.height / 2..p.height).any(|y| p.data[((y * p.width + x) * 4) as usize] > 128)
            };
            let left = (0..p.width).find(lit).unwrap();
            let right = p.width - 1 - (0..p.width).rev().find(lit).unwrap();
            assert!(left.abs_diff(right) <= 3, "{text}: {left} {right}");
        }
    }

    #[test]
    fn odd_input_draws_nothing_or_something_but_never_panics() {
        let mut bare = Painter::with_fonts(fontdb::Database::new());
        assert_eq!(bare.paint("text", 20.0, 400.0, 1.0), None);

        let clean = paragraphs("\t a\u{202E}\u{2067}b\0\r\n \u{200F}\n\u{85}c \x1c d\u{2069}");
        let clean: Vec<_> = clean.iter().map(|p| p.text.as_str()).collect();
        assert_eq!(clean, ["ab", "c d"]);

        let Some(mut painter) = painter() else { return };
        for text in ["", " \t\r\n\u{2028}", "\u{200B}\u{202E}\u{FEFF}"] {
            assert_eq!(painter.paint(text, 20.0, 400.0, 1.0), None);
        }
        let odd = [0.0, -1.0, f64::NAN, f64::INFINITY, 1e-300, 1e300];
        for n in odd {
            assert_eq!(painter.paint("text", n, 400.0, 1.0), None);
            assert_eq!(painter.paint("text", 20.0, 400.0, n), None);
        }
        for width in [-1.0, 0.0, 30.0, f64::NAN] {
            assert_eq!(painter.paint("text", 20.0, width, 1.0), None);
        }
        assert!(painter.paint("text", 20.0, f64::INFINITY, 1.0).is_some());
        // Unassigned, private, half of a pair, accents without a letter.
        for text in [
            "\u{10FFFF}\u{E000}\u{378}",
            "🇰 👨\u{200D} \u{20E3}",
            "\u{301}\u{64B}\u{94D}",
        ] {
            // Not paint(), which would hide a panic.
            let spec = Spec {
                size: 20.0,
                inner: 40.0,
                japanese: false,
            };
            if let Some(buffer) = painter.fit(paragraphs(&text.repeat(9)), &spec) {
                assert!(buffer.layout_runs().count() <= LINES);
                painter.draw(&buffer, 20.0, 68.0, 40.0);
            }
        }
    }
}
