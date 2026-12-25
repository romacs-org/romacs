//! What a retained layout keeps and shares. Under test the engine also
//! lays each refreshed frame out whole and compares (`Store::check`).
use super::{Color, Face, FaceHandle, FaceRun, LayoutEngine, Rng, TextSlice, WindowSnapshot, barred, face, frame, snapshot};
use romacs_display_protocol::{FrameGlyph, FrameGlyphBuffer, Px};
use romacs_layout_input::{ChildFrameSnapshot, FrameSnapshot, WindowEnd};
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
    window.faces = (0..12u8).map(|i| Face { pixel_size: 11.0 + f32::from(i), ..face("Liberation Mono", 11.0) }).collect::<Vec<_>>().into();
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

/// Child frame ID over a root, showing WINDOW inside its padding.
fn layer(id: u64, window: WindowSnapshot) -> ChildFrameSnapshot {
    let FrameSnapshot { width, height, mut windows, .. } = frame(vec![window]);
    for placed in &mut windows { (placed.x, placed.y) = (placed.x + 10, placed.y + 10); }
    ChildFrameSnapshot { id, x: 0, y: 0, width: width + 20, height: height + 20, border: 10, border_color: [0; 3], background: [20; 3],
        background_alpha: 1.0, windows, selection: None, radius: 8, glow: None, shadow: false, ground: None, pointer_passthrough: false, outline: None, cursor_color: None }
}

fn children(engine: &mut LayoutEngine, root: &FrameSnapshot, presentation: u64, selected: u64) -> (Vec<FrameGlyphBuffer>, Vec<WindowEnd>) {
    engine.layout_children(root, presentation, Some((selected, Color::WHITE))).unwrap()
}

/// The root's blink, a child frame moved over it and its new colours walk
/// no line of the child; a moved point lays none out.
#[test]
fn a_child_frame_is_laid_out_again_only_when_its_glyphs_change() {
    let mut engine = crate::test_fonts::engine();
    engine.store.check = false;
    let mut root = frame(vec![multilingual()]);
    root.children = [(7, 2), (8, 3)].map(|(id, window)| layer(id, WindowSnapshot { id: window, ..multilingual() })).into();
    let (first, _) = children(&mut engine, &root, 1, 2);
    let laid = engine.counts().0;
    std::sync::Arc::make_mut(&mut root.windows[0].snapshot).cursor_off = true;
    (root.children[0].x, root.children[0].background, root.children[0].selection) = (30, [40; 3], Some(0));
    let (again, _) = children(&mut engine, &root, 2, 2);
    assert_eq!(engine.counts().0, laid, "a child whose glyphs stayed was walked");
    assert!(shares_fonts(&first[0], &again[0]) && shares_fonts(&first[1], &again[1]));
    let identities = |frames: &[FrameGlyphBuffer]| [frames[0].layout_identity, frames[1].layout_identity];
    assert!(!identities(&first).contains(&0));
    assert_eq!(identities(&again), identities(&first), "the same glyphs are the same layout");
    assert_eq!((again[0].frame_placement.outer_in_parent().x(), again[0].background), (30.0, crate::color([40; 3])));
    std::sync::Arc::make_mut(&mut root.children[0].windows[0].snapshot).point_byte = 2;
    children(&mut engine, &root, 3, 2);
    let moved = engine.counts().0;
    assert!(moved.lines_served > laid.lines_served, "the cursor is placed again");
    assert_eq!((moved.lines_laid, moved.rows_wrapped), (laid.lines_laid, laid.rows_wrapped), "from the lines kept");
}

/// A rounded layer of two windows, a picker's input over its list, shows the
/// line between them without copying the rows it keeps. A blink is the same
/// layout; another line, or none, is another.
#[test]
fn a_blink_shares_the_rows_of_a_layer_of_two_windows() {
    let mut engine = crate::test_fonts::engine();
    let mut root = frame(vec![multilingual()]);
    let mut picker = ChildFrameSnapshot { border: 0, ..layer(7, WindowSnapshot { id: 2, ..multilingual() }) };
    let mut list = layer(7, WindowSnapshot { id: 3, ..multilingual() }).windows.remove(0);
    list.y += picker.windows[0].snapshot.height;
    picker.height += list.snapshot.height;
    let line = f32::from(u16::try_from(list.y).unwrap()) - 1.0;
    picker.windows.push(list);
    root.children = vec![picker];
    let (first, _) = children(&mut engine, &root, 1, 2);
    std::sync::Arc::make_mut(&mut root.children[0].windows[0].snapshot).cursor_off = true;
    let (blinked, _) = children(&mut engine, &root, 2, 2);
    for frame in [&first[0], &blinked[0]] {
        assert!(frame.rows.shares(&engine.children[0].frame.rows), "the kept rows were copied");
        let Some(FrameGlyph::Background { bounds, .. }) = frame.rows.last() else { panic!("no line between the windows") };
        assert_eq!((Px(bounds.y), Px(bounds.height)), (Px(line), Px(1.0)));
    }
    assert_eq!(blinked[0].layout_identity, first[0].layout_identity);
    root.children[0].background = [40; 3];
    let (tinted, _) = children(&mut engine, &root, 3, 2);
    root.children[0].radius = 0;
    let (square, _) = children(&mut engine, &root, 4, 2);
    assert!(square[0].len() < tinted[0].len(), "a square child parts no windows");
    assert!(tinted[0].layout_identity != first[0].layout_identity && square[0].layout_identity != tinted[0].layout_identity);
}

/// Change something of CHILD: its place, its dressing, its windows' size,
/// text, point or cursor.
fn change(rng: &mut Rng, child: &mut ChildFrameSnapshot) {
    let bounds: Vec<usize> = child.windows[0].snapshot.text.utf8.char_indices().map(|(at, _)| at).collect();
    match rng.below(8) {
        0 => (child.x, child.y) = (child.x + 7, child.y - 3),
        1 => child.radius = 8 - child.radius,
        2 => (child.background, child.background_alpha) = ([child.background[0] ^ 9; 3], 1.5 - child.background_alpha),
        3 => child.selection = child.selection.map_or(Some(0), |_| None),
        4 => child.cursor_color = child.cursor_color.map_or(Some([1, 2, 3]), |_| None),
        5 => (child.width, child.height) = (child.width + 5, child.height + 5),
        6 => *child = layer(child.id, snapshot(rng, child.windows[0].snapshot.id)),
        _ => {
            let window = std::sync::Arc::make_mut(&mut child.windows[0].snapshot);
            window.cursor_off = rng.chance(30);
            if !bounds.is_empty() { window.point_byte = *rng.pick(&bounds); }
        }
    }
}

/// Child frames changed, selected, removed, shown again and restacked paint
/// and end as an engine that kept none of them lays them out.
#[test]
fn retained_child_frames_equal_fresh_ones() {
    let mut engine = crate::test_fonts::engine();
    for seed in 1..40u64 {
        let mut rng = Rng(seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1);
        let mut root = frame(vec![snapshot(&mut rng, 1)]);
        let mut hidden: Vec<ChildFrameSnapshot> = (2..=4).map(|id| layer(id + 10, snapshot(&mut rng, id))).collect();
        for step in 0..12 {
            for child in &mut root.children { if rng.chance(50) { change(&mut rng, child); } }
            if rng.chance(40) && !root.children.is_empty() { hidden.push(root.children.remove(0)); }
            if rng.chance(60) && !hidden.is_empty() { root.children.push(hidden.remove(0)); }
            let (presentation, selected) = (seed * 100 + step, 1 + rng.next() % 4);
            let mut kept = children(&mut engine, &root, presentation, selected);
            assert_eq!(engine.children.len(), root.children.len(), "only the children shown are kept");
            engine.children.clear();
            let mut fresh = children(&mut engine, &root, presentation, selected);
            // Each fresh layout has an identity of its own.
            for frame in kept.0.iter_mut().chain(&mut fresh.0) { frame.layout_identity = 0; }
            assert!(kept == fresh, "seed {seed}, step {step}");
        }
    }
}
