//! What a retained layout keeps and shares. Under test the engine also
//! lays each refreshed frame out whole and compares (`Store::check`).
use super::{Color, Face, FaceHandle, FaceRun, LayoutEngine, Rng, TextSlice, WindowSnapshot, barred, face, frame, snapshot};
use romacs_display_protocol::FrameGlyphBuffer;
use romacs_layout_input::FrameSnapshot;
use std::rc::Rc;

const CURSOR: Option<(u64, Color)> = Some((1, Color::WHITE));

/// Whether A and B hold the same four font tables, none of them copied.
fn shares_fonts(a: &FrameGlyphBuffer, b: &FrameGlyphBuffer) -> bool {
    a.faces.shares(&b.faces) && a.fonts.shares(&b.fonts) && a.char_fonts.shares(&b.char_fonts)
        && a.shaped_clusters.shares(&b.shaped_clusters)
}

fn paint(engine: &mut LayoutEngine, frame: &FrameSnapshot, presentation: u64) -> FrameGlyphBuffer {
    engine.layout_frame(&Rc::new(frame.clone()), presentation, CURSOR).unwrap().0
}

/// Plain, multilingual and emoji text in window 1.
fn multilingual() -> WindowSnapshot {
    let mut window = snapshot(&mut Rng(5), 1);
    window.text = TextSlice { utf8: "ascii Ж 漢字 \u{2764}\u{FE0F} שלום".into(), face_runs: vec![], raw: vec![], extends: vec![] };
    (window.start_byte, window.point_byte, window.line_numbers) = (0, 0, None);
    (window.stretches, window.images, window.wrap_flips) = (vec![], vec![], vec![]);
    window
}

/// A blink and a moved point send the font tables of the frame before,
/// under a pane header too.
#[test]
fn a_cursor_only_frame_copies_no_font_table() {
    let mut engine = crate::test_fonts::engine();
    let mut window = multilingual();
    for header in [false, true] {
        let input = |window: &WindowSnapshot| if header { barred(window, "12:00") } else { frame(vec![window.clone()]) };
        let first = paint(&mut engine, &input(&window), 1);
        assert!(!first.char_fonts.is_empty());
        window.cursor_off = true;
        assert!(shares_fonts(&first, &paint(&mut engine, &input(&window), 2)), "a blink copied a table");
        (window.cursor_off, window.point_byte) = (false, 2);
        assert!(shares_fonts(&first, &paint(&mut engine, &input(&window), 3)), "a moved point copied a table");
        window.point_byte = 0;
    }
}

/// A receiver that edits its frame's tables, as a face transition does,
/// leaves the engine's as they were.
#[test]
fn a_receivers_edit_stays_out_of_the_retained_frame() {
    let mut engine = crate::test_fonts::engine();
    let input = frame(vec![multilingual()]);
    let mut sent = paint(&mut engine, &input, 1);
    sent.faces.clear();
    sent.char_fonts.clear();
    let again = paint(&mut engine, &input, 2);
    assert!(!again.faces.is_empty() && !again.char_fonts.is_empty());
}

/// Bars painted again over windows in many sizes and fallback fonts take
/// back what the bars before added, and nothing of the windows'.
#[test]
fn a_changed_bar_keeps_every_window_font() {
    let mut engine = crate::test_fonts::engine();
    let mut window = multilingual();
    window.text.utf8 = "Жé ".repeat(12);
    window.faces = (0..12u8).map(|i| Face { pixel_size: 11.0 + f32::from(i), ..face("Liberation Mono", 11.0) }).collect();
    window.text.face_runs = (0..12u32).map(|i| { let at = 5 * i as usize; FaceRun { bytes: at..at + 4, face: FaceHandle(i) } }).collect();
    let alone = paint(&mut engine, &frame(vec![window.clone()]), 1);
    assert!(alone.fonts.len() >= 12, "each size is a font of its own");
    for (step, header) in ["12:00", "Ж 12:01", "漢 12:02", "12:03"].into_iter().enumerate() {
        // `Store::check` compares each refresh with a whole layout.
        let painted = paint(&mut engine, &barred(&window, header), step as u64 + 2);
        assert!(alone.fonts.keys().all(|id| painted.fonts.contains_key(id)), "{header}: a window's font went");
    }
}

/// Panes of one buffer, window N showing its own point.
fn panes(count: u64) -> FrameSnapshot {
    let mut window = multilingual();
    window.text.utf8 = "one line\nanother line\nand a third".into();
    window.mode_line = Some(TextSlice { utf8: "-:--  band".into(), face_runs: vec![], raw: vec![], extends: vec![] });
    frame((1..=count).map(|id| WindowSnapshot { id, ..window.clone() }).collect())
}

/// Give window AT of FRAME its point at byte POINT.
fn move_point(frame: &mut FrameSnapshot, at: usize, point: usize) {
    std::sync::Arc::make_mut(&mut frame.windows[at].snapshot).point_byte = point;
}

/// Point moving in one pane lays out that pane's lines alone, however many
/// others the frame shows.
#[test]
fn a_moved_point_walks_its_own_window_alone() {
    let lines = |count: u64| {
        let mut engine = crate::test_fonts::engine();
        let mut frame = panes(count);
        paint(&mut engine, &frame, 1);
        engine.store.check = false;
        let before = engine.counts().0;
        move_point(&mut frame, 0, 12);
        paint(&mut engine, &frame, 2);
        let after = engine.counts().0;
        after.lines_served + after.lines_laid - before.lines_served - before.lines_laid
    };
    let one = lines(1);
    assert!(one > 0, "the window whose point moved is walked");
    assert_eq!([lines(4), lines(16)], [one, one]);
}

/// Points move in some of several generated windows, one of which has no
/// cursor, bars changing now and then: cursors keep the windows' order and
/// each frame and its ends equal a whole layout's.
#[test]
fn points_moving_in_some_windows_lay_out_as_whole() {
    let mut engine = crate::test_fonts::engine();
    for seed in 1..30u64 {
        let mut rng = Rng(seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1);
        let mut windows: Vec<WindowSnapshot> = (1..=4).map(|id| snapshot(&mut rng, id)).collect();
        let band = TextSlice { utf8: "band".into(), face_runs: vec![], raw: vec![], extends: vec![] };
        for (at, window) in windows.iter_mut().enumerate() { window.mode_line = (at != 2).then(|| band.clone()); }
        for step in 0..8 {
            for window in &mut windows {
                if rng.chance(60) { continue; }
                let bounds: Vec<usize> = window.text.utf8.char_indices().map(|(at, _)| at).collect();
                if !bounds.is_empty() { window.point_byte = *rng.pick(&bounds); }
            }
            let mut input = frame(windows.clone());
            if seed % 2 == 0 {
                let text = TextSlice { utf8: format!("{}:0", step / 2), face_runs: vec![], raw: vec![], extends: vec![] };
                super::with_header(&mut input, text, vec![face("Liberation Sans", 16.0)], romacs_layout_input::BandMarks::default());
            }
            paint(&mut engine, &input, seed * 100 + step);
        }
    }
}
