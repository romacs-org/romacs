//! Boxes behind the text (`TextBlock`): what they paint and where they are
//! cut, and that rows kept across frames draw over them as a frame drawn
//! whole does, while the boxes grow, move, recolour and go.
use super::*;
use romacs_display_protocol::FrameGlyphBuilder;
use romacs_display_protocol::frame_glyphs::{RoundBox, Selected, StretchLook, TextBlock};
use romacs_display_protocol::types::Rect;
use romacs_renderer_wgpu::RowCache;

use romacs_display_protocol::call_count;
use romacs_renderer_wgpu::cost;

use super::row_cache_test::{Drawn, rows_equal_whole, whole};

const WINDOW: DisplayWindowId = DisplayWindowId::new(1);
const BASE: Color = Color::rgb(0.0, 0.0, 0.0);
const FILL: Color = Color::rgb(0.0, 0.0, 1.0);
const EDGE: Color = Color::rgb(0.0, 1.0, 0.0);
const RAIL: Color = Color::rgb(1.0, 0.0, 0.0);
const BAND: Color = Color::rgb(1.0, 1.0, 0.0);
const ROW: f32 = 10.0;
const POINT: Option<Selected> = Some(Selected { row: 2, buffer: None });

fn block(bounds: Rect) -> TextBlock {
    TextBlock { window: WINDOW, depth: 0, bounds, clip: Rect::new(4.0, 0.0, 88.0, 60.0), radius: 0.0, fill: Some(FILL), edge: None, rail: None, base: BASE, within: None, selected: None }
}

/// LINES in one window at SCALE over BLOCKS, painted as text with no
/// background is, a band of a face's own at the end of the second.
fn frame(scale: f32, lines: &[&str], blocks: &[TextBlock]) -> FrameGlyphBuffer {
    let mut frame = FrameGlyphBuffer::with_size(px::of(W) / scale, px::of(H) / scale);
    (frame.char_width, frame.char_height) = (6.0, ROW);
    frame.background = BASE;
    for (id, bg) in [(0, BASE), (1, BAND)] {
        frame.set_face_with_font(FaceId::new(id), Color::WHITE, Some(bg), "monospace", 400, false, 9.0, 0, None, 0, None, 0, None);
    }
    let mut builder = FrameGlyphBuilder::new(&mut frame);
    builder.set_draw_context(WINDOW, GlyphRowRole::Text, None);
    builder.add_background(0.0, 0.0, 96.0, 60.0, BASE);
    for (row, line) in lines.iter().enumerate() {
        let y = px::count(row) * ROW;
        for (col, ch) in line.chars().enumerate() {
            builder.add_char(ch, (4.0 + px::count(col) * 6.0, y, builder.slot_row(y)), (6.0, ROW, 7.0), FaceId::new(0), BoxVerticalEdges::Both);
        }
        let (bg, face) = if row == 1 { (BAND, 1) } else { (BASE, 0) };
        builder.add_stretch((70.0, y, builder.slot_row(y)), (22.0, ROW), bg, FaceId::new(face), StretchLook::default());
    }
    frame.blocks = blocks.to_vec().into();
    frame
}

const BLANK: [&str; 5] = [""; 5];
const TEXT: [&str; 5] = ["first", "mWiwWm", "third gW", "WWWWWWWW", "last"];

fn rgb(color: Color) -> [u8; 3] {
    [color.r, color.g, color.b].map(|v| if v > 0.5 { 255 } else { 0 })
}

/// The colours of FRAME's pixels at SPOTS, drawn whole at SCALE.
fn colours(h: &mut Harness, frame: &FrameGlyphBuffer, scale: f32, spots: &[(u32, u32)]) -> Vec<[u8; 3]> {
    h.renderer.set_scale_factor(scale);
    h.atlas.set_current_frame_fonts(frame.font_bindings());
    let pixels = whole(h, frame, scale, false);
    spots.iter().map(|&(x, y)| { let [r, g, b, _] = px(&pixels, x, y); [r, g, b] }).collect()
}

#[test]
fn a_box_lies_over_its_window_and_under_a_face_s_background() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    let shown = frame(1.0, &BLANK, &[block(Rect::new(10.0, 5.0, 80.0, 30.0))]);
    let seen = colours(&mut h, &shown, 1.0, &[(9, 20), (10, 20), (50, 5), (50, 4), (50, 34), (50, 35), (80, 8), (80, 15), (89, 25), (90, 25)]);
    assert_eq!(seen, [BASE, FILL, FILL, BASE, FILL, BASE, FILL, BAND, FILL, BASE].map(rgb));
}

/// The outline of a missing glyph in a highlight, in the window's own
/// colour: a mark, which no box and no bare background stands in for.
#[test]
fn an_outline_in_the_background_s_colour_draws_over_a_highlight_and_a_box() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    let outlined = |blocks: &[TextBlock], look: &StretchLook| {
        let mut shown = frame(1.0, &BLANK, blocks);
        let mut builder = FrameGlyphBuilder::new(&mut shown);
        builder.set_draw_context(WINDOW, GlyphRowRole::Text, None);
        for (at, size) in [((74.0, 10.0), (8.0, 1.0)), ((74.0, 19.0), (8.0, 1.0)), ((74.0, 10.0), (1.0, ROW)), ((81.0, 10.0), (1.0, ROW))] {
            builder.add_stretch((at.0, at.1, builder.slot_row(10.0)), size, BASE, FaceId::new(1), look.clone());
        }
        shown
    };
    let boxed = [block(Rect::new(10.0, 5.0, 80.0, 30.0))];
    for blocks in [&[][..], &boxed] {
        let (cells, marks) = (outlined(blocks, &StretchLook::default()), outlined(blocks, &StretchLook::ink()));
        let seen = colours(&mut h, &marks, 1.0, &[(73, 14), (74, 14), (78, 10), (78, 14), (78, 19), (81, 14), (82, 14)]);
        assert_eq!(seen, [BAND, BASE, BASE, BAND, BASE, BASE, BAND].map(rgb), "over {} boxes", blocks.len());
        let mut rows = RowCache::default();
        for shown in [&cells, &marks, &marks] { rows_equal_whole(&mut h, &mut rows, shown, 1.0, false, "outlined"); }
    }
}

#[test]
fn an_edge_is_a_device_pixel_and_a_rail_three_logical_ones() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    let decked = TextBlock { edge: Some(EDGE), rail: Some(RAIL), ..block(Rect::new(6.0, 4.0, 30.0, 20.0)) };
    let shown = frame(1.0, &BLANK, &[decked]);
    let seen = colours(&mut h, &shown, 1.0, &[(5, 12), (6, 12), (8, 12), (9, 12), (20, 4), (20, 5), (34, 12), (35, 12), (36, 12)]);
    assert_eq!(seen, [BASE, RAIL, RAIL, FILL, EDGE, FILL, FILL, EDGE, BASE].map(rgb));
    let shown = frame(2.0, &BLANK, &[decked]);
    let seen = colours(&mut h, &shown, 2.0, &[(11, 24), (12, 24), (17, 24), (18, 24), (40, 8), (40, 9), (70, 24), (71, 24), (72, 24)]);
    assert_eq!(seen, [BASE, RAIL, RAIL, FILL, EDGE, FILL, FILL, EDGE, BASE].map(rgb));
    // Its side on the middle of a pixel, which is then not its.
    for wide in [10.0, 11.0, 18.0, 33.0] {
        let decked = TextBlock { bounds: Rect::new(4.0, 4.0, wide, 20.0), ..decked };
        assert_eq!(colours(&mut h, &frame(1.5, &BLANK, &[decked]), 1.5, &[(6, 18), (9, 18), (10, 18)]), [RAIL, RAIL, FILL].map(rgb), "{wide} wide");
    }
}

#[test]
fn a_line_between_columns_is_a_device_pixel() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    let line = TextBlock { depth: 8, fill: Some(EDGE), ..block(Rect::new(20.0, 4.0, 0.01, 20.0)) };
    for (scale, at) in [(1.0, 20), (1.5, 30), (2.0, 40), (3.0, 60)] {
        let seen = colours(&mut h, &frame(scale, &BLANK, &[line]), scale, &[(at - 1, 20), (at, 20), (at + 1, 20)]);
        assert_eq!(seen, [BASE, EDGE, BASE].map(rgb), "{scale}");
    }
    // Where its two sides fall on one device pixel.
    let line = TextBlock { bounds: Rect::new(21.0, 4.0, 0.01, 20.0), ..line };
    assert_eq!(colours(&mut h, &frame(1.5, &BLANK, &[line]), 1.5, &[(31, 20), (32, 20), (33, 20)]), [BASE, EDGE, BASE].map(rgb));
}

#[test]
fn a_corner_is_round_where_the_box_ends_and_square_where_it_is_cut() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    let round = TextBlock { radius: 8.0, rail: Some(RAIL), ..block(Rect::new(10.0, 10.0, 60.0, 40.0)) };
    let seen = colours(&mut h, &frame(1.0, &BLANK, &[round]), 1.0, &[(10, 10), (69, 10), (10, 49), (69, 49), (10, 30), (30, 10)]);
    assert_eq!(seen, [BASE, BASE, BASE, BASE, RAIL, FILL].map(rgb));
    // Its first rows scrolled off: no edge along the cut, and its rail and
    // sides from the very top.
    let off = TextBlock { radius: 8.0, edge: Some(EDGE), rail: Some(RAIL), ..block(Rect::new(10.0, -10.0, 60.0, 40.0)) };
    let seen = colours(&mut h, &frame(1.0, &BLANK, &[off]), 1.0, &[(10, 0), (12, 0), (30, 0), (68, 0), (69, 0), (30, 29), (69, 29)]);
    assert_eq!(seen, [RAIL, RAIL, FILL, FILL, EDGE, EDGE, BASE].map(rgb));
    // Past the text area above, and past its right side.
    let cut = TextBlock { radius: 8.0, ..block(Rect::new(20.0, -30.0, 100.0, 60.0)) };
    let seen = colours(&mut h, &frame(1.0, &BLANK, &[cut]), 1.0, &[(20, 0), (91, 0), (91, 29), (92, 5), (20, 29), (30, 29)]);
    assert_eq!(seen, [FILL, FILL, FILL, BASE, BASE, FILL].map(rgb));
}

#[test]
fn a_box_inside_another_lies_over_it() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    let inner = TextBlock { depth: 1, fill: Some(EDGE), ..block(Rect::new(20.0, 22.0, 30.0, 6.0)) };
    let shown = frame(1.0, &BLANK, &[block(Rect::new(10.0, 0.0, 60.0, 40.0)), inner]);
    assert_eq!(colours(&mut h, &shown, 1.0, &[(15, 25), (25, 25), (25, 30)]), [FILL, EDGE, FILL].map(rgb));
}

/// Defect: a row's square fill standing past its card's round corner, or on
/// its outline.
#[test]
fn a_square_box_keeps_to_the_round_one_it_lies_in() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    let outer = TextBlock { radius: 8.0, edge: Some(EDGE), ..block(Rect::new(10.0, 10.0, 60.0, 40.0)) };
    let within = Some(RoundBox { bounds: outer.bounds, radius: 8.0, edge: true });
    let row = TextBlock { depth: 1, fill: Some(BAND), within, ..block(Rect::new(10.0, 10.0, 60.0, 15.0)) };
    let seen = colours(&mut h, &frame(1.0, &BLANK, &[outer, row]), 1.0, &[(10, 10), (30, 10), (10, 22), (11, 22), (30, 12), (68, 24), (30, 26)]);
    assert_eq!(seen, [BASE, EDGE, EDGE, BAND, BAND, BAND, FILL].map(rgb));
}

#[test]
fn an_inner_box_covers_the_outer_one_s_rail_and_edge() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    let outer = TextBlock { edge: Some(EDGE), rail: Some(RAIL), ..block(Rect::new(10.0, 0.0, 60.0, 50.0)) };
    let inner = TextBlock { depth: 1, fill: Some(BAND), edge: Some(Color::WHITE), ..block(Rect::new(10.0, 20.0, 60.0, 10.0)) };
    // Whatever order the frame names its windows' boxes in.
    for blocks in [[outer, inner], [inner, outer]] {
        let seen = colours(&mut h, &frame(1.0, &BLANK, &blocks), 1.0, &[(11, 10), (69, 10), (11, 25), (68, 25), (10, 25), (69, 25), (40, 20), (11, 35)]);
        assert_eq!(seen, [RAIL, EDGE, BAND, BAND, Color::WHITE, Color::WHITE, Color::WHITE, RAIL].map(rgb));
    }
    // The text on them too.
    let [ordered, turned] = [[outer, inner], [inner, outer]].map(|blocks| whole(&mut h, &frame(1.0, &TEXT, &blocks), 1.0, false));
    assert!(ordered == turned, "glyphs stand on the inner box");
}

/// Defect: a table's cell painted over the line its neighbour draws where the
/// two overlap, or a card's rail cut by the outline of the next.
#[test]
fn boxes_that_nest_as_deep_draw_their_fills_then_edges_then_rails() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    let left = TextBlock { edge: Some(EDGE), rail: Some(RAIL), ..block(Rect::new(20.0, 10.0, 21.0, 30.0)) };
    let right = TextBlock { fill: Some(BAND), edge: Some(Color::WHITE), ..block(Rect::new(40.0, 10.0, 20.0, 30.0)) };
    let above = TextBlock { edge: Some(Color::WHITE), ..block(Rect::new(20.0, 0.0, 21.0, 11.0)) };
    let filled = TextBlock { edge: None, ..right };
    // The left one's right side lies in the one beside it, and its rail
    // on the bottom line of the one above.
    let seen = colours(&mut h, &frame(1.0, &BLANK, &[left, filled, above]), 1.0, &[(39, 20), (40, 20), (41, 20), (20, 10), (22, 10), (30, 10)]);
    assert_eq!(seen, [FILL, EDGE, BAND, RAIL, RAIL, Color::WHITE].map(rgb));
    // Of two lines on one pixel the later box's shows.
    assert_eq!(colours(&mut h, &frame(1.0, &BLANK, &[left, right]), 1.0, &[(40, 20)]), [rgb(Color::WHITE)]);
}

/// Defect: a face's background taken for the window's where it is only the
/// frame's: a box of a window with a colour of its own shows through it.
#[test]
fn a_face_in_the_frame_s_colour_hides_a_box_of_a_window_in_another() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    let mut shown = frame(1.0, &BLANK, &[block(Rect::new(10.0, 0.0, 80.0, 40.0))]);
    shown.background = BAND;
    // The band's cells, on the second row, are in the frame's colour.
    assert_eq!(colours(&mut h, &shown, 1.0, &[(50, 15), (80, 15), (80, 25)]), [FILL, BAND, FILL].map(rgb));
}

/// Defect: rows whose window lies bare on the frame's own background kept
/// as they are when that background is recoloured.
#[test]
fn rows_kept_while_the_frame_s_background_changes_show_their_window_s() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    h.renderer.set_scale_factor(1.0);
    let mut rows = RowCache::default();
    for (identity, background) in (1..).zip([BASE, Color::rgb(0.2, 0.0, 0.3), BASE]) {
        let mut shown = frame(1.0, &TEXT, &[]);
        (shown.background, shown.layout_identity) = (background, identity);
        // A window of text has no background glyph of its own.
        shown.edit_glyphs(|glyph| if let FrameGlyph::Background { bounds, .. } = glyph { *bounds = Rect::ZERO; });
        rows_equal_whole(&mut h, &mut rows, &shown, 1.0, false, "recoloured");
    }
}

/// A frame with a header line, a mode line and line numbers of the
/// window's own background round a text area the box of BLOCKS fills.
fn chromed(blocks: &[TextBlock]) -> FrameGlyphBuffer {
    let mut frame = frame(1.0, &BLANK[..1], &[]);
    let mut builder = FrameGlyphBuilder::new(&mut frame);
    for (role, x, y) in [(GlyphRowRole::HeaderLine, 30.0, 10.0), (GlyphRowRole::ModeLine, 30.0, 50.0), (GlyphRowRole::LineNumber, 4.0, 30.0)] {
        builder.set_draw_context(WINDOW, role, None);
        for (col, ch) in "mWg".chars().enumerate() {
            builder.add_char(ch, (x + px::count(col) * 6.0, y, builder.slot_row(y)), (6.0, ROW, 7.0), FaceId::new(0), BoxVerticalEdges::Both);
        }
    }
    frame.blocks = blocks.to_vec().into();
    frame
}

#[test]
fn text_round_the_text_area_stands_on_no_box() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    h.renderer.set_scale_factor(1.0);
    let bare = chromed(&[]);
    h.atlas.set_current_frame_fonts(bare.font_bindings());
    let bare = whole(&mut h, &bare, 1.0, false);
    // The box goes on past every side of the area.
    let past = TextBlock { clip: Rect::new(24.0, 20.0, 68.0, 30.0), rail: Some(RAIL), ..block(Rect::new(2.0, -20.0, 120.0, 200.0)) };
    let boxed = whole(&mut h, &chromed(&[past]), 1.0, false);
    assert_eq!(px(&boxed, 50, 35)[..3], rgb(FILL), "it fills the area");
    for (what, x, y) in [("header line", 28..60, 8..20), ("mode line", 28..60, 50..62), ("line number", 2..24, 28..42)] {
        let ink = x.clone().flat_map(|x| y.clone().map(move |y| (x, y))).filter(|&(x, y)| px(&bare, x, y)[..3] != [0, 0, 0]).count();
        assert!(ink > 10, "{what}: some ink to compare, not {ink}");
        for (x, y) in x.flat_map(|x| y.clone().map(move |y| (x, y))) {
            assert_eq!(px(&boxed, x, y), px(&bare, x, y), "{what} at {x}, {y}");
        }
    }
}

#[test]
fn a_window_draws_its_own_boxes_alone() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    h.renderer.set_scale_factor(1.0);
    // A box of the window below, its rows scrolled up past that window's top.
    let below = TextBlock { window: DisplayWindowId::new(2), clip: Rect::new(4.0, 50.0, 88.0, 10.0), ..block(Rect::new(4.0, -20.0, 88.0, 80.0)) };
    let [bare, shown] = [&[][..], &[below]].map(|blocks| frame(1.0, &TEXT[..4], blocks));
    h.atlas.set_current_frame_fonts(bare.font_bindings());
    let [bare, shown] = [bare, shown].map(|frame| whole(&mut h, &frame, 1.0, false));
    assert_eq!(px(&shown, 50, 55)[..3], rgb(FILL), "it shows in its own window");
    let above = (W * 50 * 4) as usize;
    assert!(bare[..above] == shown[..above], "and changes no text of the window above");
}

#[test]
fn the_frame_s_opacity_thins_a_box_as_it_does_a_background() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    let mut shown = frame(1.0, &BLANK, &[block(Rect::new(10.0, 0.0, 50.0, 30.0))]);
    shown.background_alpha = 0.5;
    let pixels = whole(&mut h, &shown, 1.0, false);
    let (inside, outside) = (px(&pixels, 30, 25), px(&pixels, 65, 25));
    assert_eq!(inside[3], outside[3], "as see-through as the window");
    assert!(inside[3] < 255 && inside[2] > 0 && inside[..2] == [0, 0], "{inside:?}");
}

/// What each step of a box's life drew from rows kept since the first.
fn steps(h: &mut Harness, scale: f32, alpha: f32) -> Vec<Drawn> {
    h.renderer.set_scale_factor(scale);
    let mut rows = RowCache::default();
    let card = TextBlock { radius: 6.0, edge: Some(EDGE), rail: Some(RAIL), ..block(Rect::new(7.3, 0.0, 60.4, 20.0)) };
    let taller = TextBlock { bounds: Rect::new(7.3, 0.0, 60.4, 50.0), ..card };
    let wider = TextBlock { bounds: Rect::new(7.3, 0.0, 37.1, 50.0), ..card };
    let themed = TextBlock { fill: Some(Color::rgb(0.3, 0.1, 0.4)), ..wider };
    let nested = [themed, TextBlock { depth: 1, fill: Some(EDGE), rail: None, ..block(Rect::new(21.0, 10.0, 25.0, 10.0)) }];
    let scenes: [(&str, &[TextBlock]); 9] = [("none", &[]), ("a box", &[card]), ("the same", &[card]), ("taller", &[taller]), ("narrower", &[wider]),
                                  ("recoloured", &[themed]), ("nested", &nested), ("one again", &[themed]), ("gone", &[])];
    scenes.iter().zip(1..).map(|((label, blocks), identity)| {
        let mut frame = frame(scale, &TEXT, blocks);
        frame.background_alpha = alpha;
        // Layout gives a frame that repeats the last its identity.
        frame.layout_identity = if *label == "the same" { identity - 1 } else { identity };
        rows_equal_whole(h, &mut rows, &frame, scale, false, label)
    }).collect()
}

#[test]
fn rows_kept_while_a_box_changes_equal_the_frame_drawn_whole() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    for (scale, alpha) in [(1.0, 1.0), (1.25, 1.0), (1.5, 1.0), (1.0, 0.8)] {
        let drawn = steps(&mut h, scale, alpha);
        assert_eq!((drawn[2].tessellated, drawn[2].replayed), (0, 1), "at {scale}: a frame that repeats replays");
        assert_eq!(drawn[0].tessellated, 5, "at {scale}: every row");
        assert!(drawn[1].tessellated < 5 && drawn[1].reused > 0, "at {scale}: rows clear of the box keep: {:?}", drawn[1]);
        assert!(drawn[3].reused > 0, "at {scale}: rows inside a box that grows below them keep: {:?}", drawn[3]);
    }
}

#[test]
fn rows_kept_while_a_box_scrolls_equal_the_frame_drawn_whole() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    let lines = ["above", "first", "mWiwWm", "third gW", "WWWWWWWW", "last", "below", "under"];
    for scale in [1.0, 1.25, 2.0] {
        h.renderer.set_scale_factor(scale);
        let mut rows = RowCache::default();
        let mut reused = 0;
        for first in [0u8, 1, 2, 3, 1, 0] {
            let up = f32::from(first) * ROW;
            let card = TextBlock { radius: 6.0, edge: Some(EDGE), rail: Some(RAIL), ..block(Rect::new(7.3, 10.0 - up, 60.4, 50.0)) };
            let shown = frame(scale, &lines[usize::from(first)..][..5], &[card]);
            reused += rows_equal_whole(&mut h, &mut rows, &shown, scale, false, "scrolled").reused;
        }
        assert!(reused > 0, "at {scale}: rows that scroll with their box are kept");
    }
}

/// Defect: a box cursor in the window's background, on a box in its
/// foreground, whose character takes the box's colour for what it stands
/// on and is drawn in that same colour.
#[test]
fn a_character_under_a_box_cursor_stands_on_the_cursor_and_not_on_a_box() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    h.renderer.set_scale_factor(1.0);
    let mut shown = frame(1.0, &TEXT, &[TextBlock { fill: Some(Color::WHITE), ..block(Rect::new(4.0, 0.0, 80.0, 50.0)) }]);
    shown.window_cursors.push(WindowCursor {
        window_id: WINDOW, x: 10.0, y: 30.0, width: 6.0, height: ROW, style: CursorStyle::FilledBox, color: BASE, cursor_fg: Color::WHITE, active: true,
        char_cell: Some(romacs_display_protocol::CharCell { x: 10.0, width: 6.0, byte: None }),
    });
    h.atlas.set_current_frame_fonts(shown.font_bindings());
    let root = whole(&mut h, &shown, 1.0, true);
    let (texture, view) = make_tex(&h.renderer, "child");
    h.renderer.render_frame_content(&view, &shown, &mut h.atlas, W, H, 0.0, 0.0, true, 0.0, None, 1.0);
    let child = read_tex(&h.renderer, &texture);
    for (what, drawn) in [("a root", &root), ("a child", &child)] {
        let lit = (30..40).flat_map(|y| (10..16).map(move |x| (x, y))).filter(|&(x, y)| px(drawn, x, y)[0] > 128).count();
        assert!((5..55).contains(&lit), "{what}: a W in white on the black box: {lit} of its 60 pixels");
    }
    rows_equal_whole(&mut h, &mut RowCache::default(), &shown, 1.0, true, "under a cursor");
}

/// Defect: a placed row of images that stand on the baseline and hang from
/// it by turns, taken for a row each.
#[test]
fn a_placed_row_looks_through_the_boxes_once_however_far_apart_its_cells_are() {
    use romacs_display_protocol::display_rows::{DisplayRow, Look, PlacedRow, RowGlyph, RowInk, RowKind};
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    h.renderer.set_scale_factor(1.0);
    let glyphs = (0..12_u8).map(|at| RowGlyph {
        x: f32::from(at) * 7.0, y: f32::from(at % 2) * ROW, dy: 0.0, width: 7.0, height: ROW, ascent: 7.0, ch: u32::from('M'), byte: RowGlyph::NO_BYTE,
        slot: 0, kind: RowKind::Char, look: Look::new(BoxVerticalEdges::Both, RowInk::Face),
    }).collect();
    let mut shown = frame(1.0, &[], &[block(Rect::new(4.0, 0.0, 80.0, 60.0))]);
    shown.rows.place(PlacedRow { origin: (4.0, 20.0), window: WINDOW, role: GlyphRowRole::Text, clip: None, ink_clip: None, cell: (7.0, ROW),
                                 palette: [FaceId::new(0); 3].into(), row: DisplayRow::new(glyphs, vec![]).into() });
    // As it is, and as a mark that covers its first character leaves it.
    let mut covered = shown.clone();
    covered.rows.retain(|glyph| !matches!(glyph, FrameGlyph::Char { x, .. } if *x < 10.0));
    for (what, shown) in [("placed", &shown), ("covered", &covered)] {
        h.atlas.set_current_frame_fonts(shown.font_bindings());
        let before = call_count::of(cost::ROW_BOX_PICKS);
        whole(&mut h, shown, 1.0, false);
        assert_eq!(call_count::of(cost::ROW_BOX_PICKS) - before, 1, "{what}, drawn whole");
        rows_equal_whole(&mut h, &mut RowCache::default(), shown, 1.0, false, what);
    }
}

/// The box a selection left lies on its row's card, under its rail and the
/// chips in it, and the fill of a selection that meets it over its own.
#[test]
fn a_glow_lies_on_its_card_and_under_the_selection() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    let card = TextBlock { edge: Some(EDGE), rail: Some(RAIL), ..block(Rect::new(10.0, 0.0, 60.0, 20.0)) };
    let chip = TextBlock { depth: 1, fill: Some(BASE), ..block(Rect::new(40.0, 5.0, 10.0, 10.0)) };
    let selected = TextBlock { fill: Some(RAIL), selected: POINT, ..block(Rect::new(10.0, 18.0, 60.0, 20.0)) };
    let shown = frame(1.0, &BLANK, &[card, chip, selected]);
    let spots = [(11, 10), (20, 0), (20, 10), (45, 10), (20, 18), (20, 30)];
    h.renderer.afterglow = vec![TextBlock { fill: Some(BAND), edge: Some(BASE), ..block(Rect::new(10.0, 0.0, 60.0, 20.0)) }];
    assert_eq!(colours(&mut h, &shown, 1.0, &spots), [RAIL, BASE, BAND, BASE, RAIL, RAIL].map(rgb));
    assert_eq!(colours(&mut h, &shown, 1.0, &spots), [RAIL, EDGE, FILL, BASE, RAIL, RAIL].map(rgb), "of one pass alone");
}

/// A list's row at point is highlighted by a face and by a box of the same
/// colour: a tag in it shows, before and after the row is selected.
#[test]
fn a_tag_shows_on_a_highlighted_row() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    let tag = TextBlock { depth: 1, edge: Some(EDGE), ..block(Rect::new(72.0, 11.0, 12.0, 8.0)) };
    let row = |selected| TextBlock { fill: Some(BAND), selected, ..block(Rect::new(4.0, 10.0, 88.0, ROW)) };
    let [lit, selected] = [None, POINT].map(|selected| frame(1.0, &TEXT, &[row(selected), tag]));
    assert_eq!(colours(&mut h, &selected, 1.0, &[(71, 15), (72, 15), (78, 15), (88, 15)]), [BAND, EDGE, FILL, BAND].map(rgb));
    assert_eq!(colours(&mut h, &lit, 1.0, &[(78, 15)]), [BAND].map(rgb), "another box says nothing of the face");
    let mut rows = RowCache::default();
    for shown in [&lit, &selected, &lit] { rows_equal_whole(&mut h, &mut rows, shown, 1.0, false, "a tag"); }
}

/// Text on the row at point reads as it does off it, whatever its face: a
/// quiet one, lighter there on a dark theme, darker on a light one. It keeps
/// its hue, and a colour as bright as that goes stays as it is. On a tag of that row, and on another box, it is as it is.
#[test]
fn text_keeps_its_contrast_on_the_row_at_point() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    // The text's own ink: what its lines, a pixel high over each cell, draw in.
    let mut drawn = |ground: Color, text: Color, boxes: &[TextBlock]| {
        let boxes: Vec<_> = boxes.iter().map(|block| TextBlock { base: ground, ..*block }).collect();
        let mut shown = frame(1.0, &["MMMM"], &boxes);
        shown.background = ground;
        shown.set_face_with_font(FaceId::new(0), text, Some(ground), "monospace", 400, false, 9.0, 0, None, 0, None, 1, None);
        let [r, g, b] = colours(&mut h, &shown, 1.0, &[(12, 0)])[0];
        Color::from_pixel(u32::from_be_bytes([0, r, g, b]))
    };
    for (ground, on, text) in [(0x12_1212, 0x2F_2F2F, 0xB0_6A10), (0xEB_EBEB, 0xCC_CCCC, 0x7F_7F7F), (0x12_1212, 0x2F_2F2F, 0xFF_B40B)] {
        let [ground, on, text] = [ground, on, text].map(Color::from_pixel);
        let row = TextBlock { fill: Some(on), ..block(Rect::new(4.0, 0.0, 80.0, ROW)) };
        let point = TextBlock { selected: POINT, ..row };
        let tag = TextBlock { depth: 1, ..row };
        let [plain, boxed, selected, tagged] = [&[][..], &[row], &[point], &[point, tag]].map(|boxes| drawn(ground, text, boxes));
        assert_eq!((boxed, tagged), (plain, plain));
        if text.r >= 1.0 { assert_eq!(selected, plain, "no paler"); continue; }
        let light = |color: Color| 0.2126 * color.r + 0.7152 * color.g + 0.0722 * color.b + 0.05;
        let kept = (light(selected) / light(on)) / (light(plain) / light(ground));
        assert!((kept - 1.0).abs() < 0.03, "{plain:?} on {ground:?} is {selected:?} on {on:?}");
        assert!((selected.g / selected.r - plain.g / plain.r).abs() < 0.03, "{plain:?} is {selected:?}");
    }
}

#[test]
fn a_row_looks_through_the_frame_s_boxes_at_most_once() {
    let Some(mut h) = try_harness() else { eprintln!("SKIP: no GPU adapter"); return };
    h.renderer.set_scale_factor(1.0);
    // Each row in a box of its own, small characters before its large ones,
    // and a mode line, which stands on none.
    let blocks: Vec<_> = (0..5_u8).map(|row| block(Rect::new(4.0, f32::from(row) * ROW, 80.0, ROW))).collect();
    let mut shown = frame(1.0, &TEXT, &blocks);
    let mut builder = FrameGlyphBuilder::new(&mut shown);
    builder.set_draw_context(WINDOW, GlyphRowRole::ModeLine, None);
    builder.add_char('M', (20.0, 52.0, builder.slot_row(52.0)), (6.0, ROW, 7.0), FaceId::new(1), BoxVerticalEdges::Both);
    shown.edit_glyphs(|glyph| if let FrameGlyph::Char { x, y, height, .. } = glyph && *x < 12.0 { (*y, *height) = (*y + 7.0, 2.0); });
    h.atlas.set_current_frame_fonts(shown.font_bindings());
    let before = call_count::of(cost::ROW_BOX_PICKS);
    let drawn = whole(&mut h, &shown, 1.0, false);
    let picks = call_count::of(cost::ROW_BOX_PICKS) - before;
    assert_eq!(picks, 5, "once a row");
    assert_eq!(px(&drawn, 60, 45)[..3], rgb(FILL), "the last row stands on its box");
}
