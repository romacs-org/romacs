//! An overlay's place read from its own row, against the walk of every
//! glyph it stands for.
use super::*;
use crate::BoxVerticalEdges;
use crate::call_count;
use crate::display_rows::{DisplayRow, Look, PlacedRow, RowExtra, RowGlyph, RowInk, RowKind};
use crate::font::ShapedSpan;
use crate::frame_glyphs::GlyphRowRole;
use crate::types::{Color, DisplayWindowId};

/// A glyph of KIND, W wide and H high at (X, Y) of its row, raised by DY.
fn glyph(kind: RowKind, byte: u32, (x, y, dy): (f32, f32, f32), (width, height): (f32, f32)) -> RowGlyph {
    let ch = if kind == RowKind::Char { u32::from('x') } else { u32::from(kind == RowKind::Shaped) };
    RowGlyph { x, y, dy, width, height, ascent: 12.0, ch, byte, slot: 0, kind, look: Look::new(BoxVerticalEdges::Both, RowInk::Face) }
}

/// COUNT characters W wide, the first showing BYTE at X.
fn text(count: u16, byte: u32, x: f32, width: f32) -> Vec<RowGlyph> {
    (0..count).map(|c| glyph(RowKind::Char, byte + u32::from(c), (x + f32::from(c) * width, 0.0, 0.0), (width, 16.0))).collect()
}

fn place(frame: &mut FrameGlyphBuffer, (window, role): (i64, GlyphRowRole), origin: (f32, f32), glyphs: Vec<RowGlyph>) {
    let extras = vec![
        RowExtra::Stretch { bg: Color::BLACK, tree: None, rule: None, ink: false },
        RowExtra::Shaped(ShapedSpan { base: 'x', glyphs: std::sync::Arc::default() }),
    ];
    frame.rows.place(PlacedRow {
        origin, window: DisplayWindowId::new(window), role, clip: Some(Rect::new(origin.0, 0.0, 400.0, 300.0)), ink_clip: None,
        cell: (8.0, 16.0), palette: [FaceId::new(0); 3].into(), row: std::sync::Arc::new(DisplayRow::new(glyphs, extras)),
    });
}

fn flash(window: u64, rise: (f32, f32), byte: u32, cols: u32) -> TextAnimation {
    let kind = TextAnimationKind::Flash { epoch: 1, colour: [212, 138, 32], duration_ms: 240 };
    TextAnimation { window, top: 0, cols, rows: 1, anchor: Some(10), rise: Some(rise), row_byte: Some(byte), fps: 60, moving: true, still: false, kind }
}

/// The glyphs a flash on the middle one of COUNT rows reads to be placed.
fn read(count: u16) -> u64 {
    let mut frame = FrameGlyphBuffer::new();
    for row in 0..count { place(&mut frame, (1, GlyphRowRole::Text), (0.0, f32::from(row) * 16.0), text(80, 0, 0.0, 8.0)); }
    let middle = flash(1, (f32::from(count / 2) * 16.0, 16.0), 3, 5);
    let before = call_count::of("rows.glyphs-read");
    assert!(middle.anchored_block(&frame).is_some());
    call_count::of("rows.glyphs-read") - before
}

#[test]
fn an_overlay_reads_no_more_glyphs_with_more_rows_on_screen() {
    assert_eq!((read(1), read(45)), (80, 80));
}

/// Every glyph of FRAME looked at, twice: the place by definition.
fn walked(animation: &TextAnimation, frame: &FrameGlyphBuffer) -> Option<(Rect, Option<Rect>, f32)> {
    let ((top, height), byte) = (animation.rise?, animation.row_byte?);
    let laid: Vec<_> = frame.glyphs().filter_map(|glyph| match glyph {
        FrameGlyph::Char { slot_id, row_role, x, y, width, clip_rect, byte, ascent, .. } | FrameGlyph::Shaped { slot_id, row_role, x, y, width, clip_rect, byte, ascent, .. } =>
            Some((slot_id, row_role, (x, y, width), clip_rect, byte, Some(ascent))),
        FrameGlyph::Stretch { slot_id, row_role, x, y, width, clip_rect, .. } => Some((slot_id, row_role, (x, y, width), clip_rect, None, None)),
        _ => None,
    }).filter(|(slot, role, ..)| role.is_text_row() && slot.window_id.get().cast_unsigned() == animation.window).collect();
    let &(_, _, (x, y, cell), clip, _, ascent) = laid.iter().find(|(_, _, (_, y, _), _, b, _)| *b == Some(byte) && *y > top - 0.5 && *y < top + height.max(1.0))?;
    let mut row: Vec<_> = laid.iter().filter(|(_, _, (gx, gy, _), ..)| (gy - y).abs() < 0.5 && *gx >= x).collect();
    row.sort_by(|a, b| a.2.0.total_cmp(&b.2.0));
    let (mut left, mut right) = (px::of(animation.cols), x);
    for (_, _, (gx, _, width), _, _, ascent) in row {
        if left <= 0.0 { break; }
        let columns = if ascent.is_none() { (width / cell.max(1.0)).round().max(1.0) } else { 1.0 };
        right = if columns > left { gx + left * cell } else { gx + width };
        left -= columns;
    }
    Some((Rect::new(x, top, right - x + cell * left.max(0.0), height), clip, y - top + ascent? * 2.0 / 3.0))
}

/// Two windows side by side, their rows 16 high but where said: one partly
/// above the view; a tab among text; shaped cells; small text settled on a
/// tall character's baseline, some of it a piece of its own; another row in
/// two pieces; two wrapped lines in one; and a mode line with bytes too.
fn frame() -> FrameGlyphBuffer {
    let mut frame = FrameGlyphBuffer::new();
    let tab = |byte: u32, x: f32| glyph(RowKind::Stretch, byte, (x, 0.0, 0.0), (56.0, 16.0));
    for (window, left, cell) in [(1, 0.0, 8.0), (2, 200.0, 12.0)] {
        let mut put = |y: f32, glyphs| place(&mut frame, (window, GlyphRowRole::Text), (left, y), glyphs);
        put(-6.0, text(6, 0, 0.0, cell));
        put(10.0, [text(1, 0, 0.0, cell), vec![tab(RowGlyph::NO_BYTE, cell)], text(6, 2, cell + 56.0, cell)].concat());
        put(26.0, (0u16..6).map(|c| glyph(RowKind::Shaped, u32::from(c) * 2, (f32::from(c) * cell, 0.0, 0.0), (cell, 16.0))).collect());
        put(42.0, vec![glyph(RowKind::Char, 0, (0.0, 0.0, 0.0), (20.0, 32.0)), glyph(RowKind::Char, 1, (20.0, 0.0, 13.0), (cell, 16.0))]);
        put(55.0, text(3, 2, 20.0 + cell, cell));
        put(74.0, text(3, 0, 0.0, cell));
        put(74.25, text(4, 3, 3.0 * cell, cell + 2.0));
        put(90.0, [text(5, 0, 0.0, cell), text(5, 5, 0.0, cell).into_iter().map(|g| RowGlyph { y: 16.0, ..g }).collect()].concat());
        place(&mut frame, (window, GlyphRowRole::ModeLine), (left, 122.0), text(8, 0, 0.0, cell));
    }
    frame
}

#[test]
fn an_overlay_is_placed_as_the_walk_of_every_glyph_places_it() {
    let placed = frame();
    // An overlay that covers its text leaves its row a run of glyphs.
    let mut covered = placed.clone();
    clear_within(&mut covered, 1, Rect::new(16.0, 10.0, 60.0, 90.0));
    assert!(covered.rows.rows().any(|row| matches!(row, FrameRow::Loose { .. })));
    let mut shown = 0;
    for frame in [&placed, &covered] {
        for (window, byte, cols) in (1..=3).flat_map(|w| (0..12).flat_map(move |b| [1, 3, 9, 30].map(|cols| (w, b, cols)))) {
            for (top, height) in [(-6.0, 16.0), (10.0, 16.0), (26.0, 16.0), (42.0, 32.0), (74.0, 16.0), (90.0, 16.0), (106.0, 16.0), (122.0, 16.0)] {
                let animation = flash(window, (top, height), byte, cols);
                let expected = walked(&animation, frame);
                shown += usize::from(expected.is_some());
                assert_eq!(animation.anchored_block(frame), expected, "{animation:?}");
            }
        }
    }
    assert!(shown > 300, "only {shown} places compared");
}
