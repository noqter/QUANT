use super::*;
pub(super) fn mock() -> App {
    let ctx = Context::default();
    let icons = layout::theme(&ctx);
    // Single frames must show the finished page.
    ctx.style_mut(|s| s.animation_time = 0.);
    let (tx, rx) = mpsc::channel();
    let a = AppHandle {
        ctx,
        hwnd: 0,
        hub: Default::default(),
        tx,
        quit: Default::default(),
        folder: Default::default(),
        intent: Default::default(),
    };
    let p = Prefs::default();
    App {
        items: catalog(false),
        last: p.clone(),
        p,
        rx,
        a,
        tray: None,
        icons,
        selected: 0,
        page: "tools".into(),
        search: String::new(),
        searching: false,
        #[cfg(target_os = "macos")]
        found: String::new(),
        #[cfg(target_os = "macos")]
        from_favorites: false,
        notice: String::new(),
        rescue: Default::default(),
        limiter: Default::default(),
        netcheck: Default::default(),
        tool: Default::default(),
        tabs: Default::default(),
        busy: false,
        cancel: Default::default(),
        paths: vec![],
        preview: None,
        lib: vec![],
        delete: None,
        files: Default::default(),
        auto: false,
        guide: Default::default(),
        record: Default::default(),
        deps: engine::dependencies(),
        updates: Default::default(),
        first: true,
        sync_visible: false,
        clocks: Default::default(),
        display: Default::default(),
        click_session: Default::default(),
        mixer: mixer::Panel::demo(),
        suite: Default::default(),
        phone: Default::default(),
        vision: Default::default(),
        storage: Default::default(),
        indicators: Default::default(),
        voice: Default::default(),
        narration: Default::default(),
        hello: false,
        connect: Default::default(),
        sorter: Default::default(),
        share: Default::default(),
        shot: Default::default(),
        flip: false,
        symbols: Default::default(),
        cover: Default::default(),
        limits: None,
    }
}
#[test]
fn screens() {
    let mut a = mock();
    let ctx = a.a.ctx.clone();
    for en in [false, true] {
        a.p.en = en;
        a.items = catalog(en);
        assert_eq!(a.items.len(), 103);
        for id in ["island", "portal", "deck", "pulse", "pocket"] {
            assert!(!a.items.iter().any(|t| t["id"] == id));
        }
        for (small, size) in [
            (true, vec2(476., 300.)),
            (false, vec2(580., 340.)),
            (false, vec2(640., 410.)),
            (false, vec2(760., 500.)),
            (false, vec2(921., 600.)),
            (false, vec2(950., 630.)),
            (false, vec2(800., 520.)),
            (false, vec2(965., 659.)),
            (false, vec2(980., 660.)),
            (false, vec2(1440., 900.)),
        ] {
            a.p.compact = small;
            let input = RawInput {
                screen_rect: Some(Rect::from_min_size(Pos2::ZERO, size)),
                ..Default::default()
            };
            for name in [
                "tools",
                "favorites",
                "settings",
                "report",
                "library",
                "capture",
                "clipping",
                "tool",
            ] {
                a.page = name.to_owned();
                a.record.tab = 0;
                for i in 0..match name {
                    "tool" => a.items.len(),
                    "capture" => 3,
                    "clipping" => 4,
                    "settings" => 4,
                    _ => 1,
                } {
                    a.record.keys_page = name == "settings" && i == 1;
                    a.record.status_page = name == "settings" && i == 2;
                    a.record.look_page = name == "settings" && i == 3;
                    if matches!(name, "capture" | "clipping") {
                        a.record.tab = i;
                        a.record.advanced = true;
                        a.record.clip_advanced = true;
                        a.record.draft.mic = true;
                    }
                    if name == "tool" && (i == 0 || i == 71) {
                        continue;
                    }
                    a.selected = i;
                    a.tool = Default::default();
                    let frame = ctx.run(input.clone(), |ctx| a.draw(ctx));
                    assert!(frame.shapes.len() > 10, "{name} / {i}");
                    label_audit(&frame, name, i, size);
                }
            }
        }
    }
}
fn label_audit(frame: &FullOutput, name: &str, i: usize, size: Vec2) {
    let mut labels = Vec::<(Rect, &str)>::new();
    for paint in &frame.shapes {
        if let Shape::Text(line) = &paint.shape {
            let value = line.galley.text().trim();
            if value.is_empty() {
                continue;
            }
            let bounds = line
                .galley
                .mesh_bounds
                .translate(line.pos.to_vec2())
                .intersect(paint.clip_rect);
            if !bounds.is_positive() {
                continue;
            }
            for (previous, other) in &labels {
                let shared = bounds.intersect(*previous);
                if shared.width() > 3. && shared.height() > 3. {
                    panic!("OVERLAP {name} {i} {size:?} {other:?} {value:?}");
                }
            }
            labels.push((bounds, value));
        }
    }
}
#[test]
fn preview() {
    let Ok(path) = std::env::var("VECTRA_TEST_RENDER") else {
        return;
    };
    for small in [true, false] {
        let mut a = mock();
        let ctx = a.a.ctx.clone();
        a.p.compact = small;
        let size = if small {
            vec2(476., 300.)
        } else {
            if std::env::var_os("VECTRA_TEST_EN").is_some() {
                vec2(965., 659.)
            } else {
                vec2(980., 660.)
            }
        };
        // "820x480" renders that size in the mode it belongs to.
        let size = match std::env::var("QUANT_PREVIEW_SIZE") {
            Ok(s) => {
                let (w, h) = s.split_once('x').unwrap();
                let s = vec2(w.parse().unwrap(), h.parse().unwrap());
                if (s.x < resize::NARROW) != small {
                    continue;
                }
                s
            }
            Err(_) => size,
        };
        if std::env::var_os("VECTRA_TEST_EN").is_some() {
            a.p.en = true;
            a.items = catalog(true);
        }
        a.auto = true;
        a.a.hub.ready_for_preview();
        a.p.record.keys[2] = "Semicolon".into();
        a.record.draft = a.p.record.clone();
        let mut tex = HashMap::<TextureId, ColorImage>::new();
        for (name, tab) in [
            ("tools", 0),
            ("search", 0),
            ("query", 0),
            ("empty", 0),
            ("capture", 0),
            ("clips", 3),
            ("audio", 2),
            ("video", 1),
            ("keys", 4),
            ("activity", 0),
            ("settings", 0),
            ("look", 0),
            ("screenshot", 0),
            ("tool", 0),
            ("file", 0),
            ("clicker", 0),
            ("pick", 0),
            ("points", 0),
            ("clicksettings", 0),
            ("rgb", 0),
            ("profiles", 0),
            ("report", 0),
            ("library", 0),
            ("selected", 0),
            ("tabs", 0),
            ("manytabs", 0),
            ("confirm", 0),
            ("rename", 0),
            ("player", 0),
            #[cfg(target_os = "macos")]
            ("trim", 0),
            ("notice", 0),
            ("converter", 0),
            ("online", 0),
            ("platforms", 0),
            ("contrast", 0),
            ("password", 0),
            ("timer", 0),
            ("watch", 0),
            ("sample", 0),
            ("frame", 0),
            ("units", 0),
            ("case", 0),
            ("finder", 0),
            ("display", 0),
            ("mixer", 0),
            ("mic", 0),
            ("boost", 0),
            ("high", 0),
            ("listen", 0),
            ("monitor", 0),
            ("phone", 0),
            ("sharing", 0),
            ("voice", 0),
            #[cfg(target_os = "macos")]
            ("voicelive", 0),
            ("wifimic", 0),
            ("wificam", 0),
            ("touchpad", 0),
            ("clipboard", 0),
            ("second", 0),
            ("ocr", 0),
            ("translate", 0),
            ("disk", 0),
            ("uninstall", 0),
            ("disklist", 0),
            ("area", 0),
            ("region", 0),
            ("reply", 0),
            ("shot", 0),
            ("pairing", 0),
            ("clipping", 0),
            ("narration", 0),
            ("instagramvideo", 0),
            ("instagramaudio", 0),
            ("fit", 0),
            ("voicesplit", 0),
            ("reframe", 0),
            ("duplicate", 0),
            ("restore", 0),
            ("limiter", 0),
            ("netcheck", 0),
            ("symbols", 0),
            ("cover", 0),
            ("netrun", 0),
            ("paper", 0),
            ("downloads", 0),
            ("hello", 0),
            ("updated", 0),
            ("link", 0),
            ("sorter", 0),
            ("rules", 0),
            ("editrule", 0),
            ("review", 0),
            ("hover", 0),
            ("welcome", 0),
            ("guide1", 0),
            ("guide2", 0),
            ("guide3", 0),
            #[cfg(target_os = "macos")]
            ("guide4", 0),
            ("recording_status", 0),
        ] {
            if let Ok(filter) = std::env::var("QUANT_PREVIEWS")
                && !filter.split(',').any(|item| item == name) {
                continue;
            }
            if name != "tools" && std::env::var_os("QUANT_MENU_ONLY").is_some() {
                continue;
            }
            a.guide = Default::default();
            if name == "welcome" || name.starts_with("guide") {
                a.guide.start();
                a.guide.step = name.chars().last().unwrap().to_digit(10).unwrap_or(0) as usize;
                a.guide.started = Some(ctx.input(|i| i.time) - 1.);
            }
            if name == "recording_status" {
                a.a.hub.recording_for_preview();
            }
            a.page = if a.guide.open || matches!(name, "hover" | "recording_status") {
                "tools"
            } else if name == "keys" {
                "settings"
            } else if name == "clips" {
                "clipping"
            } else if tab != 0 {
                "capture"
            } else if matches!(
                name,
                "file"
                    | "clicker"
                    | "pick"
                    | "points"
                    | "clicksettings"
                    | "rgb"
                    | "profiles"
                    | "converter"
                    | "online"
                    | "contrast"
                    | "password"
                    | "timer"
                    | "watch"
                    | "sample"
                    | "frame"
                    | "units"
                    | "case"
                    | "finder"
                    | "display"
                    | "mixer"
                    | "mic"
                    | "boost"
                    | "high"
                    | "listen"
                    | "monitor"
                    | "phone"
                    | "sharing"
                    | "voice"
                    | "voicelive"
                    | "narration"
                    | "instagramvideo"
                    | "instagramaudio"
                    | "fit" | "voicesplit" | "reframe" | "duplicate" | "restore" | "limiter" | "downloads" | "netcheck" | "netrun" | "paper" | "symbols" | "cover"
                    | "wifimic"
                    | "wificam"
                    | "touchpad"
                    | "clipboard"
                    | "second"
                    | "ocr"
                    | "translate"
                    | "region"
                    | "disk"
                    | "uninstall"
                    | "disklist"
                    | "area"
                    | "reply"
                    | "shot"
                    | "pairing"
                    | "link"
                    | "sorter"
                    | "rules"
                    | "editrule"
                    | "review"
            ) {
                "tool"
            } else {
                name
            }
            .to_owned();
            a.p.category = usize::from(name == "platforms");
            if name == "platforms" { a.page = "tools".into(); }
            a.searching = matches!(name, "search" | "query" | "empty");
            if a.searching {
                a.page = "tools".into();
                ctx.memory_mut(|m| m.request_focus(Id::new("tool-search")));
            }
            a.search = match name {
                "query" => "video",
                "empty" => "xyzabc",
                _ => "",
            }
            .into();
            a.record.keys_page = name == "keys";
            a.record.look_page = name == "look";
            if name == "look" {
                a.page = "settings".into();
            }
            a.record.status_page = name == "activity";
            if a.record.status_page {
                a.page = "settings".into();
            }
            a.record.tab = tab;
            a.selected = match name {
                "file" => 20,
                "clicker" | "pick" | "points" | "clicksettings" => 1,
                "rgb" | "profiles" => 65,
                "converter" => 8,
                "online" => 9,
                "contrast" => 5,
                "password" => 56,
                "timer" => 63,
                "watch" => 62,
                "sample" => 2,
                "frame" => 17,
                "units" => 60,
                "case" => 51,
                "finder" => 2,
                "display" => 65,
                "mixer" => 66,
                "mic" | "boost" | "high" | "listen" | "monitor" => 67,
                "phone" | "sharing" => 68,
                "voice" | "voicelive" => 72,
                "narration" => 83,
                "instagramvideo" => 84,
                "instagramaudio" => 85,
                "fit" => 86,
                "voicesplit" => 87,
                "reframe" => 88,
                "duplicate" => 89,
                "restore" => 90,
                "limiter" | "downloads" => 91,
                "screenshot" => 98,
                "netcheck" | "netrun" => 99,
                "paper" => 100,
                "symbols" => 101,
                "cover" => 102,
                "wifimic" => 73,
                "wificam" => 74,
                "touchpad" => 75,
                "clipboard" => 76,
                "second" => 77,
                "ocr" => 78,
                "disk" | "disklist" => 81,
                "uninstall" => 82,
                "translate" | "area" | "region" | "reply" | "shot" => 80,
                "pairing" => 77,
                "link" => 69,
                "sorter" | "rules" | "editrule" | "review" => 70,
                _ => 61,
            };
            a.limiter.demo(name == "downloads");
            #[cfg(target_os = "macos")]
            a.voice.demo(name == "voicelive");
            if name == "limiter" { a.limiter.preview_traffic(); }
            if name.starts_with("net") { a.netcheck.demo(name == "netrun"); }
            a.mixer.stop_listening();
            a.hello = name == "hello";
            a.updates.updated = name == "updated";
            if name == "high" {
                a.mixer.high_example();
            }
            if name == "boost" {
                a.mixer.draft_example();
            }
            if name == "listen" || name == "monitor" {
                a.mixer.listen_tab(name == "monitor");
            }
            a.phone.demo(name == "sharing");
            a.suite.demo(name, &mut a.p.suite);
            a.connect.demo = name == "pairing";
            a.vision.demo(&ctx, name);
            a.storage.demo(name);
            a.sorter.demo(name, a.p.en);
            a.tool = Default::default();
            a.display.tab = match name {
                "rgb" => 1,
                "profiles" => 2,
                _ => 0,
            };
            a.p.display.presets = vec![("Example".into(), Default::default())];
            a.click_session = clicker::Session {
                picking: name == "pick",
                tab: usize::from(name == "clicksettings"),
                ..Default::default()
            };
            a.p.plan.points = if matches!(name, "pick" | "points" | "clicksettings") {
                vec![
                    clicker::Point {
                        x: 218,
                        y: 782,
                        delay: 125,
                        button: None,
                    },
                    clicker::Point {
                        x: -1410,
                        y: 1063,
                        delay: 250,
                        button: Some(clicker::Button::Right),
                    },
                ]
            } else {
                vec![]
            };
            if name == "sample" {
                a.tool.sample(&ctx);
            }
            a.tabs = Default::default();
            if matches!(name, "tabs" | "manytabs") {
                let ids = ["convert", "json", "palette", "ocr", "qr", "case", "count", "units"];
                for id in &ids[..if name == "tabs" { 3 } else { 8 }] {
                    let i = a.items.iter().position(|t| t["id"] == *id).unwrap();
                    a.tabs.adding = true;
                    a.open_tool(i);
                }
            }
            a.delete = None;
            a.preview = None;
            a.files = Default::default();
            a.notice.clear();
            if matches!(name, "library" | "selected" | "confirm" | "rename" | "player" | "trim" | "notice") {
                a.page = "library".into();
                if name == "confirm" {
                    a.delete = Some(0)
                }
                if name == "rename" {
                    a.files.rename = Some((0, "Clip 001".into()))
                }
                if matches!(name, "player" | "trim") {
                    a.preview = Some(media::Preview::demo());
                    #[cfg(target_os = "macos")]
                    {
                        a.preview.as_mut().unwrap().trim = name == "trim";
                    }
                }
                if name == "notice" {
                    a.notice = record::message(a.p.en, "missing")
                }
                a.lib = ["Clip 001.mp4","Long example of a clip filename to test truncation and spacing 2026-12-12 21-45.mp4"].into_iter().map(|name|engine::Entry { name:name.into(),path:Default::default(),size:15728640,modified:1797246000000,kind:"video"}).collect();
                if name == "selected" {
                    a.lib[1].path = "b.mp4".into();
                    a.files.picked.insert(a.lib[1].path.clone());
                }
                if name == "library" {
                    a.lib[0].kind = "clip";
                    a.files.sample_video(&ctx, &a.lib);
                }
            }
            if name == "paper" { a.tool.files = vec!["Scan 2026.pdf".into()]; }
            for _ in 0..3 {
                let f = ctx.run(
                    RawInput {
                        screen_rect: Some(Rect::from_min_size(Pos2::ZERO, size)),
                        events: vec![eframe::egui::Event::PointerMoved(if name == "search" {
                            pos2(size.x - 25., 25.)
                        } else if name == "hover" {
                            if small {
                                pos2(210., 100.)
                            } else {
                                pos2(265., 160.)
                            }
                        } else {
                            pos2(1., 1.)
                        })],
                        predicted_dt: 0.14,
                        ..Default::default()
                    },
                    |ctx| {
                        a.draw(ctx);
                        if name == "updated" {
                            a.updates.tick(ctx, a.p.en, false, false);
                        }
                    },
                );
                // The update notice is a modal over the page.
                if name != "updated" {
                    label_audit(&f, name, a.selected, size);
                }
                let img = raster(&ctx, f, size, &mut tex);
                img.save(Path::new(&path).join(format!("{name}-{small}.png")))
                    .unwrap();
            }
        }
    }
}
#[test]
fn navigation_without_window() {
    let mut a = mock();
    a.p.free_size = false;
    let ctx = a.a.ctx.clone();
    let frame = |app: &mut App, p: Option<(f32, f32, bool)>| {
        let mut input = RawInput {
            screen_rect: Some(Rect::from_min_size(Pos2::ZERO, vec2(476., 300.))),
            ..Default::default()
        };
        if let Some((x, y, pressed)) = p {
            let pos = pos2(x, y);
            input.events = vec![
                eframe::egui::Event::PointerMoved(pos),
                eframe::egui::Event::PointerButton {
                    pos,
                    button: PointerButton::Primary,
                    pressed,
                    modifiers: Default::default(),
                },
            ]
        }
        let _ = ctx.run(input, |ctx| app.draw(ctx));
    };
    frame(&mut a, None);
    let click = |app: &mut App, x, y| {
        frame(app, Some((x, y, true)));
        frame(app, Some((x, y, false)));
        frame(app, None);
    };
    click(&mut a, 446., 97.);
    assert!(a.p.favs.contains("capture"));
    click(&mut a, 58., 87.);
    assert_eq!(a.page, "favorites");
    click(&mut a, 55., 56.);
    assert_eq!(a.page, "tools");
    click(&mut a, 52., 277.);
    assert_eq!(a.page, "tools");
    assert!(a.p.en);
    click(&mut a, 52., 277.);
    assert!(!a.p.en);
    click(&mut a, 55., 56.);
    click(&mut a, 235., 60.);
    assert_eq!(a.p.category, 1);
    for (index, site) in [
        "yt", "tiktok", "twitch", "kick", "instagram", "streamable", "dailymotion", "twitter",
    ].iter().enumerate() {
        click(&mut a, 180. + (index % 4) as f32 * 81., 98. + (index / 4) as f32 * 48.);
        assert_eq!(a.p.group, index);
        for (mode, y) in [("video", 194.), ("audio", 239.)] {
            click(&mut a, 216., y);
            assert_eq!(a.page, "tool");
            assert_eq!(a.items[a.selected]["id"], format!("{site}{mode}"));
            click(&mut a, 150., 20.);
            assert_eq!(a.page, "tools");
        }
    }
    click(&mut a, 180., 98.);
    click(&mut a, 216., 194.);
    assert_eq!(a.page, "tool");
    assert_eq!(a.items[a.selected]["id"], "ytvideo");
    click(&mut a, 150., 20.);
    assert_eq!(a.page, "tools");
    click(&mut a, 52., 219.);
    assert_eq!(a.page, "settings");
    assert!(a.p.resume[1]);
    click(&mut a, 446., 263.);
    assert!(!a.p.resume[1]);
    click(&mut a, 202., 263.);
    assert!(a.p.resume[1]);
    a.page = "clipping".into();
    frame(&mut a, None);
    click(&mut a, 420., 60.);
    assert_eq!(a.record.tab, 3);
    click(&mut a, 431., 99.);
    assert_eq!(a.record.draft.seconds, 120);
    assert_eq!(a.p.record.seconds, 120);
    assert!(!a.record.clip_advanced);
    assert!(a.p.record.eco_replay);
    frame(&mut a, None);
    click(&mut a, 388., 18.);
    assert!(!a.p.compact);
}
#[test]
fn stale_window_cannot_restart_monitor_capture() {
    let mut app = mock();
    app.p.record.window = 123;
    *app.a.intent.lock().unwrap() = [true, true];
    app.setup();
    assert!(app.record.needs_source);
    assert!(!app.a.hub.active());
}

#[test]
#[cfg(target_os = "macos")]
fn a_tool_closes_to_the_list_it_was_opened_from() {
    let mut a = mock();
    for list in ["favorites", "tools"] {
        a.go(list);
        a.open_tool(0);
        a.go_back();
        assert_eq!(a.page, list);
    }
    // Leaving the favorites themselves still leads to the tools.
    a.go("favorites");
    a.go_back();
    assert_eq!(a.page, "tools");
}
#[test]
fn search_input_navigation_and_clear() {
    use eframe::egui::Event as E;
    let key = |key, modifiers| E::Key {
        key,
        modifiers,
        physical_key: Some(key),
        pressed: true,
        repeat: false,
    };
    for (small, size, lens, clear, back) in [
        (true, vec2(476., 300.), 329., 350., 151.),
        (false, vec2(980., 660.), 672., 676., 225.),
    ] {
        let mut a = mock();
        a.p.free_size = false;
        a.p.compact = small;
        let ctx = a.a.ctx.clone();
        let frame = |app: &mut App, events: Vec<E>| {
            let input = RawInput {
                screen_rect: Some(Rect::from_min_size(Pos2::ZERO, size)),
                events,
                ..Default::default()
            };
            let _ = ctx.run(input, |ctx| app.draw(ctx));
        };
        let click = |app: &mut App, x: f32, y: f32| {
            let pos = pos2(x, y);
            for pressed in [true, false] {
                frame(
                    app,
                    vec![
                        E::PointerMoved(pos),
                        E::PointerButton {
                            pos,
                            button: PointerButton::Primary,
                            pressed,
                            modifiers: Default::default(),
                        },
                    ],
                );
            }
            frame(app, vec![]);
        };
        let y = if small { 22. } else { 40. };
        frame(&mut a, vec![]);
        click(&mut a, lens, y);
        assert!(a.searching);
        frame(&mut a, vec![E::Text("abc".into())]);
        assert_eq!(a.search, "abc");
        click(&mut a, clear, y);
        assert!(a.searching && a.search.is_empty());
        frame(&mut a, vec![E::Text("abc".into())]);
        assert_eq!(a.search, "abc");
        frame(&mut a, vec![key(Key::K, layout::CMD)]);
        frame(&mut a, vec![E::Text("procenta".into())]);
        assert_eq!(a.search, "procenta");
        frame(&mut a, vec![key(Key::Enter, Modifiers::NONE)]);
        assert_eq!(a.page, "tool");
        assert_eq!(a.items[a.selected]["id"], "percent");
        if cfg!(target_os = "macos") {
            frame(&mut a, vec![key(Key::Escape, Modifiers::NONE)]);
            assert!(a.page == "tools" && a.searching && a.search == "procenta");
            frame(&mut a, vec![key(Key::Enter, Modifiers::NONE)]);
            frame(&mut a, vec![]);
            click(&mut a, back, y);
            assert!(a.page == "tools" && a.searching && a.search == "procenta");
            frame(&mut a, vec![key(Key::Enter, Modifiers::NONE)]);
        }
        frame(&mut a, vec![key(Key::K, layout::CMD)]);
        frame(&mut a, vec![E::Text("neexistujici".into())]);
        frame(&mut a, vec![key(Key::Enter, Modifiers::NONE)]);
        assert!(a.searching);
        frame(&mut a, vec![key(Key::Escape, Modifiers::NONE)]);
        assert!(!a.searching && a.search.is_empty());
        frame(&mut a, vec![]);
        if !small {
            click(&mut a, 347., 247.);
            assert_eq!(a.items[a.selected]["id"], "narration");
            assert_eq!(a.page, "tool");
        }
    }
}
#[test]
fn czech_search_matches_all_terms() {
    let tools = catalog(false);
    assert!(super::layout::matches_query(&tools[0], "zaznam zvuk"));
    assert!(!super::layout::matches_query(&tools[0], "zaznam hesla"));
}
#[test]
fn search_cards_and_scrollbar_keep_their_space() {
    use eframe::egui::{Event as E, epaint::Shape};
    for (small, size, top) in [
        (true, vec2(476., 300.), 45.),
        (false, vec2(965., 659.), 81.),
    ] {
        let mut a = mock();
        a.p.compact = small;
        a.searching = true;
        let ctx = a.a.ctx.clone();
        let render = |app: &mut App, events: Vec<E>| {
            let f = ctx.run(
                RawInput {
                    screen_rect: Some(Rect::from_min_size(Pos2::ZERO, size)),
                    events,
                    predicted_dt: 0.1,
                    ..Default::default()
                },
                |ctx| app.draw(ctx),
            );
            let mut y = None;
            let mut handle = None;
            for op in f.shapes {
                match op.shape {
                    Shape::Text(sh) if sh.galley.text() == "Nahrávání" => {
                        y = Some(sh.pos.y);
                    }
                    Shape::Rect(sh)
                        if sh.rect.right() >= size.x - resize::EDGE as f32
                            && sh.rect.width() < 9.
                            && sh.rect.height() >= 22. =>
                    {
                        handle = Some(sh.rect)
                    }
                    _ => {}
                }
            }
            (y, handle)
        };
        render(&mut a, vec![]);
        let (first, handle) = render(&mut a, vec![]);
        let handle = handle.expect("scrollbar in outer gutter");
        assert!(first.unwrap() > top);
        let pos = handle.center();
        let btn = |pos, pressed| E::PointerButton {
            pos,
            button: PointerButton::Primary,
            pressed,
            modifiers: Default::default(),
        };
        render(&mut a, vec![E::PointerMoved(pos), btn(pos, true)]);
        let end = pos2(pos.x, size.y - 25.);
        render(&mut a, vec![E::PointerMoved(end)]);
        render(&mut a, vec![btn(end, false)]);
        let scrolled = render(&mut a, vec![]);
        assert!(scrolled.0.is_none());
        a.search = "zaznam zvuk".into();
        let reset = render(&mut a, vec![]);
        assert_eq!(reset.0, first);
    }
}

fn pointer_frame(app: &mut App, pt: Pos2, pressed: Option<bool>) -> FullOutput {
    use eframe::egui::Event as E;
    let size = if app.p.compact {
        vec2(476., 300.)
    } else {
        vec2(980., 660.)
    };
    let mut events = vec![E::PointerMoved(pt)];
    if let Some(pressed) = pressed {
        events.push(E::PointerButton {
            pos: pt,
            button: PointerButton::Primary,
            pressed,
            modifiers: Default::default(),
        });
    }
    app.a.ctx.clone().run(
        RawInput {
            screen_rect: Some(Rect::from_min_size(Pos2::ZERO, size)),
            events,
            predicted_dt: 0.1,
            ..Default::default()
        },
        |ctx| app.draw(ctx),
    )
}
fn hover_texts(app: &mut App, pt: Pos2, frames: usize) -> Vec<String> {
    for _ in 1..frames {
        pointer_frame(app, pt, None);
    }
    pointer_frame(app, pt, None)
        .shapes
        .into_iter()
        .filter_map(|s| match s.shape {
            Shape::Text(t) => Some(t.galley.text().to_owned()),
            _ => None,
        })
        .collect()
}
#[test]
fn windows_light_mode_keeps_the_dark_look() {
    use eframe::egui::Theme;
    for system in [Theme::Light, Theme::Dark] {
        let ctx = Context::default();
        layout::theme(&ctx);
        look::apply(&ctx, &Default::default(), 0);
        // Windows reports its theme only with the first frame.
        let _ = ctx.run(
            RawInput {
                system_theme: Some(system),
                ..Default::default()
            },
            |_| {},
        );
        let style = ctx.style();
        let v = &style.visuals;
        assert!(v.dark_mode, "{system:?}");
        assert_eq!(v.panel_fill, layout::BG);
        for w in [
            &v.widgets.inactive,
            &v.widgets.hovered,
            &v.widgets.active,
            &v.widgets.open,
        ] {
            // Labels are nearly white, so every button must stay dark.
            assert!(w.weak_bg_fill.r() < 60, "{system:?} {:?}", w.weak_bg_fill);
        }
        assert_eq!(style.animation_time, layout::MOTION);
    }
}
#[test]
fn no_repeated_tooltips_on_visible_text() {
    for small in [true, false] {
        let mut a = mock();
        a.p.compact = small;
        let idle = pos2(1., 1.);
        let baseline = hover_texts(&mut a, idle, 4);
        for p in if small {
            [
                pos2(176., 22.),
                pos2(271., 23.),
                pos2(449., 100.),
                pos2(232., 108.),
            ]
        } else {
            [
                pos2(270., 40.),
                pos2(450., 40.),
                pos2(432., 157.),
                pos2(252., 228.),
            ]
        } {
            assert_eq!(baseline, hover_texts(&mut a, p, 15), "extra text at {p:?}");
        }
        let flag = if small {
            pos2(417., 100.)
        } else {
            pos2(514., 157.)
        };
        assert_eq!(baseline, hover_texts(&mut a, flag, 3));
        assert!(
            hover_texts(&mut a, flag, 14)
                .iter()
                .any(|s| s == "Nahlásit chybu")
        );
        a.p.notes.insert("capture".to_string(), "test".to_string());
        assert!(
            hover_texts(&mut a, flag, 16)
                .iter()
                .any(|s| s == "Upravit poznámku")
        );
        a.page = "settings".into();
        a.p.folder = "C:/Clips".into();
        let base = hover_texts(&mut a, idle, 4);
        let path = if small {
            pos2(168., 147.)
        } else {
            pos2(265., 260.)
        };
        assert_eq!(base, hover_texts(&mut a, path, 15));
        a.page = "library".into();
        a.lib = vec![engine::Entry {
            name: "Clip 1.mp4".into(),
            kind: "video",
            path: Default::default(),
            size: 5,
            modified: 0,
        }];
        let base = hover_texts(&mut a, idle, 4);
        let file = if small {
            pos2(181., 94.)
        } else {
            pos2(278., 146.)
        };
        assert_eq!(base, hover_texts(&mut a, file, 15));
        let bin = if small {
            pos2(438., 153.)
        } else {
            pos2(928., 157.)
        };
        assert_eq!(base, hover_texts(&mut a, bin, 4));
        assert!(
            hover_texts(&mut a, bin, 12)
                .iter()
                .any(|s| s.contains("koše"))
        );
        assert_eq!(base, hover_texts(&mut a, idle, 4));
        let long_name = "Long clip title ".repeat(14) + "end.mp4";
        a.lib[0].name = long_name.clone();
        let short = hover_texts(&mut a, file, 3);
        let full = hover_texts(&mut a, file, 14);
        assert_eq!(
            short.iter().filter(|s| **s == long_name).count() + 1,
            full.iter().filter(|s| **s == long_name).count()
        );
        assert!(a.delete.is_none());
        pointer_frame(&mut a, bin, Some(true));
        pointer_frame(&mut a, bin, Some(false));
        assert_eq!(a.delete, Some(0));
        assert_eq!(a.lib.len(), 1);
    }
}
#[test]
fn card_actions_do_not_activate_the_underlying_tool() {
    for small in [true, false] {
        let mut a = mock();
        a.p.compact = small;
        let star = if small {
            pos2(450., 100.)
        } else {
            pos2(551., 167.)
        };
        let badge = if small {
            pos2(413., 100.)
        } else {
            pos2(514., 157.)
        };
        for p in [star, badge] {
            pointer_frame(&mut a, p, None);
            pointer_frame(&mut a, p, Some(true));
            pointer_frame(&mut a, p, Some(false));
            assert!(a.p.favs.contains("capture"));
            assert_eq!(a.page, if p == star { "tools" } else { "report" });
        }
    }
}

#[test]
fn public_report_uses_only_the_selected_draft() {
    for small in [true, false] {
        let mut a = mock();
        a.p.compact = small;
        a.go("report");
        a.p.notes.insert("capture".into(), "PRIVATE_NOTE".into());
        let field = if small { pos2(170., 179.) } else { pos2(300., 245.) };
        pointer_frame(&mut a, field, None);
        pointer_frame(&mut a, field, None);
        pointer_frame(&mut a, field, Some(true));
        pointer_frame(&mut a, field, Some(false));
        let out = a.a.ctx.clone().run(
            RawInput {
                events: vec![eframe::egui::Event::Text("GPU_TEST".into())],
                ..Default::default()
            },
            |ctx| a.draw(ctx),
        );
        let send = out.shapes.iter().find_map(|s| match &s.shape {
            Shape::Text(t) if t.galley.text() == "Pokračovat na GitHub" => {
                Some(t.pos + t.galley.size() / 2.)
            }
            _ => None,
        }).unwrap();
        pointer_frame(&mut a, send, None);
        pointer_frame(&mut a, send, Some(true));
        let out = pointer_frame(&mut a, send, Some(false));
        let link = out.platform_output.commands.iter().find_map(|cmd| match cmd {
            OutputCommand::OpenUrl(open) => Some(&open.url),
            _ => None,
        }).expect("GitHub draft");
        assert!(link.starts_with("https://github.com/noqter/QUANT/issues/new?"));
        assert!(link.contains("GPU_TEST") && link.contains("capture"));
        assert!(!link.contains("PRIVATE_NOTE"));
        assert_eq!(a.p.notes["capture"], "PRIVATE_NOTE");
    }
}

#[test]
fn ready_clip_saves_in_one_click() {
    for small in [true, false] {
        let mut a = mock();
        a.p.compact = small;
        a.page = "clipping".into();
        a.a.hub.ready_for_preview();
        let pt = if small {
            pos2(211., 175.)
        } else {
            pos2(340., 269.)
        };
        let shown = hover_texts(&mut a, pt, 4);
        assert!(
            shown.iter().any(|s| s == "Uložit posledních 30 s"),
            "{shown:?}"
        );
        assert!(!shown.iter().any(|s| s.contains("NVENC")));
        pointer_frame(&mut a, pt, Some(true));
        pointer_frame(&mut a, pt, Some(false));
        assert_eq!(a.a.hub.view().saving, 1, "{small}");
        assert!(!a.a.hub.view().recording);
    }
}

#[test]
fn tool_tabs_keep_their_own_work() {
    use eframe::egui::Event as E;
    for small in [true, false] {
        let mut a = mock();
        a.p.free_size = false;
        a.p.compact = small;
        let size = if small { vec2(476., 300.) } else { vec2(980., 660.) };
        let frame = |a: &mut App, events: Vec<E>, modifiers: Modifiers| {
            let input = RawInput {
                screen_rect: Some(Rect::from_min_size(Pos2::ZERO, size)),
                events,
                modifiers,
                predicted_dt: 0.1,
                ..Default::default()
            };
            a.a.ctx.clone().run(input, |ctx| a.draw(ctx))
        };
        let key = |a: &mut App, key, modifiers| {
            let press = E::Key { key, physical_key: None, pressed: true, repeat: false, modifiers };
            frame(a, vec![press], modifiers);
        };
        let ctrl = Modifiers::CTRL | Modifiers::COMMAND;
        let find = |a: &App, id: &str| a.items.iter().position(|t| t["id"] == id).unwrap();
        let (json, case, count) = (find(&a, "json"), find(&a, "case"), find(&a, "count"));

        // Without tabs a tool replaces the previous one and starts empty, as before.
        a.open_tool(json);
        *a.tool.text() = "old".into();
        a.open_tool(case);
        a.open_tool(json);
        assert_eq!((a.tabs.tools(), a.tool.text().as_str()), (vec![json], ""));

        frame(&mut a, vec![], Modifiers::NONE);
        *a.tool.text() = "one".into();
        let (go, wait) = mpsc::channel::<()>();
        a.work(move |_| {
            wait.recv().unwrap();
            (vec!["one.png".into()], String::new())
        });
        assert!(a.busy);
        key(&mut a, Key::T, ctrl);
        assert_eq!(a.page, "tools");
        a.open_tool(case);
        assert_eq!(a.tabs.tools(), [json, case]);
        assert!(!a.busy && a.tabs.busy() && a.tool.text().is_empty());
        frame(&mut a, vec![], Modifiers::NONE);
        *a.tool.text() = "two".into();
        // The job ends in the tab that started it.
        go.send(()).unwrap();
        let now = Instant::now();
        while a.tabs.busy() && now.elapsed() < Duration::from_secs(5) {
            std::thread::sleep(Duration::from_millis(5));
            a.events();
        }
        assert!(a.paths.is_empty() && a.files.feedback.is_none());
        key(&mut a, Key::Tab, ctrl);
        assert_eq!((a.selected, a.tool.text().as_str()), (json, "one"));
        assert_eq!(a.paths, [PathBuf::from("one.png")]);

        // An open tool is shown, not opened again.
        a.new_tab();
        a.open_tool(case);
        assert_eq!((a.tabs.tools(), a.tool.text().as_str()), (vec![json, case], "two"));
        a.new_tab();
        a.open_tool(count);
        frame(&mut a, vec![], Modifiers::NONE);
        *a.tool.text() = "three".into();
        a.go("library");
        key(&mut a, Key::Tab, ctrl);
        assert_eq!((a.page.as_str(), a.selected), ("tool", json));

        // Drag the first tab to the end.
        let top = if small { 45. } else { 81. } + 14.;
        let left = if small { 150. } else { 240. };
        let button = |pos, pressed| E::PointerButton {
            pos, button: PointerButton::Primary, pressed, modifiers: Modifiers::NONE,
        };
        let at = pos2(left, top);
        let end = pos2(size.x - 60., top);
        frame(&mut a, vec![E::PointerMoved(at)], Modifiers::NONE);
        frame(&mut a, vec![button(at, true)], Modifiers::NONE);
        frame(&mut a, vec![E::PointerMoved(end)], Modifiers::NONE);
        frame(&mut a, vec![button(end, false)], Modifiers::NONE);
        assert_eq!((a.tabs.tools(), a.tabs.active()), (vec![case, count, json], 2));
        assert_eq!(a.tool.text(), "one");

        // Closing cancels the job of that tab only and shows a neighbour.
        a.work(|cancel| {
            while !cancel.load(SeqCst) {
                std::thread::sleep(Duration::from_millis(5));
            }
            (vec!["late.png".into()], "Zrušeno".into())
        });
        let cancel = a.cancel.clone();
        key(&mut a, Key::W, ctrl);
        assert!(cancel.load(SeqCst) && !a.busy && !a.cancel.load(SeqCst));
        assert_eq!((a.selected, a.tool.text().as_str()), (count, "three"));
        std::thread::sleep(Duration::from_millis(50));
        a.events();
        assert!(a.paths.is_empty() && a.notice.is_empty());
        key(&mut a, Key::W, ctrl);
        assert_eq!((a.tabs.tools(), a.tool.text().as_str()), (vec![case], "two"));
        assert!(!a.tabs.visible());

        // There is always room for the names or icons, and an end.
        for i in 0..20 {
            a.new_tab();
            a.open_tool(i);
            frame(&mut a, vec![], Modifiers::NONE);
        }
        assert_eq!(a.tabs.tools().len(), 8);
        assert!(a.notice.contains("8 karet"));
    }
}

#[test]
fn header_plus_opens_a_second_tab() {
    use eframe::egui::Event;
    let mut a = mock();
    a.p.free_size = false;
    a.p.compact = false;
    a.open_tool(0);
    let frame = |a: &mut App, events| {
        let input = RawInput {
            screen_rect: Some(Rect::from_min_size(Pos2::ZERO, vec2(980., 660.))),
            events,
            ..Default::default()
        };
        let _ = a.a.ctx.clone().run(input, |ctx| a.draw(ctx));
    };
    frame(&mut a, vec![]);
    let plus = a.a.ctx.read_response(Id::new("header-new-tab")).unwrap();
    let pos = plus.rect.center();
    let button = |pressed| Event::PointerButton {
        pos,
        button: PointerButton::Primary,
        pressed,
        modifiers: Modifiers::NONE,
    };
    frame(&mut a, vec![Event::PointerMoved(pos)]);
    frame(&mut a, vec![button(true)]);
    frame(&mut a, vec![button(false)]);
    assert_eq!(a.page, "tools");
    assert!(a.tabs.adding);
    a.open_tool(1);
    assert_eq!(a.tabs.tools(), [0, 1]);
}

#[test]
fn library_refresh_respects_active_file_and_fullscreen() {
    let tmp = tempfile::tempdir().unwrap();
    let first = tmp.path().join("first.mp4");
    fs::write(&first, b"example").unwrap();
    let mut a = mock();
    a.p.folder = tmp.path().to_owned();
    a.p.compact = true;
    a.go("library");
    let pt = pos2(5., 5.);
    for _ in 0..3 {
        pointer_frame(&mut a, pt, None);
    }
    a.delete = Some(0);
    let next = tmp.path().join("second.mp4");
    fs::write(&next, b"example").unwrap();
    a.a.emit("capture-saved", &next).unwrap();
    a.events();
    pointer_frame(&mut a, pt, None);
    assert_eq!(a.lib.len(), 1);
    assert_eq!(a.lib[a.delete.unwrap()].path, first);
    a.cancel_file_edit();
    pointer_frame(&mut a, pt, None);
    assert_eq!(a.lib.len(), 2);
    a.preview = Some(media::Preview::demo());
    let click = |a: &mut App, p| {
        pointer_frame(a, p, None);
        pointer_frame(a, p, Some(true));
        pointer_frame(a, p, Some(false))
    };
    let out = click(&mut a, pos2(451., 278.));
    assert!(
        out.viewport_output
            .values()
            .flat_map(|v| &v.commands)
            .any(|c| matches!(c, ViewportCommand::Fullscreen(true)))
    );
    click(&mut a, pos2(5., 105.));
    assert!(a.preview.is_some());
    let out = click(&mut a, pos2(451., 278.));
    assert!(
        out.viewport_output
            .values()
            .flat_map(|v| &v.commands)
            .any(|c| matches!(c, ViewportCommand::Fullscreen(false)))
    );
    click(&mut a, pos2(5., 105.));
    assert!(a.preview.is_none());
    assert!(first.exists() && next.exists());
}

#[test]
fn library_selection_follows_files() {
    use eframe::egui::Event as E;
    for small in [true, false] {
        let tmp = tempfile::tempdir().unwrap();
        for (i, name) in ["d", "c", "b", "a"].iter().enumerate() {
            let file = fs::File::create(tmp.path().join(format!("{name}.mp4"))).unwrap();
            file.set_len(i as u64 + 1).unwrap();
            let time = std::time::SystemTime::now() - Duration::from_secs(60 * i as u64);
            file.set_modified(time).unwrap();
        }
        let mut a = mock();
        a.p.free_size = false;
        a.p.compact = small;
        a.p.folder = tmp.path().to_owned();
        a.go("library");
        // Tall enough to show all four files.
        let size = if small { vec2(560., 760.) } else { vec2(980., 760.) };
        let frame = |a: &mut App, modifiers: Modifiers, events: Vec<E>| {
            let input = RawInput {
                screen_rect: Some(Rect::from_min_size(Pos2::ZERO, size)),
                modifiers,
                events,
                predicted_dt: 0.1,
                ..Default::default()
            };
            a.a.ctx.clone().run(input, |ctx| a.draw(ctx))
        };
        let find = |out: &FullOutput, text: &str| {
            out.shapes.iter().find_map(|s| match &s.shape {
                Shape::Text(t) if t.galley.text() == text => Some(t.pos + t.galley.size() / 2.),
                _ => None,
            })
        };
        let click = |a: &mut App, text: &str, modifiers: Modifiers| {
            let out = frame(a, modifiers, vec![]);
            let pos = find(&out, text).unwrap_or_else(|| panic!("no {text}"));
            for pressed in [true, false] {
                let button = PointerButton::Primary;
                let press = E::PointerButton { pos, button, pressed, modifiers };
                frame(a, modifiers, vec![E::PointerMoved(pos), press]);
            }
        };
        let names = |a: &App| {
            let mut list: Vec<String> = a.files.picked.iter()
                .map(|p| p.file_stem().unwrap().to_string_lossy().into_owned())
                .collect();
            list.sort();
            list.concat()
        };
        frame(&mut a, Modifiers::NONE, vec![]);
        // Newest first: d c b a.
        let ctrl = Modifiers::CTRL | Modifiers::COMMAND;
        click(&mut a, "c.mp4", ctrl);
        assert_eq!(names(&a), "c");
        click(&mut a, "a.mp4", Modifiers::SHIFT);
        assert_eq!(names(&a), "abc");
        click(&mut a, "b.mp4", Modifiers::NONE);
        assert_eq!(names(&a), "ac");
        assert!(a.preview.is_none());
        // A different order and a reload keep the same files.
        a.files.sort_by("name");
        a.library_load();
        frame(&mut a, Modifiers::NONE, vec![]);
        assert_eq!(names(&a), "ac");
        // From b, the last clicked file: a b c d.
        click(&mut a, "d.mp4", Modifiers::SHIFT);
        assert_eq!(names(&a), "bcd");
        let key = |key, modifiers| E::Key { key, physical_key: None, pressed: true, repeat: false, modifiers };
        frame(&mut a, Modifiers::NONE, vec![key(Key::Escape, Modifiers::NONE)]);
        assert_eq!((names(&a).as_str(), a.page.as_str()), ("", "library"));
        frame(&mut a, ctrl, vec![key(Key::A, ctrl)]);
        assert_eq!(names(&a), "abcd");
        // Files hidden by the search are not part of the action.
        a.files.query = "a".into();
        let out = frame(&mut a, Modifiers::NONE, vec![]);
        let bar = if small { "Vybráno: 1" } else { "Vybráno: 1  ·  4.0 B" };
        assert!(find(&out, bar).is_some());
        a.files.query.clear();
        click(&mut a, "d.mp4", Modifiers::NONE);
        let out = frame(&mut a, Modifiers::NONE, vec![]);
        let bar = if small { "Vybráno: 3" } else { "Vybráno: 3  ·  9.0 B" };
        let bar = find(&out, bar).expect("selection bar");
        let right = size.x - if small { 14. } else { 28. } - 6.;
        let bin = pos2(right - if small { 48. } else { 57. }, bar.y);
        for pressed in [true, false] {
            let (button, modifiers) = (PointerButton::Primary, Modifiers::NONE);
            let press = E::PointerButton { pos: bin, button, pressed, modifiers };
            frame(&mut a, modifiers, vec![E::PointerMoved(bin), press]);
        }
        let out = frame(&mut a, Modifiers::NONE, vec![]);
        assert!(find(&out, "Přesunout 3 soubory do koše?").is_some());
        assert_eq!(fs::read_dir(tmp.path()).unwrap().count(), 4);
        click(&mut a, "Do koše", Modifiers::NONE);
        let now = Instant::now();
        while a.files.pending && now.elapsed() < Duration::from_secs(8) {
            std::thread::sleep(Duration::from_millis(20));
            a.events();
        }
        frame(&mut a, Modifiers::NONE, vec![]);
        assert_eq!(a.lib.len(), 1, "{}", a.notice);
        assert_eq!(a.lib[0].name, "d.mp4");
        assert!(a.files.picked.is_empty());
    }
}

#[test]
fn edit_then_recycle_from_compact_library() {
    let tmp = tempfile::tempdir().unwrap();
    let first = tmp.path().join("first.mp4");
    fs::write(&first, b"example").unwrap();
    let mut a = mock();
    a.p.folder = tmp.path().to_owned();
    a.p.compact = true;
    a.go("library");
    let click = |a: &mut App, p| {
        for _ in 0..3 {
            pointer_frame(a, p, None);
        }
        pointer_frame(a, p, Some(true));
        pointer_frame(a, p, Some(false));
    };
    click(&mut a, pos2(327., 151.));
    assert_eq!(a.files.rename.as_ref().unwrap().1, "first");
    a.files.rename.as_mut().unwrap().1 = "Pokus".into();
    click(&mut a, pos2(370., 198.));
    assert_eq!(a.lib[0].name, "Pokus.mp4");
    assert!(!first.exists());
    a.files.feedback = None;
    click(&mut a, pos2(436., 151.));
    assert_eq!(a.delete, Some(0));
    click(&mut a, pos2(210., 203.));
    assert!(a.delete.is_none() && tmp.path().join("Pokus.mp4").exists());
    click(&mut a, pos2(436., 151.));
    click(&mut a, pos2(370., 203.));
    let now = Instant::now();
    while a.files.pending && now.elapsed() < Duration::from_secs(8) {
        std::thread::sleep(Duration::from_millis(20));
        a.events();
    }
    pointer_frame(&mut a, pos2(4., 4.), None);
    assert!(
        a.lib.is_empty() && !tmp.path().join("Pokus.mp4").exists(),
        "{}",
        a.notice
    );
}

#[test]
fn interactive_tools() {
    let mut a = mock();
    a.p.compact = true;
    a.page = "tool".into();
    a.p.en = true;
    a.items = catalog(true);
    let click = |a: &mut App, p| {
        for _ in 0..3 {
            pointer_frame(a, p, None);
        }
        pointer_frame(a, p, Some(true));
        pointer_frame(a, p, Some(false));
    };
    let idle = pos2(1., 1.);
    a.selected = 2;
    a.tool.sample(&a.a.ctx);
    click(&mut a, pos2(240., 133.));
    let shown = hover_texts(&mut a, idle, 3);
    assert!(
        shown.iter().any(|t| t.starts_with('#') && t != "#827DBE"),
        "{shown:?}"
    );
    click(&mut a, pos2(450., 24.));
    assert!(
        hover_texts(&mut a, idle, 3)
            .iter()
            .any(|t| t.contains("drop an image"))
    );
    a.selected = 63;
    click(&mut a, pos2(345., 61.));
    click(&mut a, pos2(217., 251.));
    assert!(hover_texts(&mut a, idle, 3).iter().any(|t| t == "Pause"));
    click(&mut a, pos2(395., 251.));
    assert!(hover_texts(&mut a, idle, 3).iter().any(|t| t == "Start"));
    a.selected = 8;
    a.tool = Default::default();
    click(&mut a, pos2(440., 149.));
    let _ = hover_texts(&mut a, idle, 3);
    let target = pointer_frame(&mut a, idle, None)
        .shapes
        .into_iter()
        .find_map(|s| match s.shape {
            Shape::Text(t) if t.galley.text() == "mkv" => Some(t.pos + t.galley.size() / 2.),
            _ => None,
        })
        .expect("format popup");
    assert!(target.y > 0. && target.y < 300., "{target:?}");
    click(&mut a, target);
    assert_eq!(a.p.options["mega"], "mkv");
}

#[test]
fn pixel_inspector_zoom_pan_and_step() {
    let mut a = mock();
    a.p.compact = true;
    a.page = "tool".into();
    a.selected = 2;
    a.tool.sample(&a.a.ctx);
    let ctx = a.a.ctx.clone();
    let zoom = pos2(450., 218.);
    for _ in 0..3 {
        pointer_frame(&mut a, zoom, None);
    }
    let (xy, scale, _) = a.tool.sample_point();
    pointer_frame(&mut a, zoom, Some(true));
    pointer_frame(&mut a, zoom, Some(false));
    assert!(a.tool.sample_point().1 > scale);
    let center = a.tool.sample_point().2;
    let start = pos2(230., 110.);
    pointer_frame(&mut a, start, None);
    pointer_frame(&mut a, start, Some(true));
    pointer_frame(&mut a, start + vec2(55., 20.), None);
    pointer_frame(&mut a, start + vec2(55., 20.), Some(false));
    assert!(a.tool.sample_point().2.x < center.x);
    assert_eq!(a.tool.sample_point().0, xy);
    let _ = ctx.run(
        RawInput {
            screen_rect: Some(Rect::from_min_size(Pos2::ZERO, vec2(476., 300.))),
            events: vec![eframe::egui::Event::Key {
                key: Key::ArrowRight,
                physical_key: None,
                pressed: true,
                repeat: false,
                modifiers: Default::default(),
            }],
            ..Default::default()
        },
        |ctx| a.draw(ctx),
    );
    assert_eq!(a.tool.sample_point().0, (xy.0 + 1, xy.1));
}

pub(super) fn raster(
    ctx: &Context,
    f: FullOutput,
    size: Vec2,
    tex: &mut HashMap<TextureId, ColorImage>,
) -> image::RgbImage {
    for (id, delta) in f.textures_delta.set {
        let c = match delta.image {
            ImageData::Color(c) => (*c).clone(),
            ImageData::Font(font) => ColorImage {
                size: font.size,
                pixels: font.srgba_pixels(None).collect(),
            },
        };
        if let Some([x, y]) = delta.pos {
            let base = tex.get_mut(&id).unwrap();
            for j in 0..c.height() {
                for i in 0..c.width() {
                    base[(x + i, y + j)] = c[(i, j)]
                }
            }
        } else {
            tex.insert(id, c);
        }
    }
    let mut img = image::RgbImage::new(size.x as _, size.y as _);
    for prim in ctx.tessellate(f.shapes, 1.) {
        let clip = prim.clip_rect;
        let eframe::egui::epaint::Primitive::Mesh(m) = prim.primitive else {
            continue;
        };
        let t = &tex[&m.texture_id];
        for tri in m.indices.chunks_exact(3) {
            let [a, b, c] = [tri[0], tri[1], tri[2]].map(|i| m.vertices[i as usize]);
            let r = Rect::from_two_pos(a.pos, b.pos)
                .union(Rect::from_min_max(c.pos, c.pos))
                .intersect(clip)
                .intersect(Rect::from_min_size(Pos2::ZERO, size));
            let u = b.pos - a.pos;
            let v = c.pos - a.pos;
            let det = u.x * v.y - u.y * v.x;
            if det.abs() < 0.0001 {
                continue;
            }
            for y in r.top() as u32..r.bottom().ceil() as u32 {
                for x in r.left() as u32..r.right().ceil() as u32 {
                    let d = pos2(x as f32 + 0.5, y as f32 + 0.5) - a.pos;
                    let j = (d.x * v.y - d.y * v.x) / det;
                    let k = (u.x * d.y - u.y * d.x) / det;
                    let i = 1. - j - k;
                    if i < 0. || j < 0. || k < 0. {
                        continue;
                    }
                    let uv = a.uv.to_vec2() * i + b.uv.to_vec2() * j + c.uv.to_vec2() * k;
                    let color = t[(
                        ((uv.x * t.width() as f32) as usize).min(t.width() - 1),
                        ((uv.y * t.height() as f32) as usize).min(t.height() - 1),
                    )];
                    let pixel = img.get_pixel_mut(x, y);
                    let blend = |l: usize| {
                        (a.color[l] as f32 * i + b.color[l] as f32 * j + c.color[l] as f32 * k)
                            * color[l] as f32
                            / 255.
                    };
                    for l in 0..3 {
                        pixel[l] = (blend(l) + pixel[l] as f32 * (1. - blend(3) / 255.)) as u8;
                    }
                }
            }
        }
    }

    img
}
#[test]
fn dismissing_a_notice_keeps_the_window_open() {
    for small in [true, false] {
        let mut a = mock();
        a.p.compact = small;
        a.page = "capture".into();
        a.success("Uloženo do knihovny");
        let shapes = pointer_frame(&mut a, pos2(1., 1.), None).shapes;
        let text = shapes
            .iter()
            .find_map(|s| match &s.shape {
                Shape::Text(t) if t.galley.text() == "Uloženo do knihovny" => Some(t.pos),
                _ => None,
            })
            .expect("notice shown");
        let panel = shapes
            .iter()
            .filter_map(|s| match &s.shape {
                Shape::Rect(r) if r.rect.contains(text) && r.rect.height() <= 40. => Some(r.rect),
                _ => None,
            })
            .last()
            .expect("notice panel");
        let x = panel.right_center() - vec2(18., 0.);
        for pressed in [None, Some(true), Some(false), None] {
            pointer_frame(&mut a, x, pressed);
        }
        assert!(a.files.feedback.is_none(), "{small}");
        assert!(!a.a.quit.load(SeqCst), "{small}");
    }
}

#[test]
fn picking_feedback_and_stop() {
    let mut a = mock();
    a.page = "tool".into();
    a.selected = 1;
    a.click_session.picking = true;
    for x in [-800, 705] {
        a.a.emit("click-point", (x, 130)).unwrap();
    }
    a.events();
    let idle = pos2(1., 1.);
    let text = hover_texts(&mut a, idle, 3);
    assert!(text.iter().any(|t| t.contains("2/100")));
    assert!(text.iter().any(|t| t.contains("-800")));
    a.a.emit("click-end", "").unwrap();
    a.events();
    assert!(!a.click_session.active());
    assert_eq!(a.p.plan.points.len(), 2);
    a.click_session.running = true;
    a.a.emit("click-count", 3).unwrap();
    a.events();
    assert!(
        hover_texts(&mut a, idle, 3)
            .iter()
            .any(|t| t.contains("3 s"))
    );
    a.a.emit("click-end", "").unwrap();
    a.events();
    assert_eq!(a.click_session.countdown, 0);
}

#[test]
fn free_window_picks_the_layout_by_width() {
    let mut a = mock();
    let ctx = a.a.ctx.clone();
    for (size, small) in [([700., 420.], false), ([500., 900.], true), ([580., 300.], false)] {
        for _ in 0..2 {
            a.first = false;
            let mut input = RawInput {
                screen_rect: Some(Rect::from_min_size(Pos2::ZERO, size.into())),
                ..Default::default()
            };
            input.viewports.entry(ViewportId::ROOT).or_default().outer_rect =
                Some(Rect::from_min_size(Pos2::ZERO, size.into()));
            let _ = ctx.run(input, |ctx| a.draw(ctx));
        }
        assert_eq!(a.p.compact, small, "{size:?}");
        assert_eq!(if small { a.p.compact_size } else { a.p.size }, size);
    }
}

#[test]
fn clicker_stop_key_can_be_changed() {
    use eframe::egui::Event as E;
    let mut a = mock();
    a.p.compact = false;
    a.page = "tool".into();
    a.selected = 1;
    a.click_session.tab = 1;
    pointer_frame(&mut a, Pos2::ZERO, None);
    for (key, expected) in [(Key::Q, "Q"), (Key::F7, "Q"), (Key::Num5, "5"), (Key::F9, "F9")] {
        a.click_session.binding = true;
        let input = RawInput {
            screen_rect: Some(Rect::from_min_size(Pos2::ZERO, vec2(980., 660.))),
            events: vec![E::Key {
                key,
                physical_key: None,
                pressed: true,
                repeat: false,
                modifiers: Default::default(),
            }],
            ..Default::default()
        };
        let _ = a.a.ctx.clone().run(input, |ctx| a.draw(ctx));
        assert_eq!(a.p.plan.stop, expected);
        assert!(!a.click_session.binding);
    }
}

#[test]
fn compact_resize_keeps_window_visible() {
    let mut a = mock();
    a.p.free_size = false;
    let at = pos2(388., 18.);
    pointer_frame(&mut a, at, None);
    pointer_frame(&mut a, at, Some(true));
    let out = pointer_frame(&mut a, at, Some(false));
    let cmds = &out.viewport_output[&ViewportId::ROOT].commands;
    let visible = cmds
        .iter()
        .position(|c| matches!(c, ViewportCommand::Visible(true)))
        .unwrap();
    let resize = cmds
        .iter()
        .position(|c| matches!(c, ViewportCommand::Resizable(true)))
        .unwrap();
    assert!(visible < resize);
    assert!(!a.p.compact);
    // One step to the final size, not a series of sizes between the modes.
    let size = cmds.iter().find_map(|c| match c {
        ViewportCommand::InnerSize(size) => Some(*size),
        _ => None,
    });
    assert_eq!(size, Some(vec2(980., 660.)));
}

#[cfg(windows)]
#[test]
#[ignore = "Briefly shows an isolated native test window"]
fn native_tray_resize() {
    use winit::platform::windows::EventLoopBuilderExtWindows;
    struct Probe {
        app: App,
        phase: usize,
        started: Instant,
    }
    impl eframe::App for Probe {
        fn update(&mut self, ctx: &Context, _: &mut eframe::Frame) {
            let h = self.app.a.hwnd as _;
            assert!(self.started.elapsed() < Duration::from_secs(8));
            if self.phase == 0 {
                unsafe {
                    ShowWindow(h, SW_SHOWNOACTIVATE);
                }
                self.phase = 1;
            } else if self.phase == 1 {
                self.app.toggle();
                self.phase = 2;
            } else {
                assert_ne!(unsafe { IsWindowVisible(h) }, 0, "phase {}", self.phase);
                let width = ctx.input(|i| i.screen_rect().width());
                let want = if self.phase == 2 { 980. } else { 476. };
                if (width - want).abs() < 2. {
                    if self.phase == 2 {
                        self.app.toggle();
                        self.phase = 3;
                    } else {
                        ctx.send_viewport_cmd(ViewportCommand::Close);
                    }
                }
            }
            self.app.draw(ctx);
            ctx.request_repaint();
        }
    }
    let viewport = ViewportBuilder::default()
        .with_visible(false)
        .with_decorations(false)
        .with_resizable(false)
        .with_inner_size([476., 300.]);
    let opts = eframe::NativeOptions {
        viewport,
        event_loop_builder: Some(Box::new(|b| {
            b.with_any_thread(true);
        })),
        ..Default::default()
    };
    eframe::run_native(
        "QUANT resize check",
        opts,
        Box::new(|cc| {
            let mut app = mock();
            app.p.free_size = false;
            app.a.ctx = cc.egui_ctx.clone();
            app.icons = layout::theme(&app.a.ctx);
            let RawWindowHandle::Win32(h) = cc.window_handle().unwrap().as_raw() else {
                unreachable!()
            };
            app.a.hwnd = h.hwnd.get();
            Ok(Box::new(Probe {
                app,
                phase: 0,
                started: Instant::now(),
            }))
        }),
    )
    .unwrap();
}

/// Resizes a real window the way a dragged edge does. Every step must be drawn
/// at its new size before Windows continues, so the page follows the pointer.
#[cfg(windows)]
#[test]
#[ignore = "Briefly shows an isolated native test window"]
fn native_live_resize() {
    use windows_sys::Win32::Foundation::RECT;
    use winit::platform::windows::EventLoopBuilderExtWindows;
    type Seen = Arc<Mutex<Vec<(Vec2, f32)>>>;
    type Report = Arc<Mutex<Option<(usize, [isize; 6], [Vec2; 2], (bool, bool, usize, usize, Vec2))>>>;
    struct Probe {
        app: App,
        seen: Seen,
        report: Report,
        started: bool,
    }
    impl eframe::App for Probe {
        fn update(&mut self, ctx: &Context, _: &mut eframe::Frame) {
            let t = Instant::now();
            self.app.draw(ctx);
            self.seen.lock().unwrap().push((
                ctx.input(|i| i.screen_rect().size() * i.pixels_per_point),
                t.elapsed().as_secs_f32() * 1000.,
            ));
            if self.started {
                return;
            }
            self.started = true;
            let (h, seen, ctx) = (self.app.a.hwnd, self.seen.clone(), ctx.clone());
            let scale = ctx.pixels_per_point();
            let report = self.report.clone();
            let sizes = if self.app.p.free_size {
                [vec2(476., 300.), vec2(1180., 860.)]
            } else if self.app.p.compact {
                [vec2(476., 300.), vec2(560., 700.)]
            } else {
                [vec2(820., 480.), vec2(1300., 860.)]
            };
            std::thread::spawn(move || unsafe {
                ShowWindow(h as _, SW_SHOWNOACTIVATE);
                std::thread::sleep(Duration::from_millis(500));
                let mut steps = vec![];
                let (mut live, mut slow) = (0, 0f32);
                for i in 0..120 {
                    let x = (i as f32 / 119. * std::f32::consts::TAU).cos() * 0.5 + 0.5;
                    let want = (sizes[0] + (sizes[1] - sizes[0]) * x) * scale;
                    let t = Instant::now();
                    SetWindowPos(
                        h as _,
                        std::ptr::null_mut(),
                        0,
                        0,
                        want.x as i32,
                        want.y as i32,
                        SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE,
                    );
                    steps.push(t.elapsed().as_secs_f32() * 1000.);
                    let (last, draw) = *seen.lock().unwrap().last().unwrap();
                    live += usize::from((last - want).abs().max_elem() <= 3.);
                    slow = slow.max(draw);
                }
                steps.sort_by(f32::total_cmp);
                let mut r = RECT { left: 0, top: 0, right: 0, bottom: 0 };
                GetWindowRect(h as _, &mut r);
                let (cx, cy) = ((r.left + r.right) / 2, (r.top + r.bottom) / 2);
                let hit = |x: i32, y: i32| {
                    SendMessageW(h as _, WM_NCHITTEST, 0, ((y << 16) | (x & 0xffff)) as isize)
                };
                let edges = [
                    hit(r.left + 2, cy),
                    hit(r.right - 3, cy),
                    hit(cx, r.top + 2),
                    hit(cx, r.bottom - 3),
                    hit(r.right - 3, r.bottom - 3),
                    hit(cx, cy),
                ];
                // The limits that Windows applies while an edge is dragged.
                let mut m: MINMAXINFO = std::mem::zeroed();
                SendMessageW(h as _, WM_GETMINMAXINFO, 0, &mut m as *mut _ as isize);
                let ends = [m.ptMinTrackSize, m.ptMaxTrackSize]
                    .map(|p| vec2(p.x as f32, p.y as f32) / scale);
                // Windows' own resize loop, driven by posted messages. They reach the
                // window even when another one has the focus.
                let mut mouse = std::mem::zeroed();
                GetCursorPos(&mut mouse);
                let key = |key: u16| {
                    PostMessageW(h as _, WM_KEYDOWN, key as usize, 0);
                    std::thread::sleep(Duration::from_millis(60));
                };
                use windows_sys::Win32::UI::Input::KeyboardAndMouse::*;
                SetWindowPos(
                    h as _,
                    HWND_TOPMOST,
                    40,
                    40,
                    (sizes[1].x * scale) as i32,
                    (sizes[1].y * scale) as i32,
                    SWP_NOACTIVATE,
                );
                let before = seen.lock().unwrap().len();
                PostMessageW(h as _, WM_SYSCOMMAND, SC_SIZE as usize, 0);
                std::thread::sleep(Duration::from_millis(80));
                // The first keys pick the bottom right corner.
                key(VK_RIGHT);
                key(VK_DOWN);
                let during = resize::ACTIVE.load(SeqCst);
                let mut grip = std::mem::zeroed();
                GetCursorPos(&mut grip);
                let mut lag = 0;
                for n in 1..=60 {
                    SetCursorPos(grip.x - n * 12, grip.y - n * 12);
                    PostMessageW(h as _, WM_MOUSEMOVE, 0, 0);
                    std::thread::sleep(Duration::from_millis(16));
                    let mut r = RECT { left: 0, top: 0, right: 0, bottom: 0 };
                    GetWindowRect(h as _, &mut r);
                    let now = seen.lock().unwrap().last().unwrap().0;
                    let window = vec2((r.right - r.left) as f32, (r.bottom - r.top) as f32);
                    lag += usize::from((now - window).abs().max_elem() > 14.);
                }
                key(VK_RETURN);
                SetCursorPos(mouse.x, mouse.y);
                let after = resize::ACTIVE.load(SeqCst);
                let drawn: Vec<_> = seen.lock().unwrap()[before..].iter().map(|s| s.0 / scale).collect();
                let mut sizes = drawn.clone();
                sizes.dedup();
                println!(
                    "modal loop {during} then {after}, {} sizes drawn, {lag} late, ended at {:?}, limits {ends:?}",
                    sizes.len(),
                    drawn.last(),
                );
                *report.lock().unwrap() = Some((live, edges, ends, (during, after, sizes.len(), lag, *drawn.last().unwrap())));
                println!(
                    "live {live}/120, step median {:.1} ms, p95 {:.1} ms, max {:.1} ms, slowest draw {slow:.1} ms",
                    steps[60],
                    steps[114],
                    steps[119],
                );
                ctx.send_viewport_cmd(ViewportCommand::Close);
                ctx.request_repaint();
            });
        }
    }
    for (compact, free) in [(false, false), (true, false), (true, true)] {
        let report = Report::default();
        let result = report.clone();
        let opts = eframe::NativeOptions {
            viewport: ViewportBuilder::default()
                .with_visible(false)
                .with_decorations(false)
                .with_inner_size(if compact { [476., 300.] } else { [980., 660.] }),
            event_loop_builder: Some(Box::new(|b| {
                b.with_any_thread(true);
            })),
            multisampling: 0,
            ..Default::default()
        };
        eframe::run_native(
            "QUANT live resize check",
            opts,
            Box::new(move |cc| {
                let mut app = mock();
                app.a.ctx = cc.egui_ctx.clone();
                app.icons = layout::theme(&app.a.ctx);
                app.p.compact = compact;
                app.p.free_size = free;
                app.first = false;
                let RawWindowHandle::Win32(h) = cc.window_handle().unwrap().as_raw() else {
                    unreachable!()
                };
                app.a.hwnd = h.hwnd.get();
                resize::attach(app.a.hwnd, &cc.egui_ctx, false);
                Ok(Box::new(Probe {
                    app,
                    seen: Default::default(),
                    report,
                    started: false,
                }))
            }),
        )
        .unwrap();
        let (live, edges, ends, (during, after, drawn, lag, last)) = result.lock().unwrap().take().unwrap();
        assert_eq!(live, 120, "every step is drawn at its own size");
        assert_eq!(
            edges.map(|v| v as u32),
            [HTLEFT, HTRIGHT, HTTOP, HTBOTTOM, HTBOTTOMRIGHT, HTCLIENT]
        );
        let (min, max) = resize::limits(compact, free);
        assert!((ends[0] - min).abs().max_elem() < 2., "{ends:?}");
        if compact && !free {
            assert!((ends[1] - max).abs().max_elem() < 2., "{ends:?}");
        } else {
            assert!(ends[1].x > 1000. || ends[1].x == 0., "{ends:?}");
        }
        assert!(during && !after);
        // Dragged past the limit, the window stops at it.
        assert!((last - min).abs().max_elem() < 2., "{last:?}");
        assert!(drawn > 20 && lag == 0, "{drawn} sizes drawn, {lag} late");
    }
}

#[test]
fn popup_fit_and_dismissal() {
    use eframe::egui::Event as E;
    for (small, size) in [
        (true, vec2(476., 300.)),
        (false, vec2(620., 340.)),
        (false, vec2(980., 660.)),
    ] {
        for kind in ["gradient", "format", "report"] {
            let mut a = mock();
            a.p.compact = small;
            a.p.en = true;
            a.items = catalog(true);
            a.page = if kind == "report" { "report" } else { "tool" }.into();
            a.selected = match kind {
                "gradient" => 7,
                "format" => 8,
                _ => 0,
            };
            let ctx = a.a.ctx.clone();
            let mut tex = HashMap::new();
            let path = std::env::var_os("QUANT_POPUP_RENDER");
            let mut frame = |app: &mut App, events: Vec<E>, save: bool| {
                let out = ctx.run(
                    RawInput {
                        events,
                        screen_rect: Some(Rect::from_min_size(Pos2::ZERO, size)),
                        predicted_dt: 0.1,
                        ..Default::default()
                    },
                    |ctx| app.draw(ctx),
                );
                if let Some(path) = &path {
                    let img = raster(&ctx, out.clone(), size, &mut tex);
                    if save {
                        img.save(Path::new(path).join(format!("{kind}-{}.png", size.x)))
                            .unwrap();
                    }
                }
                out
            };
            let _ = frame(&mut a, vec![], false);
            let f = frame(&mut a, vec![], false);
            let hit = f
                .shapes
                .iter()
                .find_map(|op| match &op.shape {
                    Shape::Rect(r)
                        if kind == "gradient" && r.fill == Color32::from_rgb(133, 188, 255) =>
                    {
                        Some(r.rect.center())
                    }
                    Shape::Text(t)
                        if (kind == "format" && t.galley.text() == "mp4")
                            || (kind == "report"
                                && t.galley.text() == a.items[0]["title"].as_str().unwrap()) =>
                    {
                        Some(t.pos + t.galley.size() / 2.)
                    }
                    _ => None,
                })
                .expect("picker trigger");
            let click = |at: Pos2, pressed| {
                vec![
                    E::PointerMoved(at),
                    E::PointerButton {
                        pos: at,
                        button: PointerButton::Primary,
                        pressed,
                        modifiers: Default::default(),
                    },
                ]
            };
            frame(&mut a, vec![E::PointerMoved(hit)], false);
            frame(&mut a, click(hit, true), false);
            frame(&mut a, click(hit, false), false);
            for _ in 0..3 {
                frame(&mut a, vec![E::PointerMoved(pos2(2., 2.))], false);
            }
            let popup = frame(&mut a, vec![], true);
            assert!(
                ctx.memory(|m| m.any_popup_open()),
                "{kind} {size:?} {hit:?}"
            );
            let layer = ctx.memory(|m| m.top_modal_layer()).unwrap();
            let bounds = ctx.memory(|m| m.area_rect(layer.id)).unwrap();
            assert!(
                Rect::from_min_size(Pos2::ZERO, size)
                    .shrink(4.)
                    .contains_rect(bounds),
                "{kind} {size:?} {bounds:?}"
            );
            let target = match kind {
                "gradient" => "Apply",
                "format" => "ass",
                _ => "Auto clicker",
            };
            assert!(popup.shapes.iter().any(|op|matches!(&op.shape,Shape::Text(t) if t.galley.text()==target && op.clip_rect.contains_rect(Rect::from_min_size(t.pos,t.galley.size())))),"{kind} {size:?} {target}");
            let key = |key| E::Key {
                key,
                physical_key: None,
                pressed: true,
                repeat: false,
                modifiers: Modifiers::NONE,
            };
            if kind == "format" {
                frame(&mut a, vec![E::Text("flac".into())], false);
                frame(&mut a, vec![key(Key::Enter)], false);
                assert_eq!(a.p.options["mega"], "flac");
            } else if kind == "gradient" {
                let pick = pos2(bounds.left() + 55., bounds.center().y);
                frame(&mut a, click(pick, true), false);
                frame(&mut a, click(pick, false), false);
                if small {
                    let apply = popup
                        .shapes
                        .iter()
                        .find_map(|op| match &op.shape {
                            Shape::Text(t) if t.galley.text() == "Apply" => {
                                Some(t.pos + t.galley.size() / 2.)
                            }
                            _ => None,
                        })
                        .unwrap();
                    frame(&mut a, click(apply, true), false);
                    frame(&mut a, click(apply, false), false);
                } else {
                    let outside = pos2(40., 55.);
                    frame(&mut a, click(outside, true), false);
                    frame(&mut a, click(outside, false), false);
                }
                let after = frame(&mut a, vec![], false);
                assert_eq!(a.page, "tool");
                assert_eq!(
                    after
                        .shapes
                        .iter()
                        .any(|op| matches!(&op.shape,Shape::Text(t) if t.galley.text()=="#85BCFF")),
                    !small
                );
            } else {
                let page = a.page.clone();
                frame(&mut a, vec![key(Key::Escape)], false);
                assert_eq!(a.page, page);
            }
            assert!(!ctx.memory(|m| m.any_popup_open()));
        }
    }
}

#[test]
fn activity_never_moves_the_brand() {
    for size in [vec2(476., 300.), vec2(580., 300.), vec2(980., 660.)] {
        let mut a = mock();
        a.p.compact = size.x < 580.;
        let ctx = a.a.ctx.clone();
        let mut original = None;
        for state in 0..3 {
            if state == 1 {
                a.a.hub.ready_for_preview();
            }
            if state == 2 {
                a.a.hub.recording_for_preview();
            }
            let frame = ctx.run(
                RawInput {
                    screen_rect: Some(Rect::from_min_size(Pos2::ZERO, size)),
                    ..Default::default()
                },
                |ctx| a.draw(ctx),
            );
            label_audit(&frame, "activity", state, size);
            let name = frame
                .shapes
                .iter()
                .find_map(|op| match &op.shape {
                    Shape::Text(line) if line.galley.text() == "QUANT" => Some(line.pos),
                    _ => None,
                })
                .unwrap();
            assert_eq!(name, *original.get_or_insert(name));
        }
    }
}

#[test]
fn shared_checkboxes_have_independent_click_targets() {
    use eframe::egui::Event;
    for small in [true, false] {
        let ctx = Context::default();
        let _icons = layout::theme(&ctx);
        let mut values = [false, true, false];
        let mut draw = |events: Vec<Event>| {
            let mut areas = [Rect::NOTHING; 3];
            let _ = ctx.run(
                RawInput {
                    screen_rect: Some(Rect::from_min_size(
                        Pos2::ZERO,
                        if small {
                            vec2(476., 300.)
                        } else {
                            vec2(980., 660.)
                        },
                    )),
                    events,
                    ..Default::default()
                },
                |ctx| {
                    CentralPanel::default().show(ctx, |ui| {
                        areas[0] =
                            controls::checkbox(ui, &mut values[0], "Show subtitles over the game")
                                .rect;
                        for i in 1..3 {
                            let area = ui.allocate_space(vec2(26., 32.)).1;
                            areas[i] = controls::checkbox_at(ui, area, &mut values[i], "Rule").rect;
                        }
                    });
                },
            );
            (areas, values)
        };
        let (r, _) = draw(vec![]);
        let mut click = |pos: Pos2| {
            let press = |pressed| {
                vec![
                    Event::PointerMoved(pos),
                    Event::PointerButton {
                        pos,
                        button: PointerButton::Primary,
                        pressed,
                        modifiers: Default::default(),
                    },
                ]
            };
            draw(press(true));
            draw(press(false)).1
        };
        assert_eq!(
            click(r[0].left_center() + vec2(69., 0.)),
            [true, true, false]
        );
        assert_eq!(click(r[1].center()), [true, false, false]);
        assert_eq!(click(r[2].center()), [true, false, true]);
        assert_eq!(
            click(r[0].left_center() + vec2(8., 0.)),
            [false, false, true]
        );
    }
}

#[cfg(windows)]
#[test]
fn tour_navigation() {
    let mut a = mock();
    let ctx = a.a.ctx.clone();
    a.guide.start();
    a.p.toured = false;
    let mut frame = |key: Key| {
        let mut input = RawInput {
            screen_rect: Some(Rect::from_min_size(Pos2::ZERO, vec2(476., 300.))),
            ..Default::default()
        };
        for pressed in [true, false] {
            input.events.push(eframe::egui::Event::Key {
                key,
                physical_key: Some(key),
                pressed,
                repeat: false,
                modifiers: Default::default(),
            });
        }
        let _ = ctx.run(input, |ctx| a.draw(ctx));
        a.guide.step
    };
    assert_eq!(frame(Key::ArrowRight), 1);
    assert_eq!(frame(Key::ArrowLeft), 0);
    for step in [1, 2, 3, 3] {
        assert_eq!(frame(Key::ArrowRight), step);
    }
    frame(Key::Escape);
    assert!(!a.guide.open && a.p.toured && a.page == "tools");
}

#[cfg(target_os = "macos")]
#[test]
fn tour_navigation() {
    let mut a = mock();
    let ctx = a.a.ctx.clone();
    a.guide.start();
    a.p.toured = false;
    let press = |key: Key| {
        let mut input = RawInput {
            screen_rect: Some(Rect::from_min_size(Pos2::ZERO, vec2(476., 300.))),
            ..Default::default()
        };
        for pressed in [true, false] {
            input.events.push(eframe::egui::Event::Key {
                key,
                physical_key: Some(key),
                pressed,
                repeat: false,
                modifiers: Default::default(),
            });
        }
        input
    };
    let mut frame = |key: Key| {
        let _ = ctx.run(press(key), |ctx| a.draw(ctx));
        a.guide.step
    };
    assert_eq!(frame(Key::ArrowRight), 1);
    assert_eq!(frame(Key::ArrowLeft), 0);
    for step in [1, 2, 3, 4, 4] {
        assert_eq!(frame(Key::ArrowRight), step);
    }
    // macOS restarts QUANT after some permissions. The guide goes on where it was.
    assert_eq!(frame(Key::ArrowLeft), 3);
    assert_eq!(a.p.tour, 3);
    a.p.toured = true;
    assert!(touring(&a.p));
    let _ = ctx.run(press(Key::Escape), |ctx| a.draw(ctx));
    assert!(!a.guide.open && a.p.toured && a.page == "tools");
    assert!(!touring(&a.p));
}

/// Moves between pages with animations on. The content must fade in, the menu
/// pill must travel and repaints must stop once everything has arrived.
#[test]
fn motion_settles() {
    let mut a = mock();
    let ctx = a.a.ctx.clone();
    a.p.compact = true;
    a.p.en = true;
    look::apply(&ctx, &a.p.look, 0);
    let size = vec2(476., 300.);
    let folder = std::env::var("QUANT_TEST_MOTION").ok();
    let mut tex = HashMap::<TextureId, ColorImage>::new();
    let mut time = 0.;
    let mut frame = |a: &mut App, events: Vec<eframe::egui::Event>, name: &str| {
        time += 0.02;
        let out = ctx.run(
            RawInput {
                screen_rect: Some(Rect::from_min_size(Pos2::ZERO, size)),
                time: Some(time),
                events,
                ..Default::default()
            },
            |ctx| a.draw(ctx),
        );
        let again = out.viewport_output.values().any(|v| v.repaint_delay.is_zero());
        let img = raster(&ctx, out, size, &mut tex);
        if let Some(folder) = &folder {
            img.save(Path::new(folder).join(format!("{name}.png"))).unwrap();
        }
        (img, again)
    };
    for _ in 0..30 {
        frame(&mut a, vec![], "start");
    }
    a.go("settings");
    let mut moving = 0;
    let mut frames = vec![];
    for i in 0..30 {
        let (img, again) = frame(&mut a, vec![], &format!("page{i:02}"));
        moving += usize::from(again);
        frames.push(img);
    }
    assert!((5..=16).contains(&moving), "{moving}");
    assert!(frames[2] != frames[29] && frames[28] == frames[29]);
    // A press darkens the button and lets go again.
    let at = pos2(400., 22.);
    let button = |pressed| eframe::egui::Event::PointerButton {
        pos: at,
        button: PointerButton::Primary,
        pressed,
        modifiers: Default::default(),
    };
    frame(&mut a, vec![eframe::egui::Event::PointerMoved(at)], "hover0");
    for i in 1..12 {
        frame(&mut a, vec![], &format!("hover{i}"));
    }
    frame(&mut a, vec![button(true)], "press0");
    for i in 1..12 {
        frame(&mut a, vec![], &format!("press{i}"));
    }
}

/// The caption style makes older Intel drivers draw the page too low. It must stay
/// away when winit changes the window, and maximizing must still work.
#[cfg(windows)]
#[test]
#[ignore = "Briefly shows an isolated native test window"]
fn native_window_without_caption() {
    use windows_sys::Win32::Graphics::Gdi::*;
    use winit::platform::windows::EventLoopBuilderExtWindows;
    struct Probe {
        hwnd: isize,
        frame: usize,
        start: RECT,
        done: Arc<AtomicBool>,
    }
    impl eframe::App for Probe {
        fn update(&mut self, ctx: &Context, _: &mut eframe::Frame) {
            let h = self.hwnd as _;
            let mut r = self.start;
            let mut client = self.start;
            let mut info: MONITORINFO = unsafe { std::mem::zeroed() };
            info.cbSize = size_of::<MONITORINFO>() as u32;
            unsafe {
                GetWindowRect(h, &mut r);
                GetClientRect(h, &mut client);
                GetMonitorInfoW(MonitorFromWindow(h, MONITOR_DEFAULTTONEAREST), &mut info);
                let style = GetWindowLongW(h, GWL_STYLE) as u32;
                assert_eq!(style & WS_CAPTION, 0, "frame {}", self.frame);
            }
            let size = |r: RECT| (r.right - r.left, r.bottom - r.top);
            match self.frame {
                0 => self.start = r,
                5 => ctx.send_viewport_cmd(ViewportCommand::Resizable(false)),
                10 => ctx.send_viewport_cmd(ViewportCommand::Resizable(true)),
                15 => {
                    assert_eq!(size(r), size(self.start));
                    assert_eq!(size(client), size(r));
                    ctx.send_viewport_cmd(ViewportCommand::Maximized(true));
                }
                40 => {
                    let work = info.rcWork;
                    println!("maximized {:?} client {:?} work {:?}", size(r), size(client), size(work));
                    assert_ne!(unsafe { IsZoomed(h) }, 0);
                    assert_eq!((r.left, r.top), (work.left, work.top));
                    assert!(r.right <= work.right && r.bottom <= work.bottom);
                    assert!(size(client) == size(r) || size(work) == size(info.rcMonitor));
                    ctx.send_viewport_cmd(ViewportCommand::Maximized(false));
                }
                65 => {
                    assert_eq!(size(r), size(self.start));
                    self.done.store(true, SeqCst);
                    ctx.send_viewport_cmd(ViewportCommand::Close);
                }
                _ => {}
            }
            self.frame += 1;
            ctx.request_repaint();
        }
    }
    let done = Arc::new(AtomicBool::new(false));
    let seen = done.clone();
    let opts = eframe::NativeOptions {
        viewport: ViewportBuilder::default()
            .with_decorations(false)
            .with_active(false)
            .with_inner_size([820., 480.]),
        event_loop_builder: Some(Box::new(|b| {
            b.with_any_thread(true);
        })),
        multisampling: 0,
        ..Default::default()
    };
    eframe::run_native(
        "QUANT caption check",
        opts,
        Box::new(move |cc| {
            let RawWindowHandle::Win32(h) = cc.window_handle().unwrap().as_raw() else {
                unreachable!()
            };
            let hwnd = h.hwnd.get();
            resize::attach(hwnd, &cc.egui_ctx, true);
            let start = unsafe { std::mem::zeroed() };
            Ok(Box::new(Probe { hwnd, frame: 0, start, done }))
        }),
    )
    .unwrap();
    assert!(seen.load(SeqCst));
}

/// Draws one state change frame by frame. `VECTRA_TEST_MOTION` names the folder
/// that receives one strip per change, for looking at curves and overlaps.
#[test]
fn motion_strips() {
    let Ok(folder) = std::env::var("VECTRA_TEST_MOTION") else {
        return;
    };
    type Step = fn(&mut App);
    let changes: [(&str, bool, Step, Step); 8] = [
        ("menu", false, |_| {}, |a| a.go("library")),
        ("menu_far", false, |_| {}, |a| a.go("settings")),
        ("menu_small", true, |_| {}, |a| a.go("library")),
        ("tabs", false, |_| {}, |a| a.p.category = 3),
        ("notice", false, |_| {}, |a| a.success("File copied")),
        (
            "notice_off",
            false,
            |a| a.success("File copied"),
            |a| a.files.feedback = None,
        ),
        ("switch", false, |a| a.go("settings"), |a| a.p.resume = [true; 2]),
        (
            "guide",
            false,
            |a| {
                a.guide.start();
                a.guide.step = 1;
            },
            |a| a.guide.step = 2,
        ),
    ];
    for (name, small, before, after) in changes {
        let mut a = mock();
        let ctx = a.a.ctx.clone();
        ctx.style_mut(|s| s.animation_time = layout::MOTION);
        a.p.compact = small;
        a.p.en = true;
        a.items = catalog(true);
        let size = if small { vec2(476., 300.) } else { vec2(820., 480.) };
        let mut tex = HashMap::new();
        before(&mut a);
        let mut time = 0.;
        let mut frame = |a: &mut App, step: f64| {
            time += step;
            let out = ctx.run(
                RawInput {
                    screen_rect: Some(Rect::from_min_size(Pos2::ZERO, size)),
                    time: Some(time),
                    ..Default::default()
                },
                |ctx| a.draw(ctx),
            );
            raster(&ctx, out, size, &mut tex)
        };
        for _ in 0..90 {
            frame(&mut a, 1. / 60.);
        }
        after(&mut a);
        let shown: Vec<_> = (0..16)
            .map(|_| frame(&mut a, 1. / 60.))
            .enumerate()
            .filter(|(i, _)| [0, 1, 2, 3, 4, 6, 8, 11, 15].contains(i))
            .map(|(_, img)| img)
            .collect();
        let (w, h) = (size.x as u32, size.y as u32);
        let mut strip = image::RgbImage::new(w * 3, h * 3);
        for (i, img) in shown.iter().enumerate() {
            image::imageops::replace(
                &mut strip,
                img,
                (i as u32 % 3 * w).into(),
                (i as u32 / 3 * h).into(),
            );
        }
        strip
            .save(Path::new(&folder).join(format!("{name}.png")))
            .unwrap();
    }
}

/// The menu pill used to slide behind the rows, and a notice squeezed its text.
/// Both must stay whole in every frame, and a closed picker must not flash.
#[test]
fn motion_never_hides_or_flashes() {
    let mut a = mock();
    let ctx = a.a.ctx.clone();
    a.p.compact = false;
    a.p.free_size = false;
    a.p.en = true;
    a.items = catalog(true);
    ctx.style_mut(|s| s.animation_time = layout::MOTION);
    let size = vec2(820., 480.);
    let mut tex = HashMap::new();
    let mut time = 0.;
    let mut frame = |a: &mut App, events: Vec<eframe::egui::Event>| {
        time += 1. / 60.;
        let out = ctx.run(
            RawInput {
                screen_rect: Some(Rect::from_min_size(Pos2::ZERO, size)),
                time: Some(time),
                events,
                ..Default::default()
            },
            |ctx| a.draw(ctx),
        );
        raster(&ctx, out, size, &mut tex)
    };
    let white = |img: &image::RgbImage| {
        (0..157)
            .flat_map(|x| (60..260).map(move |y| (x, y)))
            .filter(|&(x, y)| img.get_pixel(x, y).0.iter().all(|c| *c > 240))
            .count()
    };
    for _ in 0..30 {
        frame(&mut a, vec![]);
    }
    let full = white(&frame(&mut a, vec![]));
    a.go("library");
    for i in 0..15 {
        let now = white(&frame(&mut a, vec![]));
        assert!(now * 10 > full * 9, "frame {i}: {now} of {full}");
    }
    // A notice pushes the page down. The header above it never changes and the
    // page reaches the bottom of the window all the way.
    a.go("tools");
    for _ in 0..30 {
        frame(&mut a, vec![]);
    }
    let part = |img: &image::RgbImage, y, h| image::imageops::crop_imm(img, 158, y, 645, h).to_image();
    let header = part(&frame(&mut a, vec![]), 0, 60);
    a.success("File copied");
    for i in 0..30 {
        if i == 15 {
            a.files.feedback = None;
        }
        let img = frame(&mut a, vec![]);
        assert!(part(&img, 0, 60) == header, "header moved in frame {i}");
        let bottom = part(&img, 440, 40);
        assert!(bottom.pixels().any(|p| p.0[0] > 20), "gap below in frame {i}");
    }
    a.go("settings");
    for _ in 0..30 {
        frame(&mut a, vec![]);
    }
    let light = |img: &image::RgbImage| {
        img.pixels().map(|p| p.0.iter().map(|c| *c as u64).sum::<u64>()).sum::<u64>()
    };
    let open = light(&frame(&mut a, vec![]));
    let at = pos2(717., 228.);
    let button = |pressed| eframe::egui::Event::PointerButton {
        pos: at,
        button: PointerButton::Primary,
        pressed,
        modifiers: Default::default(),
    };
    frame(&mut a, vec![eframe::egui::Event::PointerMoved(at)]);
    frame(&mut a, vec![button(true)]);
    frame(&mut a, vec![button(false), eframe::egui::Event::PointerGone]);
    for _ in 0..30 {
        frame(&mut a, vec![]);
    }
    assert!(ctx.memory(|m| m.any_popup_open()));
    let escape = eframe::egui::Event::Key {
        key: Key::Escape,
        physical_key: None,
        pressed: true,
        repeat: false,
        modifiers: Default::default(),
    };
    let mut last = light(&frame(&mut a, vec![escape]));
    assert!(last * 10 < open * 6, "{last} {open}");
    let mut steps = 0;
    for _ in 0..15 {
        let now = light(&frame(&mut a, vec![]));
        assert!(now >= last, "{now} after {last}");
        steps += usize::from(now > last);
        last = now;
    }
    assert!(steps >= 4 && last * 100 > open * 98, "{steps} {last} {open}");
}
