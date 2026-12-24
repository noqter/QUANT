//! A library of text symbols. A click puts a symbol on the clipboard.
use eframe::egui::*;
use std::time::{Duration, Instant};

pub struct Panel {
    pub query: String,
    /// 0 shows every group, 1 and up show one group.
    pub group: usize,
    copied: Option<(String, Instant)>,
}

impl Default for Panel {
    fn default() -> Self {
        Self {
            query: String::new(),
            group: 0,
            copied: None,
        }
    }
}

pub struct Group {
    pub en: &'static str,
    pub cs: &'static str,
    pub symbols: &'static [&'static str],
}

/// The groups of the library. Every symbol has a glyph in Segoe UI or in the
/// fonts that egui loads itself.
pub const GROUPS: &[Group] = &[
    Group {
        en: "Arrows",
        cs: "Šipky",
        symbols: &[
            "←", "↑", "→", "↓", "↔", "↕", "↖", "↗", "↘", "↙", "↚", "↛", "↜", "↝", "↞", "↟", "↠",
            "↡", "↢", "↣", "↤", "↥", "↦", "↧", "↩", "↪", "↫", "↬", "↭", "↮", "↯", "↰", "↱", "↲",
            "↳", "↴", "↵", "↶", "↷", "↸", "↹", "↺", "↻", "⇄", "⇅", "⇆", "⇇", "⇈", "⇉", "⇊", "⇋",
            "⇌", "⇍", "⇎", "⇏", "⇐", "⇑", "⇒", "⇓", "⇔", "⇕", "⇖", "⇗", "⇘", "⇙", "⇚", "⇛", "⇜",
            "⇝", "⇞", "⇟", "⇠", "⇡", "⇢", "⇣", "⇤", "⇥", "⇦", "⇧", "⇨", "⇩", "⇪", "⇫", "⇬", "⇭",
            "⇮", "⇯", "⇰", "⇱", "⇲", "⇳", "⇴", "⇵", "⇶", "⇷", "⇸", "⇹", "⇺", "⇻", "⇼", "⇽", "⇾",
            "⇿", "⟵", "⟶", "⟷", "⟸", "⟹", "⟺", "⟻", "⟼", "⟽", "⟾", "⟿", "➔", "➜", "➝", "➞", "➟",
            "➠", "➡", "➢", "➣", "➤", "➥", "➦", "➧", "➨", "➩", "➪", "➫", "➬", "➭", "➮", "➯", "➱",
            "➲", "➳", "➴", "➵", "➶", "➷", "➸", "➹", "➺", "➻", "➼", "➽", "➾", "⬅", "⬆", "⬇", "⬈",
            "⬉", "⬊", "⬋", "⬌", "⬍", "⬎", "⬏", "⤴", "⤵", "⤶", "⤷", "⤸", "⤹", "⤺", "⤻",
        ],
    },
    Group {
        en: "Math",
        cs: "Matematika",
        symbols: &[
            "+", "−", "×", "÷", "±", "∓", "=", "≠", "≈", "≉", "≡", "≢", "<", ">", "≤", "≥", "≦",
            "≧", "≪", "≫", "≺", "≻", "≼", "≽", "∝", "∞", "√", "∛", "∜", "∑", "∏", "∐", "∫", "∬",
            "∭", "∮", "∂", "∆", "∇", "∈", "∉", "∋", "∌", "∩", "∪", "⊂", "⊃", "⊄", "⊆", "⊇", "⊊",
            "⊋", "⊌", "⊍", "⊎", "⊏", "⊐", "⊑", "⊒", "∧", "∨", "¬", "∀", "∃", "∄", "∅", "∖", "∠",
            "∡", "∢", "⊥", "∥", "≅", "≐", "≑", "≒", "≓", "≔", "≕", "≖", "≗", "≘", "≙", "≚", "≛",
            "≜", "≝", "≞", "≟", "∴", "∵", "∷", "∼", "∽", "∾", "∿", "≀", "≁", "≂", "≃", "≄", "≆",
            "≇", "≊", "≋", "≌", "≍", "≎", "≏", "≣", "≨", "≩", "≬", "≭", "≮", "≯", "≰", "≱", "≲",
            "≳", "≴", "≵", "≶", "≷", "≸", "≹", "≺", "⊢", "⊣", "⊤", "⊥", "⊦", "⊧", "⊨", "⊩", "⊪",
            "⊫", "⊬", "⊭", "⊮", "⊯", "⊕", "⊖", "⊗", "⊘", "⊙", "⊚", "⊛", "⊜", "⊝", "⊞", "⊟", "⊠",
            "⊡", "⌈", "⌉", "⌊", "⌋", "⟨", "⟩", "∥", "∦", "∛", "ℵ", "ℶ", "%", "‰", "‱", "°", "′",
            "″", "‴",
        ],
    },
    Group {
        en: "Currency",
        cs: "Měny",
        symbols: &[
            "$", "€", "£", "¥", "₽", "₩", "₹", "₺", "₴", "₡", "₦", "₱", "₪", "₫", "₭", "₮", "₲",
            "₵", "₸", "₼", "₾", "₿", "¢", "¤", "﷼", "৳", "₨", "ƒ", "₥", "₠", "₢", "₣", "₤", "₧",
            "₯", "₰", "₳", "₶", "₷", "₻", "₿",
        ],
    },
    Group {
        en: "Quotes",
        cs: "Uvozovky",
        symbols: &[
            "“", "”", "„", "‟", "‘", "’", "‚", "‛", "«", "»", "‹", "›", "–", "—", "‒", "―", "…",
            "·", "•", "‣", "⁃", "∙", "⋅", "…", "†", "‡", "§", "¶", "©", "®", "™", "℠", "⁂", "※",
            "⁎", "⁑", "⁓", "⁔", "⁕", "¡", "¿", "⁇", "⁈", "⁉", "‼", "‽", "…", ".", ",", ";", ":",
            "!", "?", "(", ")", "[", "]", "{", "}", "«", "»", "/", "\\", "|", "~", "_", "^", "@",
            "#", "&", "*",
        ],
    },
    Group {
        en: "Stars",
        cs: "Hvězdy",
        symbols: &[
            "★", "☆", "✦", "✧", "✩", "✪", "✫", "✬", "✭", "✮", "✯", "✰", "✱", "✲", "✳", "✴", "✵",
            "✶", "✷", "✸", "✹", "❂", "❉", "❋", "⚝", "✺", "✻", "✼", "✽", "❃", "❇", "❈", "✓", "✔",
            "☑", "✗", "✘", "✕", "✖", "☒", "☓", "✚", "✛", "✜", "✝", "✞", "✟", "✠", "✡", "❌", "❎",
            "✅", "☐", "☑", "☒", "◉", "⊙", "⦿", "♀", "♂", "⚥", "⚦", "⚧",
        ],
    },
    Group {
        en: "Shapes",
        cs: "Tvary",
        symbols: &[
            "■", "□", "▪", "▫", "▬", "▭", "▮", "▯", "▲", "△", "▼", "▽", "▶", "▷", "◀", "◁", "◆",
            "◇", "◈", "◊", "○", "●", "◯", "◌", "◍", "◎", "◐", "◑", "◒", "◓", "◔", "◕", "◖", "◗",
            "◘", "◙", "◚", "◛", "◜", "◝", "◞", "◟", "◠", "◡", "◢", "◣", "◤", "◥", "◦", "◧", "◨",
            "◩", "◪", "◫", "◬", "◭", "◮", "⬛", "⬜", "⬟", "⬢", "⬣", "⬤", "⬥", "⬦", "⬧", "⬨", "⬩",
            "⬪", "⬫", "⌂", "⏣", "◊",
        ],
    },
    Group {
        en: "Numbers",
        cs: "Čísla",
        symbols: &[
            "½", "⅓", "⅔", "¼", "¾", "⅕", "⅖", "⅗", "⅘", "⅙", "⅚", "⅛", "⅜", "⅝", "⅞", "⅐", "⅑",
            "⅒", "⅟", "⁰", "¹", "²", "³", "⁴", "⁵", "⁶", "⁷", "⁸", "⁹", "⁺", "⁻", "⁼", "⁽", "⁾",
            "ⁿ", "₀", "₁", "₂", "₃", "₄", "₅", "₆", "₇", "₈", "₉", "₊", "₋", "₌", "₍", "₎", "①",
            "②", "③", "④", "⑤", "⑥", "⑦", "⑧", "⑨", "⑩", "⑪", "⑫", "⑬", "⑭", "⑮", "⑯", "⑰", "⑱",
            "⑲", "⑳", "⑴", "⑵", "⑶", "⑷", "⑸", "⑹", "⑺", "⑻", "⑼", "⑽", "⑾", "⑿", "⒀", "⒁", "⒂",
            "ⅰ", "ⅱ", "ⅲ", "ⅳ", "ⅴ", "ⅵ", "ⅶ", "ⅷ", "ⅸ", "ⅹ", "Ⅺ", "Ⅻ", "№", "℔", "℥",
        ],
    },
    Group {
        en: "Greek",
        cs: "Řečtina",
        symbols: &[
            "Α", "Β", "Γ", "Δ", "Ε", "Ζ", "Η", "Θ", "Ι", "Κ", "Λ", "Μ", "Ν", "Ξ", "Ο", "Π", "Ρ",
            "Σ", "Τ", "Υ", "Φ", "Χ", "Ψ", "Ω", "α", "β", "γ", "δ", "ε", "ζ", "η", "θ", "ι", "κ",
            "λ", "μ", "ν", "ξ", "ο", "π", "ρ", "ς", "σ", "τ", "υ", "φ", "χ", "ψ", "ω", "ϑ", "ϒ",
            "ϖ", "ϰ", "ϱ", "ϵ", "ϕ",
        ],
    },
    Group {
        en: "Music",
        cs: "Hudba",
        symbols: &[
            "♪", "♫", "♬", "♭", "♮", "♯", "⏏", "⏩", "⏪", "⏭", "⏮", "⏯", "⏸", "⏹", "⏺", "⏱", "⏲",
            "⏰", "⌛", "⌚", "♩", "♭", "♯",
        ],
    },
    Group {
        en: "Nature",
        cs: "Příroda",
        symbols: &[
            "☀", "☁", "☂", "☃", "☄", "☾", "☽", "❄", "❅", "❆", "☔", "☕", "☘", "☠", "☢", "☣", "☮",
            "☯", "☺", "☻", "☹", "♨", "♻", "♼", "♽", "⚐", "⚑", "⚑", "⚘", "⚙", "⚚", "⚛", "⚜", "⚠",
            "⚡", "⛄", "⛅", "⛆", "⛇", "⛈", "⛰", "⛱", "⛲", "⛳", "⛵", "⛺", "⛽", "☘",
        ],
    },
    Group {
        en: "Cards",
        cs: "Karty",
        symbols: &[
            "♠", "♡", "♢", "♣", "♤", "♥", "♦", "♧", "♚", "♛", "♜", "♝", "♞", "♟", "♔", "♕", "♖",
            "♗", "♘", "♙", "☗", "☖", "⚀", "⚁", "⚂", "⚃", "⚄", "⚅",
        ],
    },
    Group {
        en: "Technical",
        cs: "Technické",
        symbols: &[
            "⌘", "⌥", "⌦", "⌧", "⌫", "⌨", "⎋", "⏎", "⏏", "⌃", "⌄", "⌅", "⌆", "⌇", "⌌", "⌍", "⌎",
            "⌏", "⌐", "⌑", "⌒", "⌓", "⌔", "⌕", "⌖", "⌗", "⌙", "⌠", "⌡", "⌢", "⌣", "⌤", "⌥", "⌦",
            "⌧", "⍽", "␀", "␁", "␂", "␃", "␄", "␅", "␆", "␇", "␈", "␉", "␊", "␋", "␌", "␍", "␎",
            "␏", "␐", "␑", "␒", "␓", "␔", "␕", "␖", "␗", "␘", "␙", "␚", "␛", "␜", "␝", "␞", "␟",
            "␠", "␡", "℀", "℁", "ℂ", "℃", "℄", "℅", "℆", "ℇ", "℈", "℉", "ℊ", "ℋ", "ℌ", "ℍ", "ℎ",
            "ℏ", "ℐ", "ℑ", "ℒ", "ℓ", "ℕ", "№", "℗", "℘", "ℙ", "ℚ", "ℛ", "ℜ", "ℝ", "℞", "℟", "℠",
            "℡", "™", "℣", "ℤ", "Ω", "℧", "ℨ", "℩", "Å", "ℬ",
        ],
    },
];

fn shown(p: &Panel) -> Vec<&'static str> {
    let query = p.query.trim();
    let mut out = Vec::new();
    for (i, g) in GROUPS.iter().enumerate() {
        if query.is_empty() && p.group != 0 && p.group != i + 1 {
            continue;
        }
        for &s in g.symbols {
            if query.is_empty() || s.contains(query) {
                out.push(s);
            }
        }
    }
    out
}

pub fn ui(ui: &mut Ui, en: bool, p: &mut Panel) {
    let label = |c: &'static str, e: &'static str| if en { e } else { c };
    let small = ui.available_width() < 470.;
    ui.horizontal(|ui| {
        ui.add(
            TextEdit::singleline(&mut p.query)
                .hint_text(label("Hledat symbol", "Search symbols"))
                .desired_width(ui.available_width() - if small { 0. } else { 120. })
                .margin(vec2(9., 6.)),
        );
    });
    ui.add_space(6.);
    let mut tabs: Vec<&str> = Vec::with_capacity(GROUPS.len() + 1);
    tabs.push(label("Vše", "All"));
    for g in GROUPS {
        tabs.push(if en { g.en } else { g.cs });
    }
    ui.horizontal_wrapped(|ui| {
        for (i, name) in tabs.iter().enumerate() {
            let on = p.group == i;
            if ui
                .add(Button::new(RichText::new(*name).size(12.)).selected(on))
                .clicked()
            {
                p.group = i;
            }
        }
    });
    ui.add_space(6.);
    let list = shown(p);
    let count = match list.len() {
        1 => label("1 symbol", "1 symbol").to_owned(),
        n if en => format!("{n} symbols"),
        n => format!("{n} symbolů"),
    };
    let copied = p
        .copied
        .as_ref()
        .filter(|(_, at)| at.elapsed() < Duration::from_millis(1400))
        .map(|(s, _)| s.clone());
    ui.horizontal(|ui| {
        ui.label(
            RichText::new(count)
                .size(12.)
                .color(ui.visuals().weak_text_color()),
        );
        if let Some(s) = copied {
            ui.label(
                RichText::new(format!("{} {s}", label("Zkopírováno", "Copied")))
                    .size(12.)
                    .color(ui.visuals().selection.bg_fill),
            );
            ui.ctx().request_repaint_after(Duration::from_millis(200));
        }
    });
    if list.is_empty() {
        ui.label(label("Takový symbol tu není.", "No such symbol here."));
        return;
    }
    let cell = if small { 30. } else { 34. };
    ScrollArea::vertical()
        .auto_shrink([false, false])
        .show(ui, |ui| {
            ui.horizontal_wrapped(|ui| {
                for s in list {
                    let r = ui.add(
                        Button::new(RichText::new(s).size(17.)).min_size(vec2(cell, cell * 0.85)),
                    );
                    if r.on_hover_text(s).clicked() {
                        ui.ctx().copy_text(s.to_owned());
                        p.copied = Some((s.to_owned(), Instant::now()));
                        ui.ctx().request_repaint_after(Duration::from_millis(200));
                    }
                }
            });
        });
}
