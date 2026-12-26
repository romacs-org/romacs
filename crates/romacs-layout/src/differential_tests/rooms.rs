//! Lines in boxes that keep room (`:pad`), alone and nested, in every kind of
//! window: drawn as the whole layout draws them, and asked where they are drawn.
use super::{Rng, both, frame, snapshot};
use romacs_layout_input::{BidiPolicy, Block, BoxRoom, Extent, FaceHandle, Goal, OneColumn, PlacedPos, Prefix, PrefixRun, Query, Reply, Rooms, Sides, SliceView,
    WindowCtx, WindowEnd, WindowSnapshot};

fn sides(rng: &mut Rng) -> Sides {
    let mut side = || *rng.pick(&[0, 0, 3, 12, 40]);
    Sides { left: side(), top: side(), right: side(), bottom: side() }
}

/// Boxes over lines of TEXT within BYTES, DEPTH deep and one inside another.
fn nest(rng: &mut Rng, text: &str, bytes: std::ops::Range<usize>, depth: u8, blocks: &mut Vec<Block>) {
    let starts: Vec<_> = std::iter::once(bytes.start).chain(text[bytes.clone()].match_indices('\n').map(|(at, _)| bytes.start + at + 1)).collect();
    let mut at = 0;
    while at < starts.len() && depth < 3 {
        let end = (at + 1 + rng.below(4)).min(starts.len());
        let to = starts.get(end).copied().unwrap_or(bytes.end);
        if starts[at] < to && rng.chance(70) {
            blocks.push(Block { bytes: starts[at]..to, depth, face: rng.chance(60).then_some(FaceHandle(1)), edge: rng.chance(50), rail: None,
                extent: *rng.pick(&[Extent::Full, Extent::Fit]), radius: 4.0, left: 0.0, inset_right: 0.0, bleed: (0.0, [0.0; 2]),
                room: BoxRoom { pad: sides(rng), ..BoxRoom::default() }, columns: vec![], rule: None,
                open: [at == 0 && rng.chance(10), end == starts.len() && rng.chance(10)], selected: None });
            nest(rng, text, starts[at]..to, depth + 1, blocks);
        }
        at = end;
    }
}

/// A generated window with boxes, some of its words in Greek and Hebrew.
fn window(rng: &mut Rng) -> WindowSnapshot {
    let mut window = snapshot(rng, 1);
    // As long as the words they are for: nothing else in the window moves.
    for (word, other) in [("display", "ώρα7"), ("streamed", "שלום"), ("wraps", "אב1"), ("line", "εξ")] {
        if rng.chance(50) { window.text.utf8 = window.text.utf8.replace(word, other); }
    }
    let text = window.text.utf8.clone();
    let floor = |at: usize| text.floor_char_boundary(at);
    for run in &mut window.text.face_runs { run.bytes = floor(run.bytes.start)..floor(run.bytes.end); }
    window.text.face_runs.retain(|run| !run.bytes.is_empty());
    for flip in &mut window.wrap_flips { *flip = floor(*flip); }
    window.wrap_flips.dedup();
    for label in window.line_numbers.iter_mut().flat_map(|numbers| &mut numbers.labels) { label.0 = floor(label.0); }
    (window.start_byte, window.point_byte) = (floor(window.start_byte), floor(window.point_byte));
    window.bidi = if rng.chance(20) { BidiPolicy::fixed(rng.chance(50)) } else { BidiPolicy::default() };
    nest(rng, &text, 0..text.len(), 0, &mut window.blocks);
    window.blocks.sort_by_key(|block| block.depth);
    if rng.chance(30) {
        let mark = |text: &str| Some(std::sync::Arc::new(Prefix::Text(text.chars().map(|ch| (ch, FaceHandle(1))).collect())));
        window.prefixes.push(PrefixRun { bytes: 0..text.len() + 1, line: mark("* "), wrap: mark("  ") });
    }
    window
}

#[test]
fn generated_boxes_with_room_lay_out_as_whole() {
    let mut engine = crate::test_fonts::engine();
    for seed in 1..400u64 {
        let mut rng = Rng(seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1);
        let mut window = window(&mut rng);
        // Some pictures wider than any room.
        for image in &mut window.images { if rng.chance(30) { (image.width, image.source.2, image.full.0) = (602, 600, 600); } }
        both(&mut engine, &frame(vec![window]), seed);
    }
}

fn ask(engine: &mut crate::LayoutEngine, window: &WindowSnapshot, body_height: f32, query: Query) -> Reply {
    let rooms = Rooms::of(&window.blocks, &window.text.utf8);
    let view = SliceView { prefixes: &window.prefixes, rooms: &rooms, ..SliceView::with_elements(&window.text, &window.stretches, &window.images, &window.wrap_flips) };
    let frame = frame(vec![]);
    let ctx = WindowCtx { bidi: window.bidi.clone(), window_id: window.id, width: window.width, body_height, vscroll_px: window.vscroll_px,
        hscroll: window.hscroll, wrap: window.wrap, tab_width: window.tab_width, left_fringe: window.chrome.left_fringe,
        right_fringe: window.chrome.right_fringe, line_glyphs: [None; 2], line_numbers: window.line_numbers.as_ref(), spacing: window.spacing,
        faces: &window.faces, start_byte: Some(window.start_byte), point_byte: Some(window.point_byte), font_selection: frame.font_selection,
        font_alternatives: &frame.font_alternatives, fontsets: &frame.fontsets, no_font: &frame.no_font };
    let Ok(reply) = engine.query(&view, &ctx, &OneColumn, query) else { panic!("{query:?} is refused") };
    reply
}

/// Where WINDOW's point is, as asked, and where a click there finds it.
fn asked(engine: &mut crate::LayoutEngine, window: &WindowSnapshot, end: &WindowEnd) -> Option<(PlacedPos, PlacedPos)> {
    let start = window.start_byte;
    let Reply::Visible(place) = ask(engine, window, end.body_height, Query::Visible { start, pos: Some(window.point_byte) }) else { unreachable!() };
    let place = place?;
    let (x, y) = (place.rect[0] + place.rect[2] / 2.0, place.rect[1] + place.rect[3] / 2.0);
    let Reply::PositionAtXy(hit) = ask(engine, window, end.body_height, Query::PositionAtXy { win_start: start, x, y }) else { unreachable!() };
    Some((place, hit?))
}

fn lay_out(engine: &mut crate::LayoutEngine, window: &WindowSnapshot) -> WindowEnd {
    let Ok(mut ends) = engine.lay_out(&frame(vec![window.clone()]), &OneColumn) else { panic!("the window is refused") };
    ends.remove(0)
}

/// The rows from WINDOW's start on, as asked, are those drawn.
fn spans_what_is_drawn(engine: &mut crate::LayoutEngine, window: &WindowSnapshot, seed: u64) {
    let window = WindowSnapshot { height: 5000, vscroll_px: 0, ..window.clone() };
    let end = lay_out(engine, &window);
    let whole = Query::RowsBetween { row_start: true, from: window.start_byte, to: window.text.utf8.len(), y_limit: Some(end.body_height) };
    let Reply::RowsBetween(asked) = ask(engine, &window, end.body_height, whole) else { unreachable!() };
    assert_eq!(asked.rows, end.rows, "seed {seed}");
}

#[test]
fn a_place_is_asked_for_and_clicked_where_it_is_drawn() {
    let mut engine = crate::test_fonts::engine();
    let mut seen = 0;
    for seed in 1..200u64 {
        let mut rng = Rng(seed.wrapping_mul(0x2545_f491_4f6c_dd1d) | 1);
        let mut window = window(&mut rng);
        window.start_byte = window.text.utf8[..window.start_byte].rfind('\n').map_or(0, |at| at + 1);
        // A label inside a line has no width of its own in a question.
        window.line_numbers = None;
        let bounds: Vec<_> = window.text.utf8.char_indices().map(|(at, _)| at).filter(|&at| at >= window.start_byte).collect();
        spans_what_is_drawn(&mut engine, &window, seed);
        for _ in 0..8 {
            if bounds.is_empty() { break; }
            window.point_byte = *rng.pick(&bounds);
            let end = &lay_out(&mut engine, &window);
            let Some((place, hit)) = asked(&mut engine, &window, end) else { continue };
            let Some(row) = end.rows.iter().rfind(|row| row.start <= window.point_byte) else { panic!("seed {seed}: the row asked for is not drawn") };
            assert_eq!((place.row_start, place.row_y, place.row_height), (row.start, row.y, row.height), "seed {seed} at {}", window.point_byte);
            let Reply::XOf(x) = ask(&mut engine, &window, end.body_height, Query::XOf { pos: window.point_byte }) else { unreachable!() };
            assert_eq!(Some(x), end.point, "seed {seed} at {}", window.point_byte);
            assert_eq!((hit.row_start, hit.row_y), (row.start, row.y), "seed {seed} at {}", window.point_byte);
            // Only a letter in view is sure to be the glyph in the middle.
            let letter = window.text.utf8[window.point_byte..].chars().next().is_some_and(char::is_alphabetic);
            if !letter || place.rect[2] < 4.0 || place.left_hidden || place.right_hidden { continue; }
            let Reply::PositionAt(at) = ask(&mut engine, &window, end.body_height, Query::PositionAt { row_start: row.start, goal: Goal::Text(place.text_x + 1.0) }) else { unreachable!() };
            assert_eq!((hit.byte, at), (window.point_byte, window.point_byte), "seed {seed} in {}", &window.text.utf8[row.start..]);
            seen += 1;
        }
    }
    assert!(seen > 300, "{seen}");
}
