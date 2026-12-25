use super::*;
use super::look::screen_face;
use super::screen::{rgb, wrapped};
use romacs_display_protocol::text_animation::TextAnimationKind;
use romacs_layout_input::{Face, FaceHandle, StretchWidth};

/// The screen's face in the default face's font, 14 points of Iosevka
/// (lisp/session/romacs-startup.el; `world::LaunchFont` without a launch
/// font), with Romacs's fonts registered as the GUI registers them.
fn face() -> Face {
    static REGISTERED: std::sync::Once = std::sync::Once::new();
    REGISTERED.call_once(|| assert_eq!(crate::fonts::register_bundled_fonts(), Vec::<String>::new()));
    screen_face("Iosevka".into(), 14.0 * 96.0 / 72.0)
}

/// The screen as a restart that gave COLOURS, or a cold start, draws it.
fn look(colours: Option<&str>) -> Look {
    let Face { family, pixel_size, .. } = face();
    Look::new((family, pixel_size), colours.and_then(Colours::read))
}

#[test]
fn screen_face_matches_bare_vm_default_face() {
    let size = 14.0 * 96.0 / 72.0;
    let expected = Face { family: "Iosevka".into(), pixel_size: size, ..romacs_vm::Vm::new().display_default_face().unwrap() };
    assert_eq!(screen_face("Iosevka".into(), size), expected);
}

#[test]
fn stop_wakes_sleeping_waiter_immediately() {
    let stop = Wake::default();
    let waiter = stop.clone();
    let started = Instant::now();
    let handle = std::thread::spawn(move || waiter.wait_timeout(Duration::from_secs(10)));
    std::thread::sleep(Duration::from_millis(5));
    stop.signal(Signal::Stop);
    assert!(handle.join().unwrap());
    assert!(started.elapsed() < Duration::from_secs(1), "waiter did not wake promptly");
}

#[test]
fn a_restored_buffer_wakes_the_painter_even_while_it_paints() {
    let mut report = Report { restored: Some(0.0), ..Report::new(Profile::default()) };
    let painter = report.painter.clone();
    let started = Instant::now();
    // Before the painter waits: it was painting, and must not miss it.
    report.step("restore", "Restoring windows 2/2", false, Some((2, 2)));
    assert!(!painter.wait_timeout(Duration::from_secs(10)), "news is no stop");
    assert!(started.elapsed() < Duration::from_secs(1), "the painter slept through the last buffer");
    assert!(!painter.wait_timeout(Duration::from_millis(1)), "looked at once, not again");
    painter.signal(Signal::Stop);
    painter.signal(Signal::Look);
    assert!(painter.wait_timeout(Duration::from_secs(10)), "a stop stays one");
}

fn profile(events: &[(&str, f64)]) -> Profile {
    Profile { events: events.iter().map(|(k, t)| ((*k).to_owned(), *t)).collect() }
}

fn seen(events: &[(&str, f64)]) -> Vec<(String, f64)> { profile(events).events }

#[test]
fn the_bar_moves_with_the_clock_between_the_events_it_reached() {
    let last = profile(&[("world-open", 1.0), ("init", 2.0), ("init#2", 3.0), ("first-frame", 4.0)]);
    assert_eq!(fraction(&last, &[], 0.5).to_bits(), 0.125_f64.to_bits(), "before any event: the clock, up to the first");
    assert_eq!(fraction(&last, &[], 3.0).to_bits(), 0.25_f64.to_bits(), "and no further than the first event's time");
    assert_eq!(fraction(&last, &seen(&[("world-open", 0.2)]), 0.2).to_bits(), 0.25_f64.to_bits(), "an event early: its place at once");
    assert_eq!(fraction(&last, &seen(&[("world-open", 1.0), ("init", 1.5)]), 2.5).to_bits(), 0.625_f64.to_bits());
    assert_eq!(fraction(&last, &seen(&[("world-open", 1.0), ("init", 1.5)]), 9.0).to_bits(), 0.75_f64.to_bits(), "late: held at the next event");
    assert_eq!(fraction(&last, &seen(&[("init", 0.5), ("world-open", 1.0)]), 1.0).to_bits(), 0.5_f64.to_bits(), "events that changed places: never back");
}

#[test]
fn an_event_the_last_launch_lacked_holds_the_bar_and_it_never_fills() {
    let last = profile(&[("a", 1.0), ("b", 2.0)]);
    let before = fraction(&last, &seen(&[("a", 1.0)]), 1.5);
    assert_eq!(fraction(&last, &seen(&[("a", 1.0), ("new", 1.5)]), 1.5).to_bits(), before.to_bits());
    assert_eq!(fraction(&last, &seen(&[("a", 1.0), ("b", 2.0)]), 60.0).to_bits(), CAP.to_bits());
    let first = |elapsed| fraction(&Profile::default(), &[], elapsed);
    assert_eq!(first(FIRST_GUESS).to_bits(), 0.5_f64.to_bits(), "a first launch paces by a guess");
    assert!(first(20.0) < first(40.0) && first(40.0) < CAP, "and never fills");
}

#[test]
fn repeated_stages_count_and_a_profile_round_trips() {
    let mut taken = Report::new(Profile::default());
    taken.step("init", "Loading your init: org", false, None);
    taken.step("init", "", false, None);
    taken.step("restore", "Restoring windows 1/4", false, None);
    taken.step("restore", "Restoring windows 2/4", false, None);
    assert_eq!(taken.label, "Restoring windows 2/4", "a step that counts has the one line");
    taken.phase("user-init");
    assert_eq!(taken.seen.iter().map(|(k, _)| k.as_str()).collect::<Vec<_>>(), ["init", "init#2", "restore", "restore#2", "user-init"]);
    assert_eq!((taken.steps.len(), taken.label.as_str()), (0, "Finishing your init"));
    let dir = std::env::temp_dir().join(format!("romacs-loading-{}", std::process::id()));
    let path = dir.join("launch-profile.json");
    let written = profile(&[("world-open", 0.25), ("first-frame", 1.5)]);
    written.write(&path).expect("written");
    assert_eq!(Profile::read(&path), written);
    let _ = std::fs::remove_dir_all(dir);
}

fn loading_steps() -> [Step; 2] {
    [
        Step { stage: "agents".into(), label: "Agents".into() },
        Step { stage: "restore".into(), label: "Restoring buffers".into() },
    ]
}

/// The pixels of each part of FRAME's bar.
fn bar(frame: &romacs_layout_input::FrameSnapshot) -> Vec<i64> {
    frame.windows[0].snapshot.stretches.iter().filter(|stretch| stretch.rule == Some(romacs_layout_input::RuleStyle::Accent)).map(|stretch| {
        let StretchWidth::Width { width, .. } = stretch.width else { panic!("a line as wide as its columns") };
        width
    }).collect()
}

#[test]
fn the_screen_says_what_startup_does_over_its_bar() {
    let face = face();
    let steps = loading_steps();
    let (frame, _) = snapshot(&look(None), (800, 600), (20, 10), &Shown { reduced: false, scale: 1.0, label: "Loading your init: org", filled: 0.5, steps: &steps, error: None });
    let text = &frame.windows[0].snapshot.text.utf8;
    assert!(text.contains("Loading your init: org"));
    // One solid line, its fill and its track as thick.
    assert_eq!(bar(&frame), [i64::from(BAR / 2) * 10; 2], "one bar");
    let ends = [0.0, 1.0].map(|filled| {
        bar(&snapshot(&look(None), (800, 600), (20, 10), &Shown { reduced: false, scale: 1.0, label: "x", filled, steps: &[], error: None }).0)
    });
    assert_eq!(ends, [[i64::from(BAR) * 10], [i64::from(BAR) * 10]], "an empty one is all track, a full one has none");
    assert!(text.contains("✗ Agents") && text.contains("✗ Restoring buffers"));
    let cell = romacs_layout::LayoutEngine::new().unwrap().frame_metrics(&face).unwrap();
    let long = format!("{}\n{}", "e".repeat(600), "f".repeat(20));
    for (width, height) in [(1280, 900), (800, 600), (1600, 1000), (640, 1400)] {
        for (steps, error) in [(&[][..], None), (&steps[..], Some(long.as_str()))] {
            let (frame, _) = snapshot(&look(None), (width, height), cell, &Shown { reduced: false, scale: 1.0, label: "x", filled: 0.0, steps, error });
            let rows = frame.windows[0].snapshot.text.utf8.lines().count();
            assert!(u32::try_from(rows).expect("rows") * cell.0 <= height, "{width}x{height}: {rows} rows of {} px", cell.0);
        }
    }
}

/// The screen draws every character, the logo's braille, the bar's and
/// the words', in its face's own font: none waits for a platform
/// fallback.
#[test]
fn the_screen_draws_every_character_in_its_faces_own_font() {
    let face = face();
    let mut engine = romacs_layout::LayoutEngine::new().unwrap();
    let cell = engine.frame_metrics(&face).unwrap();
    let steps = loading_steps();
    let (screen, _) = snapshot(&look(None), (1280, 900), cell, &Shown { reduced: false, scale: 1.0, label: "Loading your init: org", filled: 0.5,
                                                           steps: &steps, error: None });
    let (frame, _) = engine.layout_frame(&std::rc::Rc::new(screen.clone()), 1, None).unwrap();
    let drawn: Vec<(char, bool)> = frame.char_fonts.iter().flat_map(|(id, chars)| {
        let own = frame.faces.get(id).and_then(|face| face.default_resolved_font_id);
        chars.iter().map(move |(&ch, glyph)| (ch, Some(glyph.resolved_font_id) == own))
    }).collect();
    assert!(drawn.iter().any(|&(ch, _)| ('\u{2800}'..='\u{28FF}').contains(&ch)), "the logo's braille is laid out");
    let fallen: Vec<char> = drawn.iter().filter(|(_, own)| !own).map(|&(ch, _)| ch).collect();
    assert!(fallen.is_empty(), "drawn in another font: {fallen:?}");
}

#[test]
fn a_failed_startup_says_where_and_why_and_its_bar_stops() {
    let mut report = Report::new(Profile::default());
    report.phase("world-restored");
    let first = report.now();
    std::thread::sleep(Duration::from_millis(20));
    assert!(report.now().filled > first.filled, "a first launch's bar moves with the clock");
    report.fail("lisp/session/romacs-loadup-bootstrap.el: No such file or directory", None);
    let failed = report.now();
    assert_eq!(failed.label, FAILED);
    assert_eq!(failed.steps, [Step { stage: FAILED_STAGE.into(), label: "Starting Lisp".into() }]);
    assert_eq!(failed.error.as_deref(), Some("lisp/session/romacs-loadup-bootstrap.el: No such file or directory"));
    std::thread::sleep(Duration::from_millis(20));
    assert_eq!(report.now(), failed, "nothing moves once startup failed");
    let (frame, _) = snapshot(&look(None), (800, 600), (20, 10), &Shown { reduced: false, scale: 1.0, label: &failed.label, filled: failed.filled,
                                                               steps: &failed.steps, error: failed.error.as_deref() });
    let text = &frame.windows[0].snapshot.text.utf8;
    let (failed_at, error_at) = (text.find("✗ Starting Lisp").expect("the failed step"), text.find("lisp/session/").expect("the error"));
    assert!(text.contains(FAILED) && failed_at < error_at, "{text}");
    let red = frame.windows[0].snapshot.faces.iter().position(|f| f.foreground == rgb(FAILED_COLOUR)).expect("a red face");
    let red = FaceHandle(u32::try_from(red).expect("a face index"));
    assert!(frame.windows[0].snapshot.text.face_runs.iter().any(|run| run.face == red
        && text[run.bytes.clone()] == *"✗ Starting Lisp"), "the failed step is red");
}

#[test]
fn a_failure_after_a_noted_lisp_error_shows_that_error_first() {
    let mut report = Report::new(Profile::default());
    report.fail("void-function romacs-gui-split", Some("session/romacs-startup.el: line 1 form 1: broken on purpose"));
    assert_eq!(report.now().error.as_deref(),
               Some("session/romacs-startup.el: line 1 form 1: broken on purpose\n\nThen: void-function romacs-gui-split"));
    let mut alone = Report::new(Profile::default());
    alone.fail("x.el: line 1 form 1: gone", Some("x.el: line 1 form 1: gone"));
    assert_eq!(alone.now().error.as_deref(), Some("x.el: line 1 form 1: gone"), "a failure that is the noted error says it once");
}

#[test]
fn a_short_window_shows_a_failure_s_words_before_the_logo() {
    let face = face();
    let cell = romacs_layout::LayoutEngine::new().unwrap().frame_metrics(&face).unwrap();
    let steps = [Step { stage: "agents".into(), label: "Agents".into() },
                 Step { stage: "init".into(), label: "Loading your init".into() },
                 Step { stage: FAILED_STAGE.into(), label: "Starting Lisp".into() }];
    let error = format!("{}\nNo such file or directory", "x".repeat(300));
    for lines in [4, 5, 8, 10] {
        let height = lines * cell.0;
        let (frame, _) = snapshot(&look(None), (800, height), cell, &Shown { reduced: false, scale: 1.0, label: FAILED, filled: 0.1, steps: &steps,
                                                                 error: Some(&error) });
        let text = &frame.windows[0].snapshot.text.utf8;
        let rows = text.lines().count();
        assert!(u32::try_from(rows).expect("rows") * cell.0 <= height, "{lines} lines: {rows} rows\n{text}");
        assert!(text.trim_start().starts_with(FAILED), "no logo above the words: {text}");
        assert!(text.contains("✗ Starting Lisp") && text.contains("xxx"), "{lines} lines: {text}");
        assert_eq!(text.contains("Agents"), lines >= 6, "{lines} lines: the other steps, where they fit: {text}");
        assert_eq!(text.contains("Loading your init"), lines >= 6, "{lines} lines: an earlier failed step too: {text}");
    }
}

#[test]
fn an_error_wraps_to_the_screen_and_stops_at_its_rows() {
    assert_eq!(wrapped("abcdef\n\nxyz", 4, 8), ["abcd", "ef", "", "xyz"]);
    assert_eq!(wrapped(&"x".repeat(25), 10, 2), ["x".repeat(10), format!("{}…", "x".repeat(9))]);
    assert_eq!(wrapped("ab\ncd\nef", 4, 2), ["ab", "cd…"]);
    assert_eq!(wrapped("abc", 0, 8), ["a", "b", "c"]);
}

#[test]
fn the_launch_scene_covers_only_the_logo_and_stops_for_reduced_motion_or_failure() {
    let mut shown = Shown { reduced: false, scale: 1.0, label: "Loading your init", filled: 0.25, steps: &[], error: None };
    let (screen, logo) = snapshot(&look(None), (800, 600), (20, 10), &shown);
    let logo = logo.expect("the logo fits");
    assert!(logo.kind.scened() && logo.moving && !logo.still);
    assert_eq!(logo.fps, 0, "software and GPU refusal keep the laid-out still");
    let text = &screen.windows[0].snapshot.text.utf8;
    assert_eq!(text.lines().nth(logo.rows as usize + 1).unwrap().trim(), shown.label);
    shown.label = "Restoring buffers";
    shown.scale = 0.8;
    let (_, resized) = snapshot(&look(None), (600, 400), (20, 10), &shown);
    assert!(logo.continues(&resized.unwrap()), "resize and progress keep the clock");
    for (reduced, error) in [(true, None), (false, Some("Startup error"))] {
        shown.reduced = reduced;
        shown.error = error;
        let (_, frozen) = snapshot(&look(None), (800, 600), (20, 10), &shown);
        let frozen = frozen.unwrap();
        assert!(frozen.still && !frozen.moving);
    }
    assert!(snapshot(&look(None), (800, 80), (20, 10), &shown).1.is_none());
}

/// Catppuccin Latte's, as `romacs-restart--launch-colours` writes them.
const LIGHT: &str = "#eff1f5 #4c4f69 #1e66f5 #4c4f69";

#[test]
fn a_restart_s_screen_is_in_the_colours_it_was_given() {
    let steps = [Step { stage: "init".into(), label: "Your init".into() }];
    let drawn = |colours, reduced| {
        let shown = Shown { reduced, scale: 1.0, label: "Restoring windows 6/12", filled: 0.5, steps: &steps, error: None };
        let (screen, logo) = snapshot(&look(colours), (1280, 900), (20, 10), &shown);
        let TextAnimationKind::LaunchLogo { colours } = logo.unwrap().kind else { panic!("no logo") };
        (screen.windows[0].snapshot.faces.clone(), colours)
    };
    let (faces, logo) = drawn(Some(LIGHT), true);
    let (ground, text, mark) = ([0xef, 0xf1, 0xf5], [0x4c, 0x4f, 0x69], [0x1e, 0x66, 0xf5]);
    assert_eq!((logo.mark, logo.ribbon, logo.word), (mark, Some(mark), text));
    assert!(faces.iter().all(|face| face.background == ground), "one ground: {faces:?}");
    assert!(faces.iter().any(|face| face.foreground == mark), "the bar's and the still mark's");
    // The words, the bar's track, its fill and a failed step stand off a
    // light ground.
    for face in faces.iter() {
        let far = face.foreground.iter().zip(ground).map(|(ink, ground)| u32::from(ground.abs_diff(*ink))).sum::<u32>();
        assert!(far > 200, "{:?} on {ground:?}", face.foreground);
    }
    let cold = drawn(None, true);
    assert!(cold.0.iter().all(|face| face.background == [0; 3]) && cold.0[0].foreground == [0xff; 3]);
    assert!(cold.0.iter().any(|face| face.foreground == rgb(FAILED_COLOUR)));
    for bad in ["", "#eff1f5 #4c4f69 #1e66f5", "#eff1f5 #4c4f69 #1e66f5 #4c4f69 #4c4f69", "#eff1f5 #4c4f69 #1e66f5 #4c4f6", "#eff1f5 #4c4f69 #1e66f5 #+c4f69",
                "eff1f5 4c4f69 1e66f5 4c4f69", "white black red blue"] {
        assert_eq!(Colours::read(bad), None, "{bad:?}");
        assert_eq!(drawn(Some(bad), true), cold, "{bad:?} is as a cold start");
    }
}

/// Whole cells put the bar and the words up to half a cell left of the
/// wordmark, which is in the middle to the pixel.
#[test]
fn every_row_is_in_the_middle_to_the_pixel() {
    for width in [1280, 1290] {
        let steps = [Step { stage: "init".into(), label: "Your init".into() }];
        let shown = Shown { reduced: false, scale: 1.0, label: "Starting Lisp", filled: 0.5, steps: &steps, error: None };
        let (screen, logo) = snapshot(&look(None), (width, 900), (20, 10), &shown);
        let (window, cols) = (&screen.windows[0].snapshot, i64::from(logo.expect("the logo").cols));
        let mut rows = window.text.utf8.lines().rev().take(3).map(|row| i64::try_from(row.trim_start().chars().count()).unwrap()).collect::<Vec<_>>();
        rows[1] = bar(&screen).iter().sum::<i64>() / 10;
        let starts = window.stretches.iter().rev().filter(|stretch| stretch.rule.is_none()).map(|stretch| stretch.width).collect::<Vec<_>>();
        assert_eq!(rows[1], i64::from(BAR), "the bar");
        assert_eq!(starts, rows.iter().map(|row| StretchWidth::AlignTo((cols - row) * 10 / 2, romacs_layout_input::AlignEdge::Left)).collect::<Vec<_>>(), "{width}");
        assert!(window.stretches.iter().all(|stretch| window.text.utf8.as_bytes()[stretch.byte] == b' '));
    }
}

/// The bar stood at its end while the words said 0/12.
#[test]
fn a_restart_s_bar_follows_its_buffers_and_never_runs_back() {
    let begun = |restored| Report { restored, ..Report::new(profile(&[("init", 0.5), ("first-frame", 0.500_001)])) };
    let mut report = begun(Some(0.0));
    report.step("init", "Loading your init", false, None);
    let mut last = report.now().filled;
    assert_eq!(last.to_bits(), (CAP / 2.0).to_bits(), "startup's half");
    for done in 0..=12 {
        report.step("restore", &format!("Restoring windows {done}/12"), false, Some((done, 12)));
        let filled = report.now().filled;
        let due = CAP / 2.0 + f64::from(done) / 12.0 * (1.0 - CAP / 2.0);
        assert!(filled >= last && (filled - due).abs() < 1e-9, "{done}/12: {last} to {filled}, not {due}");
        last = filled;
    }
    // The unseen buffers' count, which has no words: the bar stays full.
    report.step("restore", "", false, Some((3, 12)));
    assert_eq!((report.now().filled.to_bits(), report.now().label.as_str()), (1.0_f64.to_bits(), "Restoring windows 12/12"));
    assert!(report.now().filled >= last, "never back");
    // A cold start's bar is its profile's alone.
    let mut cold = begun(None);
    cold.step("init", "Loading your init", false, None);
    cold.step("restore", "", false, Some((0, 12)));
    assert_eq!(cold.now().filled.to_bits(), CAP.to_bits());
}
