//! Where the boxes of a window's blocks lie: over their rows, as wide as
//! their extent says, square where the window cuts them, and never moving
//! a row or a glyph.

use crate::support;
use romacs_display_protocol::{Color, FrameGlyph, FrameGlyphBuffer, Px, Rect, RoundBox, TextBlock};
use romacs_layout::LayoutEngine;
use romacs_layout_input::{Block, BoxRoom, Extent, Face, FaceHandle, Hscroll, InlineImage, LineNumbers, LineWrap, Prefix, PrefixRun, Sides, Stretch, StretchWidth, WindowEnd, WindowSnapshot};
use std::ops::Range;
use std::rc::Rc;

fn faces() -> Vec<Face> {
    let plain = support::face("Liberation Mono", 16.0);
    vec![plain.clone(), Face { background: [40, 60, 90], foreground: [200, 100, 50], ..plain }]
}

/// The line height and column width of the text.
fn cell() -> (f32, f32) {
    let (line, column) = romacs_layout::frame_metrics(&faces()[0]).unwrap();
    (support::px(line), support::px(column))
}

fn block(bytes: Range<usize>, extent: Extent) -> Block {
    Block { bytes, depth: 0, face: Some(FaceHandle(1)), edge: false, rail: None, extent, radius: 8.0, left: 0.0, inset_right: 0.0, bleed: (0.0, [0.0; 2]), room: BoxRoom::default(), columns: vec![], rule: None, open: [false; 2], selected: None }
}

/// TEXT in a window 20 columns wide and ROWS tall, with BLOCKS.
fn window(text: &str, rows: u32, blocks: Vec<Block>) -> WindowSnapshot {
    let (line, column) = romacs_layout::frame_metrics(&faces()[0]).unwrap();
    WindowSnapshot { blocks, ..support::window(20 * column, rows * line, support::slice(text), faces()) }
}

fn lay_out(engine: &mut LayoutEngine, snapshot: &WindowSnapshot) -> (FrameGlyphBuffer, WindowEnd) {
    let frame = support::frame(snapshot.width, snapshot.height, vec![support::placed(0, 0, snapshot.clone())]);
    let (frame, mut ends) = engine.layout_frame(&Rc::new(frame), 1, None).unwrap();
    (frame, ends.remove(0))
}

fn boxes(snapshot: &WindowSnapshot) -> std::sync::Arc<Vec<TextBlock>> {
    lay_out(&mut LayoutEngine::new().unwrap(), snapshot).0.blocks
}

/// RECT in columns and rows, from its left to its right and its top to its bottom.
fn cells(rect: Rect) -> [Px; 4] {
    let (line, column) = cell();
    [rect.x / column, rect.right() / column, rect.y / line, rect.bottom() / line].map(Px)
}

fn at(cells: [f32; 4]) -> [Px; 4] { cells.map(Px) }

/// A tile's text has a stretch on every line of tiles. It is one tile, so
/// its selection is one box, and one that glows. Text that is no rectangle,
/// wrapped or read both ways, keeps its runs: a box round them all would
/// cover what is between them.
#[test]
fn the_pieces_of_a_selected_tile_are_one_box() {
    let piece = |bytes| Block { selected: Some(2), ..block(bytes, Extent::Inline) };
    let of = |text: &str, blocks| boxes(&window(text, 6, blocks));
    let places = |made: &[TextBlock]| made.iter().map(|block| cells(block.bounds)).collect::<Vec<_>>();
    let made = of("one two \nsix four\n", vec![piece(4..8), piece(13..17), block(9..12, Extent::Inline)]);
    assert_eq!(places(&made), [at([4.0, 8.0, 0.0, 2.0]), at([0.0, 3.0, 1.0, 2.0])]);
    assert_eq!(made[0].selected.map(|selected| selected.row), Some(2));
    assert_eq!(places(&of("one two\nthree four\n", vec![piece(4..13)])), [at([4.0, 7.0, 0.0, 1.0]), at([0.0, 5.0, 1.0, 2.0])]);
    let text = "ab \u{5d0}\u{5d1} \u{5d2}\u{5d3} cd\n";
    let made = of(text, vec![piece(0..text.find('\u{5d0}').unwrap() + 4)]);
    assert_eq!(made.len(), 2, "not over the word between: {made:?}");
}

#[test]
fn a_full_box_spans_the_text_area_over_its_rows() {
    let (_, column) = cell();
    let text = "ab\ncd\nef\ngh\n";
    let made = boxes(&window(text, 6, vec![block(3..9, Extent::Full)]));
    assert_eq!(made.len(), 1);
    assert_eq!(cells(made[0].bounds), at([0.0, 20.0, 1.0, 3.0]));
    assert_eq!((made[0].fill, made[0].base, made[0].edge), (Some(Color::from_pixel(0x0028_3c5a)), Color::from_pixel(0), None));
    let inset = Block { left: column, inset_right: 2.0 * column, bleed: (column, [cell().0; 2]), edge: true, rail: Some(FaceHandle(1)), ..block(1..7, Extent::Full) };
    let made = boxes(&window("\ncd\nef\n\ngh\n", 6, vec![inset]));
    assert_eq!(cells(made[0].bounds), at([0.0, 19.0, 0.0, 4.0]));
    let ink = Some(Color::from_pixel(0x00c8_6432));
    assert_eq!((made[0].edge, made[0].rail), (ink, ink));
}

#[test]
fn a_box_stands_inside_its_rows_and_its_corners_stay_out_of_sight() {
    let within = |bytes| Block { bleed: (0.0, [-3.0, 1.0]), ..block(bytes, Extent::Full) };
    let made = boxes(&window("ab\ncd\nef\n\ngh\n", 6, vec![within(3..9)]));
    assert_eq!((made[0].bounds.y, made[0].bounds.height), (cell().0 + 3.0, 2.0 * cell().0 - 2.0));
    // Cut by the window's end, no corner shows there.
    let inside = Block { bleed: (0.0, [-9.0; 2]), ..block(3..9, Extent::Full) };
    let made = boxes(&window("ab\ncd\nef\ngh\n", 2, vec![inside]));
    assert!(made[0].bounds.bottom() >= 2.0 * cell().0 + made[0].radius);
}

/// The box of a pad is around the room, and one within it inside that.
#[test]
fn a_padded_box_holds_its_room_and_the_box_in_it_stands_in_that() {
    let (line, column) = cell();
    let padded = |bytes, [left, top, right, bottom]: [u16; 4], extent| Block { room: BoxRoom { pad: Sides { left, top, right, bottom }, ..BoxRoom::default() }, ..block(bytes, extent) };
    let inner = |extent| Block { depth: 1, ..padded(6..9, [3, 2, 1, 5], extent) };
    let of = |extent| {
        let made = boxes(&window("ab\ncd\nef\ngh\n", 9, vec![padded(3..9, [10, 4, 20, 6], Extent::Full), inner(extent)]));
        [made[0].bounds, made[1].bounds]
    };
    let width = 20.0 * column;
    let rect = |left, right, top, bottom| Rect::new(left, top, right - left, bottom - top);
    // Rows: ab, 4 and cd, 2 and ef and 5 and 6, gh.
    let ef = 2.0 * line + 4.0;
    assert_eq!(of(Extent::Full), [rect(0.0, width, line, ef + line + 13.0), rect(10.0, width - 20.0, ef, ef + line + 7.0)]);
    assert_eq!(of(Extent::Fit)[1], rect(10.0, 13.0 + 2.0 * column + 1.0, ef, ef + line + 7.0));
}

/// Defect: a tab after a wrapped row stopping short of its column, once more
/// by the pad for each row above it.
#[test]
fn a_padded_line_is_laid_out_as_in_a_window_that_much_narrower() {
    let column = cell().1;
    let pad = Sides { left: 11, top: 0, right: 7, bottom: 0 };
    let shown = |text: &str, wrap, wider: u32, blocks| {
        let mut shown = WindowSnapshot { wrap, blocks, ..window(text, 12, vec![]) };
        shown.width = romacs_layout::frame_metrics(&faces()[0]).unwrap().1 * 6 + wider;
        shown.chrome.right_fringe = 8;
        let (frame, end) = lay_out(&mut LayoutEngine::new().unwrap(), &shown);
        let letters: Vec<_> = frame.glyphs().filter_map(|glyph| match glyph { FrameGlyph::Char { char, x, y, .. } => Some((char, x, Px(y))), _ => None }).collect();
        (letters, end.rows.iter().map(|row| row.start).collect::<Vec<_>>())
    };
    for text in ["abcdefg\tZ", "abcdefabcdefabcdefg\tZ", "ab cd ef\tgh ij\tk lm\tZ", "אבגדהוז\tש", "אב גד הו\tזח טי\tכ ל"] {
        for wrap in [LineWrap::default(), LineWrap::Word] {
            let narrow = shown(text, wrap, 0, vec![]);
            let padded = Block { room: BoxRoom { pad, ..BoxRoom::default() }, ..block(0..text.len(), Extent::Full) };
            let (letters, rows) = shown(text, wrap, 18, vec![padded]);
            assert!(rows.len() > 1, "{text:?} is wrapped");
            let moved: Vec<_> = letters.into_iter().map(|(char, x, y)| (char, Px(x - 11.0), y)).collect();
            assert_eq!((moved, rows), (narrow.0.into_iter().map(|(char, x, y)| (char, Px(x), y)).collect(), narrow.1), "{text:?} {wrap:?} in columns of {column}");
        }
    }
}

/// Defect: a box whose pad is wider than the window showing none of its text.
#[test]
fn a_pad_wider_than_the_window_leaves_the_text_a_cell() {
    let (line, column) = cell();
    let width = 20.0 * column;
    for [left, right] in [[400u16, 0], [400, 400], [0, 400], [120, 400]] {
        let padded = |depth, extent| Block { depth, room: BoxRoom { pad: Sides { left, top: 0, right, bottom: 0 }, ..BoxRoom::default() }, ..block(0..3, extent) };
        for extent in [Extent::Full, Extent::Fit] {
            let (frame, end) = lay_out(&mut LayoutEngine::new().unwrap(), &window("abc", 4, vec![padded(0, extent), padded(1, extent)]));
            let letters: Vec<_> = frame.glyphs().filter_map(|glyph| match glyph { FrameGlyph::Char { char, x, .. } if char.is_alphabetic() => Some((char, x)), _ => None }).collect();
            assert_eq!((letters.iter().map(|&(char, _)| char).collect::<String>().as_str(), end.rows.len()), ("abc", 3), "{left} {right}");
            assert!(letters.iter().all(|&(_, x)| x >= 0.0 && x + column <= width), "{letters:?} in {width}");
            // Each box is round its text, the inner one too.
            for made in frame.blocks.iter() {
                assert!(made.bounds.x <= letters[0].1 && letters[0].1 + column <= made.bounds.right() + 0.5 && Px(made.bounds.height) == Px(3.0 * line), "{:?} round {letters:?}", made.bounds);
            }
        }
    }
}

/// Defect: a picture wider than its room painting over the pad
/// beside it, up to the window's edge.
#[test]
fn a_picture_wider_than_its_room_is_cut_at_the_pad() {
    let (line, _) = cell();
    let image = InlineImage { byte: 0, image: 7, surface: 0, presentation: romacs_display_protocol::SurfacePresentation::default(), width: 90, ascent: 12, descent: 0,
        body_x: 2, body_y: 2, source: (0, 0, 86, 8), full: (86, 8), relief: 2, relief_background: None };
    for (text, wrap, shift, whole) in [(" \n", LineWrap::Truncate, 0, 90.0), (" \n", LineWrap::Truncate, 5, 85.0), (" ab\n", LineWrap::default(), 0, 90.0), (" \u{5d0}\u{5d1}\n", LineWrap::default(), 0, 100.0)] {
        let paints = |right| {
            let padded = Block { room: BoxRoom { pad: Sides { left: 0, top: 0, right, bottom: 0 }, ..BoxRoom::default() }, face: None, ..block(0..text.len(), Extent::Full) };
            let shown = WindowSnapshot { width: 100, wrap, images: vec![image], hscroll: Hscroll::uniform(shift), ..window(text, 6, vec![padded]) };
            let (frame, end) = lay_out(&mut LayoutEngine::new().unwrap(), &shown);
            let ends: Vec<_> = frame.glyphs().filter_map(|glyph| match glyph {
                FrameGlyph::Image { x, width, slot_rect, .. } => Some((x + width).max(slot_rect.right())),
                FrameGlyph::Stretch { x, y, width, .. } if y < line => Some(x + width),
                _ => None,
            }).collect();
            (ends.into_iter().fold(0.0f32, f32::max), end.rows)
        };
        let ((free, rows), (cut, padded)) = (paints(0), paints(30));
        assert_eq!([Px(free), Px(cut)], [Px(whole), Px(70.0)], "{text:?} by {shift}");
        assert_eq!(rows, padded, "its advance is its own");
    }
}

/// The number is beside its line's text, not at the top of the room over it.
#[test]
fn a_line_s_number_stands_beside_its_first_row_of_text() {
    let numbers = LineNumbers { columns: 1, face: FaceHandle(0), current: FaceHandle(0), labels: vec![(0, "7".into(), false), (3, "8".into(), false)] };
    let pad = Sides { left: 5, top: 9, right: 0, bottom: 4 };
    let padded = Block { room: BoxRoom { pad, ..BoxRoom::default() }, ..block(0..3, Extent::Full) };
    let shown = WindowSnapshot { line_numbers: Some(numbers), ..window("ab\ncd\n", 4, vec![padded]) };
    let (frame, _) = lay_out(&mut LayoutEngine::new().unwrap(), &shown);
    let top = |wanted: char| frame.glyphs().find_map(|glyph| match glyph { FrameGlyph::Char { char, y, .. } if char == wanted => Some(Px(y)), _ => None });
    let line = cell().0;
    assert_eq!([top('7'), top('a'), top('8'), top('c')], [9.0, 9.0, line + 13.0, line + 13.0].map(|y| Some(Px(y))));
}

#[test]
fn a_box_covers_wrapped_rows_and_blank_lines() {
    let text = format!("{}\n\nz\n", "a".repeat(45));
    let made = boxes(&window(&text, 8, vec![block(0..47, Extent::Full)]));
    assert_eq!(cells(made[0].bounds)[2..], at([0.0, 0.0, 0.0, 4.0])[2..]);
}

#[test]
fn a_fitted_box_is_as_wide_as_its_widest_shown_row() {
    let text = "a\nabcde\nabc\nabcdefgh\n";
    let made = boxes(&window(text, 8, vec![block(0..12, Extent::Fit)]));
    assert_eq!(cells(made[0].bounds), at([0.0, 5.0, 0.0, 3.0]));
    // The wide row is below the window.
    let made = boxes(&window(text, 2, vec![block(0..text.len(), Extent::Fit)]));
    assert_eq!(cells(made[0].bounds)[1], Px(5.0));
}

#[test]
fn lines_between_columns_go_down_the_whole_box_over_the_boxes_in_it() {
    let column = cell().1;
    let table = Block { left: column, columns: vec![0.5 * column, 2.0 * column, 4.0 * column, 9.0 * column], edge: true, ..block(3..13, Extent::Fit) };
    let head = Block { depth: 1, radius: 0.0, left: column, ..block(3..8, Extent::Fit) };
    let made = boxes(&window("ab\ncdefg\nhijk\nl\n", 6, vec![table, head]));
    let lines: Vec<_> = made.iter().filter(|made| made.bounds.width < 1.0).collect();
    // The first is before the box, the last past it.
    assert_eq!(lines.iter().map(|line| cells(line.bounds)[0]).collect::<Vec<_>>(), [Px(2.0), Px(4.0)]);
    for line in lines {
        // One device pixel is drawn at least: more than one at no scale.
        assert!(line.bounds.width < 0.1);
        assert_eq!(cells(line.bounds)[2..], cells(made[0].bounds)[2..]);
        assert!(line.fill == Some(Color::from_pixel(0x00c8_6432)) && made.iter().all(|made| made.bounds.width < 1.0 || made.depth < line.depth));
    }
    // The square one, and it alone, keeps to the round one's corners.
    let within = Some(RoundBox { bounds: made[0].bounds, radius: 8.0, edge: true });
    assert_eq!(made.iter().filter(|made| made.bounds.width > 1.0).map(|made| made.within).collect::<Vec<_>>(), [None, within]);
}

/// Defect: a card under a heading painting over the heading's descenders.
#[test]
fn a_box_grows_over_blank_rows_alone() {
    let line = cell().0;
    let grows = |text: &str, bytes: Range<usize>| {
        let made = boxes(&window(text, 6, vec![Block { bleed: (0.0, [0.5 * line; 2]), ..block(bytes, Extent::Full) }]));
        [cells(made[0].bounds)[2], cells(made[0].bounds)[3]]
    };
    assert_eq!(grows("ab\n\ncd\n\nef\n", 4..7), [Px(1.5), Px(3.5)]);
    assert_eq!(grows("ab\ncd\nef\n", 3..6), [Px(1.0), Px(2.0)]);
    // At the window's top its edge stays in sight.
    assert_eq!(grows("ab\n\ncd\n", 0..3), [Px(0.0), Px(1.5)]);
    // It stands inside its rows whatever is beside them.
    let inside = Block { bleed: (0.0, [-0.25 * line; 2]), ..block(3..6, Extent::Full) };
    assert_eq!(cells(boxes(&window("ab\ncd\nef\n", 6, vec![inside]))[0].bounds)[2..], [Px(1.25), Px(1.75)]);
}

#[test]
fn a_rule_goes_along_the_last_row_of_a_box() {
    // A table's first row: it paints nothing itself, and its line goes on
    // to the sides of the wider table, inside its corners.
    let row = Block { face: None, rule: Some(FaceHandle(1)), radius: 0.0, depth: 1, ..block(0..3, Extent::Fit) };
    let made = boxes(&window("ab\ncdef\n", 6, vec![block(0..8, Extent::Fit), row]));
    let (table, rule) = (made[0].bounds, &made[1]);
    assert_eq!((made.len(), rule.bounds.x.to_bits(), rule.bounds.width.to_bits(), Px(rule.bounds.y)), (2, table.x.to_bits(), table.width.to_bits(), Px(cell().0 - 1.0)));
    assert!(rule.bounds.height < 0.1 && rule.fill == Some(Color::from_pixel(0x00c8_6432)) && rule.within.is_some_and(|round| round.bounds == table));
    // On no box it may stand among the letters of the next row.
    let row = Block { face: None, rule: Some(FaceHandle(1)), radius: 0.0, bleed: (0.0, [0.0, 2.0]), ..block(0..3, Extent::Fit) };
    assert_eq!(Px(boxes(&window("ab\ncdef\n", 6, vec![row]))[0].bounds.y), Px(cell().0 + 1.0));
}

#[test]
fn inline_boxes_take_each_row_s_part_of_the_text() {
    let made = boxes(&window("ab cdef gh\n", 4, vec![block(3..7, Extent::Inline)]));
    assert_eq!(made.iter().map(|b| cells(b.bounds)).collect::<Vec<_>>(), [at([3.0, 7.0, 0.0, 1.0])]);
    // Over two lines and the wrap of the second, whose mark is outside.
    let text = format!("abcd\n{}\n", "e".repeat(25));
    let made = boxes(&window(&text, 6, vec![block(2..text.len(), Extent::Inline)]));
    assert_eq!(made.iter().map(|b| cells(b.bounds)).collect::<Vec<_>>(),
               [at([2.0, 4.0, 0.0, 1.0]), at([0.0, 19.0, 1.0, 2.0]), at([0.0, 6.0, 2.0, 3.0])]);
}

#[test]
fn an_inline_box_leaves_a_prefix_and_a_stretch_before_it_out() {
    let space = Prefix::Space(StretchWidth::Width { width: 30, zero_ok: true });
    let mut snapshot = window("ab\n", 3, vec![block(0..2, Extent::Inline)]);
    snapshot.prefixes = vec![PrefixRun { bytes: 0..3, line: Some(space.into()), wrap: None }];
    let made = boxes(&snapshot);
    assert_eq!((Px(made[0].bounds.x), Px(made[0].bounds.width)), (Px(30.0), Px(2.0 * cell().1)));
    let mut snapshot = window("a b\n", 3, vec![block(2..3, Extent::Inline)]);
    snapshot.stretches = vec![Stretch { byte: 1, width: StretchWidth::Width { width: 50, zero_ok: true }, tree: None, rule: None }];
    assert_eq!(Px(boxes(&snapshot)[0].bounds.x), Px(50.0 + cell().1));
}

#[test]
fn an_inline_box_in_reordered_text_follows_what_is_seen() {
    // Two Hebrew words in a left-to-right line: the first in the text is
    // the right one on the screen.
    let text = "ab \u{5d0}\u{5d1} \u{5d2}\u{5d3} cd\n";
    let first = text.find('\u{5d0}').unwrap();
    let second = text.find('\u{5d2}').unwrap();
    let made = boxes(&window(text, 3, vec![block(first..first + 4, Extent::Inline), block(second..second + 4, Extent::Inline)]));
    assert_eq!(made.len(), 2);
    assert!(made[0].bounds.x >= made[1].bounds.right(), "{:?} right of {:?}", made[0].bounds, made[1].bounds);
    // Over the direction's change it is a box for each unbroken run.
    let made = boxes(&window(text, 3, vec![block(0..first + 4, Extent::Inline)]));
    assert_eq!(made.len(), 2, "{made:?}");
}

#[test]
fn a_box_cut_by_the_window_goes_on_past_it_by_more_than_its_corners() {
    let text = "a\nb\nc\nd\ne\nf\ng\nh\n";
    let line = cell().0;
    let mut snapshot = window(text, 3, vec![block(2..text.len(), Extent::Full)]);
    let below = boxes(&snapshot)[0];
    assert_eq!(Px(below.bounds.y), Px(line), "its top shows, round");
    assert!(below.bounds.bottom() > below.clip.bottom() + below.radius);
    assert_eq!(Px(below.shown().unwrap().bottom()), Px(3.0 * line), "nothing past the text area");
    // Started inside the block, in the text and by a cut text alike.
    snapshot.start_byte = 4;
    let above = boxes(&snapshot)[0];
    assert!(above.bounds.y < -above.radius);
    snapshot = window("b\nc\n", 3, vec![Block { open: [true, false], ..block(0..2, Extent::Full) }]);
    assert!(boxes(&snapshot)[0].bounds.y < -8.0);
    // Its first row half scrolled out: the corners go with it.
    snapshot = window(text, 3, vec![block(0..4, Extent::Full)]);
    snapshot.vscroll_px = 10;
    assert_eq!(Px(boxes(&snapshot)[0].bounds.y), Px(-10.0));
    // Off screen, none.
    snapshot = window(text, 3, vec![block(10..12, Extent::Full)]);
    assert!(boxes(&snapshot).is_empty());
}

#[test]
fn a_scrolled_full_box_stays_and_the_others_move_with_their_text() {
    let column = cell().1;
    let blocks = vec![block(0..12, Extent::Full), block(0..12, Extent::Fit), block(5..8, Extent::Inline)];
    let mut snapshot = window("abcdefghijkl\n", 3, blocks);
    snapshot.wrap = LineWrap::Truncate;
    let still: Vec<_> = boxes(&snapshot).iter().map(|b| b.bounds.x).map(Px).collect();
    snapshot.hscroll = Hscroll::uniform(support::coordinate(3.0 * column).unsigned_abs());
    let moved: Vec<_> = boxes(&snapshot).iter().map(|b| b.bounds.x).map(Px).collect();
    assert_eq!(still, [Px(0.0), Px(0.0), Px(5.0 * column)]);
    assert_eq!(moved, [Px(0.0), Px(-3.0 * column), Px(2.0 * column)]);
}

#[test]
fn a_block_moves_no_row_and_no_glyph() {
    let text = format!("abc\n{}\n\nxyz\n", "words of text ".repeat(6));
    let bare = window(&text, 8, vec![]);
    let nested = vec![Block { bleed: (9.0, [7.0; 2]), ..block(0..60, Extent::Full) }, block(4..30, Extent::Fit), block(6..9, Extent::Inline)];
    let (plain, plain_end) = lay_out(&mut LayoutEngine::new().unwrap(), &bare);
    let (boxed, boxed_end) = lay_out(&mut LayoutEngine::new().unwrap(), &WindowSnapshot { blocks: nested, ..bare });
    assert_eq!(plain_end, boxed_end);
    assert_eq!(plain.rows, boxed.rows);
    assert!(boxed.blocks.len() >= 3);
}

/// A frame kept across changes shows the boxes one laid out afresh does.
#[test]
fn a_kept_layout_shows_the_boxes_of_a_fresh_one() {
    let mut kept = LayoutEngine::new().unwrap();
    let first = window("one\ntwo\nthree\nfour\n", 6, vec![block(4..14, Extent::Fit)]);
    let recoloured = Face { background: [1, 2, 3], ..faces().remove(1) };
    let steps = [
        first.clone(),
        WindowSnapshot { point_byte: 5, ..first.clone() },
        WindowSnapshot { cursor_off: true, ..first.clone() },
        // Only the block differs.
        WindowSnapshot { blocks: vec![block(4..8, Extent::Fit)], ..first.clone() },
        WindowSnapshot { blocks: vec![], ..first.clone() },
        // A line above it.
        window("new\none\ntwo\nthree\nfour\n", 6, vec![block(8..18, Extent::Fit)]),
        // A longer row in it, then a scroll, then another theme.
        window("one\ntwo\nthree more\nfour\n", 6, vec![block(4..19, Extent::Fit)]),
        WindowSnapshot { start_byte: 8, ..first.clone() },
        WindowSnapshot { faces: vec![faces().remove(0), recoloured].into(), ..first },
    ];
    for (i, step) in steps.iter().enumerate() {
        assert_eq!(lay_out(&mut kept, step).0.blocks, boxes(step), "step {i}");
    }
}

#[test]
fn a_child_frame_shows_its_blocks() {
    let snapshot = window("a\nb\n", 3, vec![block(0..2, Extent::Full)]);
    let mut frame = support::frame(400, 300, vec![support::placed(0, 0, window("root\n", 3, vec![]))]);
    frame.children = vec![romacs_layout_input::ChildFrameSnapshot {
        id: 9, x: 20, y: 20, width: snapshot.width, height: snapshot.height, border: 0, border_color: [0; 3], background: [0; 3], background_alpha: 1.0,
        windows: vec![support::placed(0, 0, snapshot)], selection: None, radius: 0, glow: None, shadow: false, ground: None, pointer_passthrough: false, outline: None, cursor_color: None,
    }];
    let (children, _) = LayoutEngine::new().unwrap().layout_children(&frame, 1, None).unwrap();
    assert_eq!(cells(children[0].blocks[0].bounds), at([0.0, 20.0, 0.0, 1.0]));
}

#[test]
fn a_block_off_the_text_or_the_faces_is_refused() {
    let refused = |block: Block| {
        let snapshot = window("a\u{e9}\n", 3, vec![block]);
        let frame = support::frame(snapshot.width, snapshot.height, vec![support::placed(0, 0, snapshot)]);
        LayoutEngine::new().unwrap().layout_frame(&Rc::new(frame), 1, None).is_err()
    };
    assert!(refused(block(0..2, Extent::Full)));
    assert!(refused(block(0..40, Extent::Full)));
    assert!(refused(Block { rail: Some(FaceHandle(7)), ..block(0..1, Extent::Full) }));
    assert!(!refused(block(0..1, Extent::Full)));
}
