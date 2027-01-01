use super::*;

mod wire;

fn viewport() -> Viewport { Viewport { width: 1280, height: 720, scale: 1.5 } }

/// One or more of each request, every field its own value.
fn requests() -> Vec<Request> {
    vec![
        Request::Open { page: 1, url: "https://example.org/".into(), viewport: viewport(), hidden: true, load: 1 },
        Request::OpenPrivate { page: 1, url: "https://example.org/".into(), viewport: viewport(), hidden: true, load: 1 },
        Request::Navigate { page: 2, url: "about:blank".into(), load: 2 },
        Request::Go { page: 3, go: Go::Reload, load: 3 },
        Request::Go { page: 3, go: Go::ReloadUncached, load: 4 },
        Request::Resize { page: 4, viewport: viewport() },
        Request::Hidden { page: 5, hidden: false },
        Request::Focus { page: 6, focused: true },
        Request::Call { page: 7, request: 9, method: "Runtime.evaluate".into(), params: r#"{"expression":"1"}"#.into() },
        Request::Close { page: 8 },
        Request::Shutdown,
        Request::PopupIds { base: 3 << 32 },
        Request::Watched { page: 12, watched: true },
        Request::Watched { page: 12, watched: false },
        Request::Display { render_node: 0xe280, formats: vec![(0x3432_5241, 0), (0x3432_5258, 0x0200_0000_1876_7b03)] },
        Request::SoftwareDisplay,
        Request::Key { page: 9, key: 0x41, mods: modifier::SHIFT | modifier::CONTROL, text: String::new(), commands: vec![] },
        Request::Key { page: 9, key: 0x41, mods: modifier::CONTROL, text: String::new(), commands: vec!["moveToBeginningOfLine".into()] },
        Request::Key { page: 9, key: 0, mods: 0, text: "λ".into(), commands: vec![] },
        Request::Text { page: 10, text: "naïve 🙂".into() },
        Request::Mouse { page: 11, action: Mouse::Move, x: -3, y: 40, mods: 0 },
        Request::Mouse { page: 11, action: Mouse::Down { button: Button::Left, clicks: 2 }, x: 5, y: 6, mods: modifier::SHIFT },
        Request::Mouse { page: 11, action: Mouse::Up { button: Button::Right, clicks: 1 }, x: 5, y: 6, mods: 0 },
        Request::Mouse { page: 11, action: Mouse::Wheel { dx: 0, dy: -120 }, x: 1, y: 2, mods: modifier::CONTROL },
        Request::PromptReply { prompt: 3, ok: true, values: vec!["ann".into(), "s3cr3t λ".into()] },
        Request::PromptReply { prompt: 4, ok: false, values: vec![] },
        Request::Download { download: 7, action: DownloadAction::Cancel },
        Request::Download { download: 7, action: DownloadAction::Resume },
    ]
}

#[test]
fn every_request_reads_back() {
    for request in requests() {
        let (kind, payload) = request.encode();
        assert_eq!(Request::decode(kind, &payload), Ok(Some(request)));
    }
}

/// One or more of each push, every field its own value.
fn pushes() -> Vec<Push> {
    let state = PageState { url: "https://example.org/".into(), title: "Example".into(), loading: true, progress: 0.5, can_go_back: true, can_go_forward: false, editable_focus: true };
    vec![
        Push::Ready { cef: "158.0.6".into(), chromium: "158.0.8127.89".into(), api: 15100 },
        Push::State { page: 1, state },
        Push::Event { page: 1, event: PageEvent::LoadFinished, status: 200, load: 4 },
        Push::Reply { request: 4, ok: false, result: "no such node".into() },
        Push::Closed { page: 1, itself: false },
        Push::Closed { page: 2, itself: true },
        Push::Prompt { page: 1, prompt: 2, ask: Ask::Script { dialog: Dialog::Prompt, origin: "file://".into(), message: "Name?".into(), default: "λ".into() } },
        Push::Prompt { page: 1, prompt: 3, ask: Ask::Unload { message: String::new(), reload: true } },
        Push::Prompt { page: 1, prompt: 4, ask: Ask::File { mode: FileMode::OpenMultiple, title: String::new(), default: "/tmp".into(), accept: vec![".png".into(), "image/*".into()] } },
        Push::Prompt { page: 1, prompt: 5, ask: Ask::Permission { origin: "https://a.example".into(), permissions: vec!["camera".into(), "microphone".into()] } },
        Push::Prompt { page: 1, prompt: 6, ask: Ask::Auth { origin: "http://h/".into(), host: "h".into(), port: 8080, realm: "r".into(), scheme: "basic".into(), proxy: false } },
        Push::Prompt { page: 1, prompt: 7, ask: Ask::Download { download: 9, url: "http://h/f.zip".into(), name: "f.zip".into(), mime: "application/zip".into(), total: -1 } },
        Push::PromptGone { page: 1, prompt: 7 },
        Push::Download { page: 1, download: Download { id: 9, url: "http://h/f.zip".into(), path: "/tmp/f.zip".into(), received: 10, total: 20, speed: 5, status: DownloadStatus::Progress } },
        Push::PopupOpened { opener: 1, page: POPUP_BASE + 1, url: "https://id.example/auth?λ".into(), disposition: PopupDisposition::Popup },
        Push::PrivatePopupOpened { opener: 1, page: POPUP_BASE + 1, url: "https://id.example/auth?λ".into(), disposition: PopupDisposition::BackgroundTab },
        Push::PopupOpened { opener: POPUP_BASE + 1, page: POPUP_BASE + 2, url: String::new(), disposition: PopupDisposition::ForegroundTab },
        Push::PopupOpened { opener: 2, page: POPUP_BASE + 3, url: "about:blank".into(), disposition: PopupDisposition::BackgroundTab },
        Push::PopupOpened { opener: 2, page: POPUP_BASE + 4, url: "x".into(), disposition: PopupDisposition::NewWindow },
        Push::Mailto { page: 1, url: "mailto:a%2Bb@example.org?subject=x%20y".into() },
        Push::ContextMenu { page: 2, menu: ContextMenu { serial: 8, x: -1, y: 7, link: "a".into(), raw_link: "b".into(),
            image: String::new(), selection: "λ".into(), editable: true, edit_flags: 28, misspelling: "helo".into(),
            suggestions: vec!["hello".into(), "help".into()], omitted: vec!["image".into()] } },
        Push::Navigation { page: 1, count: 2, error: Some(("http://127.0.0.1/".into(), -102)) },
        Push::Navigation { page: 1, count: 3, error: None },
        Push::Document { page: 1, document: 3 },
    ]
}

#[test]
fn every_push_reads_back() {
    for push in pushes() {
        let (kind, payload) = push.encode();
        assert_eq!(Push::decode(kind, &payload), Ok(Some(push)));
    }
}

#[test]
fn a_popup_of_an_unknown_disposition_is_skipped() {
    let (kind, mut payload) = Push::PopupOpened { opener: 1, page: POPUP_BASE, url: "u".into(), disposition: PopupDisposition::Popup }.encode();
    if let Some(last) = payload.last_mut() { *last = 9; }
    assert_eq!(Push::decode(kind, &payload), Ok(None));
    assert_eq!(Push::decode(kind, &payload[..payload.len() - 1]), Err(Error::Truncated));
}

#[test]
fn an_unknown_kind_is_skipped_and_a_short_one_is_an_error() {
    assert_eq!(Request::decode(99, &[]), Ok(None));
    assert_eq!(Push::decode(99, &[]), Ok(None));
    let (kind, payload) = Request::Navigate { page: 2, url: "about:blank".into(), load: 2 }.encode();
    assert_eq!(Request::decode(kind, &payload[..payload.len() - 1]), Err(Error::Truncated));
}

#[test]
fn a_paint_reads_back_and_refuses_too_many_planes() {
    let paint = frame::Paint {
        page: 3,
        seq: 41,
        width: 1920,
        height: 1080,
        format: 0x3432_5241,
        modifier: 0x0200_0000_1234_5678,
        planes: vec![frame::Plane { stride: 7680, offset: 0, size: 8_294_400 }, frame::Plane { stride: 256, offset: 8_294_400, size: 65_536 }],
    };
    assert_eq!(frame::Paint::decode(&paint.encode()), Ok(paint.clone()));
    let mut bytes = paint.encode();
    bytes[36] = 5;
    assert_eq!(frame::Paint::decode(&bytes), Err(Error::Truncated));
    assert_eq!(frame::read_ack(&frame::ack(3, 41)), Ok((3, 41)));
}

fn a_paint() -> frame::Paint {
    frame::Paint { page: 3, seq: 9, width: 120, height: 80, format: 0x3432_5241, modifier: 0, planes: vec![frame::Plane { stride: 480, offset: 0, size: 38_400 }] }
}

#[test]
fn a_popup_paint_and_a_hide_read_back() {
    for (x, y) in [(10, 20), (-5, -7), (i32::MIN, i32::MAX)] {
        let popup = frame::PopupPaint { x, y, paint: a_paint() };
        assert_eq!(frame::PopupPaint::decode(&popup.encode()), Ok(popup));
    }
    let bytes = frame::PopupPaint { x: 1, y: 2, paint: a_paint() }.encode();
    assert_eq!(frame::PopupPaint::decode(&bytes[..bytes.len() - 1]), Err(Error::Truncated));
    assert_eq!(frame::PopupPaint::decode(&bytes[..6]), Err(Error::Truncated));
    assert_eq!(frame::read_hide(&frame::hide(77)), Ok(77));
    assert_eq!(frame::read_hide(&[1, 2]), Err(Error::Truncated));
    let before = romacs_record::ClassRange::new(crate::FRAME_CLASS, crate::FRAME_NAME, 4..=4);
    assert!(romacs_record::hello::agree(&crate::frame_class(), &[before]).version().is_err(), "a reader before the popup records refuses this frame socket");
}

#[test]
fn a_popup_is_clipped_to_its_view() {
    let clip = |origin, popup| frame::clip(origin, popup, (800, 600));
    let whole = frame::Clip { source: (0, 0), target: (100, 50), size: (200, 300) };
    assert_eq!(clip((100, 50), (200, 300)), Some(whole), "inside: all of it");
    assert_eq!(clip((-30, -10), (200, 300)), Some(frame::Clip { source: (30, 10), target: (0, 0), size: (170, 290) }), "above and left");
    assert_eq!(clip((700, 500), (200, 300)), Some(frame::Clip { source: (0, 0), target: (700, 500), size: (100, 100) }), "past right and bottom");
    assert_eq!(clip((-10, -10), (2000, 2000)), Some(frame::Clip { source: (10, 10), target: (0, 0), size: (800, 600) }), "larger than the view");
    assert_eq!(clip((800, 0), (10, 10)), None, "just right of the view");
    assert_eq!(clip((0, -10), (10, 10)), None, "just above the view");
    assert_eq!(clip((5, 5), (0, 10)), None, "empty");
    assert_eq!(clip((i32::MAX, i32::MAX), (u32::MAX, u32::MAX)), None, "far off");
    assert_eq!(clip((i32::MIN, i32::MIN), (u32::MAX, u32::MAX)), Some(frame::Clip { source: (1 << 31, 1 << 31), target: (0, 0), size: (800, 600) }));
}

mod stage {
    use crate::stage::{HELPER, Runtime, find, stage};
    use std::path::Path;

    fn touch(path: &Path) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, b"x").unwrap();
    }

    fn scratch(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("romacs-browser-stage-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn both_layouts_are_found_and_others_skipped() {
        let root = scratch("find");
        let (flat, split, empty) = (root.join("flat"), root.join("split"), root.join("empty"));
        touch(&flat.join("libcef.so"));
        touch(&flat.join("icudtl.dat"));
        touch(&split.join("Release/libcef.so"));
        touch(&split.join("Resources/icudtl.dat"));
        std::fs::create_dir_all(&empty).unwrap();
        let found = find(&[empty, flat.clone(), split.clone(), root.join("missing")]);
        assert_eq!(found, vec![Runtime::Flat(flat), Runtime::Split { release: split.join("Release"), resources: split.join("Resources") }]);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_split_runtime_stages_flat_beside_a_copy_of_the_helper() {
        let root = scratch("stage");
        let split = root.join("cef");
        touch(&split.join("Release/libcef.so"));
        touch(&split.join("Release/v8_context_snapshot.bin"));
        touch(&split.join("Resources/icudtl.dat"));
        touch(&split.join("Resources/locales/en-US.pak"));
        let helper = root.join("bin").join(HELPER);
        touch(&helper);
        let runtime = Runtime::at(&split).unwrap();
        let staged = stage(&runtime, &helper, &root.join("stage")).unwrap();
        for name in ["libcef.so", "v8_context_snapshot.bin", "icudtl.dat", "locales"] {
            assert!(staged.join(name).symlink_metadata().unwrap().file_type().is_symlink(), "{name} is a symlink");
        }
        let copied = staged.join(HELPER).symlink_metadata().unwrap();
        assert!(copied.file_type().is_file(), "the helper is a copy, not a link");
        assert_eq!(*stage(&runtime, &helper, &root.join("stage")).unwrap(), *staged, "a second call reuses it");
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_runtime_that_gains_a_file_is_staged_again() {
        let root = scratch("upgrade");
        let flat = root.join("cef");
        touch(&flat.join("libcef.so"));
        touch(&flat.join("icudtl.dat"));
        let helper = root.join("bin").join(HELPER);
        touch(&helper);
        let runtime = Runtime::at(&flat).unwrap();
        let before = stage(&runtime, &helper, &root.join("stage")).unwrap();
        touch(&flat.join("chrome_100_percent.pak"));
        let after = stage(&runtime, &helper, &root.join("stage")).unwrap();
        assert_ne!(*after, *before, "the new file gets a new stage");
        assert!(after.join("chrome_100_percent.pak").symlink_metadata().is_ok(), "and is linked in it");
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_dangling_release_link_shadows_a_resource_of_its_name() {
        let root = scratch("dangling");
        let split = root.join("cef");
        touch(&split.join("Release/libcef.so"));
        touch(&split.join("Resources/icudtl.dat"));
        touch(&split.join("Resources/extra.pak"));
        std::os::unix::fs::symlink(root.join("nowhere"), split.join("Release/extra.pak")).unwrap();
        let helper = root.join("bin").join(HELPER);
        touch(&helper);
        let staged = stage(&Runtime::at(&split).unwrap(), &helper, &root.join("stage")).unwrap();
        assert_eq!(std::fs::read_link(staged.join("extra.pak")).unwrap(), split.join("Release/extra.pak"));
        std::fs::remove_dir_all(root).unwrap();
    }
}

#[test]
fn a_prompts_text_is_bounded_at_a_character() {
    let long = "é".repeat(prompt::MAX_TEXT);
    let cut = prompt::bounded(&long);
    assert!(cut.len() <= prompt::MAX_TEXT && cut.chars().all(|c| c == 'é'));
    assert_eq!(prompt::bounded("short"), "short");
}

#[test]
fn dmabuf_display_validates_formats() {
    let valid = DmabufDisplay::from_raw(0, vec![(0x3432_5241, 0), (0x3432_5258, 7)]).expect("valid");
    assert_eq!(valid.render_node(), 0);
    assert_eq!(valid.raw_formats(), vec![(0x3432_5241, 0), (0x3432_5258, 7)]);
    assert_eq!(DmabufDisplay::new(1, vec![]), Err(DisplayError::EmptyFormats));
    assert_eq!(DmabufDisplay::from_raw(1, vec![(0, 0)]), Err(DisplayError::InvalidFourcc));
    let too_many = vec![DmabufFormat { fourcc: 0x3432_5241, modifier: 0 }; MAX_DMABUF_FORMATS + 1];
    assert_eq!(DmabufDisplay::new(1, too_many), Err(DisplayError::TooManyFormats(MAX_DMABUF_FORMATS + 1)));
}

#[test]
fn software_display_and_dmabuf_display_startup_requests_validate_and_round_trip() {
    let dmabuf = DmabufDisplay::from_raw(0xe280, vec![(0x3432_5241, 0), (0x3432_5258, 0x0200_0000_1876_7b03)]).expect("dmabuf");
    let (sk, sp) = Request::SoftwareDisplay.encode();
    assert_eq!((sk, sp.as_slice()), (kind::SOFTWARE_DISPLAY, &[][..]));
    assert_eq!(Request::decode(sk, &sp), Ok(Some(Request::SoftwareDisplay)));
    assert_eq!(Presentation::from_startup_request(PRESENTATION_VERSION, Request::SoftwareDisplay), Ok(Presentation::Shm));
    assert_eq!(
        Presentation::from_startup_request(VERSION, Request::SoftwareDisplay),
        Err(PresentationError::UnsupportedVersion { version: VERSION, presentation: "shm" })
    );
    let raw = Request::Display { render_node: dmabuf.render_node(), formats: dmabuf.raw_formats() };
    assert_eq!(Presentation::from_startup_request(VERSION, raw.clone()), Ok(Presentation::Dmabuf(dmabuf.clone())));
    assert_eq!(Presentation::from_startup_request(PRESENTATION_VERSION, raw), Ok(Presentation::Dmabuf(dmabuf)));
    assert_eq!(
        Presentation::from_startup_request(PRESENTATION_VERSION, Request::Display { render_node: 1, formats: vec![] }),
        Err(PresentationError::Display(DisplayError::EmptyFormats))
    );
    assert_eq!(
        Presentation::from_startup_request(PRESENTATION_VERSION, Request::Shutdown),
        Err(PresentationError::UnexpectedRequest { version: PRESENTATION_VERSION })
    );
}

#[test]
fn control_negotiation_retains_v6_linux_and_v7_and_gates_shm_on_v7() {
    let dmabuf = Presentation::Dmabuf(DmabufDisplay::from_raw(0xe280, vec![(0x3432_5241, 0)]).expect("dmabuf"));
    let v5 = [romacs_record::ClassRange::new(CLASS, NAME, 5..=5)];
    let v6 = [class()];
    let every = [control_class()];
    let v7 = [presentation_class()];
    let v8 = [romacs_record::ClassRange::new(CLASS, NAME, 6..=8)];
    let v11 = [romacs_record::ClassRange::new(CLASS, NAME, 11..=11)];

    // Legacy v6 peer supports Headless and Dmabuf, and is explicitly refused for Shm.
    assert_eq!(Presentation::Headless.agree_control(&v6), Ok(VERSION));
    assert_eq!(dmabuf.agree_control(&v6), Ok(VERSION));
    let shm_v6 = Presentation::Shm.agree_control(&v6).expect_err("v6 cannot do shm");
    assert!(shm_v6.contains("v6") && shm_v6.contains("v7") && shm_v6.contains("shared-memory"), "{shm_v6}");

    // Later peers negotiate their highest for every presentation mode.
    for (peer, highest) in [(&every, UNCACHED_VERSION), (&v8, WATCHED_VERSION), (&v7, PRESENTATION_VERSION)] {
        for presentation in [&Presentation::Headless, &Presentation::Shm, &dmabuf] {
            assert_eq!(presentation.agree_control(peer), Ok(highest));
        }
    }

    // Incompatible versions and missing/renamed classes are rejected explicitly.
    let renamed = [romacs_record::ClassRange::new(CLASS, "other", 6..=7)];
    for presentation in [&Presentation::Headless, &Presentation::Shm, &dmabuf] {
        assert!(presentation.agree_control(&v5).is_err());
        assert!(presentation.agree_control(&v11).is_err());
        assert!(presentation.agree_control(&[]).is_err());
        assert!(presentation.agree_control(&renamed).is_err());
    }

    // Startup request selection enforces agreed version semantics.
    assert_eq!(Presentation::Headless.startup_request(VERSION), Ok(None));
    assert_eq!(Presentation::Headless.startup_request(PRESENTATION_VERSION), Ok(None));
    assert_eq!(Presentation::Shm.startup_request(VERSION), Err(PresentationError::UnsupportedVersion { version: VERSION, presentation: "shm" }));
    assert_eq!(Presentation::Shm.startup_request(PRESENTATION_VERSION), Ok(Some(Request::SoftwareDisplay)));
    let req6 = dmabuf.startup_request(VERSION).expect("v6 dmabuf").expect("request");
    assert_eq!(Presentation::from_startup_request(VERSION, req6), Ok(dmabuf.clone()));
    let req7 = dmabuf.startup_request(PRESENTATION_VERSION).expect("v7 dmabuf").expect("request");
    assert_eq!(Presentation::from_startup_request(PRESENTATION_VERSION, req7), Ok(dmabuf.clone()));
    for version in [WATCHED_VERSION, PRIVATE_VERSION, UNCACHED_VERSION] {
        for presentation in [Presentation::Shm, dmabuf.clone()] {
            let request = presentation.startup_request(version).expect("compatible").expect("request");
            assert_eq!(Presentation::from_startup_request(version, request), Ok(presentation));
        }
    }

    // Frame class v5 and popup wire contract remain unchanged.
    assert_eq!(FRAME_VERSION, 5);
    assert_eq!(frame_class(), romacs_record::ClassRange::new(FRAME_CLASS, FRAME_NAME, 5..=5));
}
