//! `LayoutEngine` compares the entire painted frame and `WindowEnd` to the
//! independent walker in these tests, including after a warm restart.

use crate::{metrics_snapshot, px, test_fonts};
use romacs_display_protocol::FrameGlyph;
use romacs_layout_input::{FontAlternativeState, FontSelectionState, Hscroll, LineWrap, MeasureInput, NoFont,
                          OneColumn, Stretch, StretchWidth, WindowSnapshot};
use std::sync::Arc;

fn window(text: &str) -> WindowSnapshot {
    let mut snapshot = metrics_snapshot(&test_fonts::face("Liberation Sans", 20.0));
    snapshot.text.utf8 = text.to_owned();
    snapshot.width = 480;
    snapshot.height = 240;
    snapshot
}

#[test]
fn hebrew_cells_keep_logical_bytes_at_the_right_edge() {
    let snapshot = window("אב12");
    let mut engine = test_fonts::engine();
    let frame = engine.layout(&snapshot, 1).unwrap();
    let mut cells: Vec<_> = frame.glyphs().filter_map(|g| match g {
        FrameGlyph::Char { x, width, byte: Some(byte), .. } | FrameGlyph::Shaped { x, width, byte: Some(byte), .. } => Some((x, width, byte)),
        _ => None,
    }).collect();
    cells.sort_by(|a, b| a.0.total_cmp(&b.0));
    assert_eq!(cells.iter().map(|c| c.2).collect::<Vec<_>>(), [4, 5, 2, 0]);
    assert_eq!(px::extent(cells[3].0 + cells[3].1), snapshot.width);
}

#[test]
fn measurement_charges_the_drawn_cell_once_per_grapheme() {
    let snapshot = window("سَلَام 12\nשָלוֹם");
    let input = MeasureInput {
        font_selection: FontSelectionState::default(), font_alternatives: FontAlternativeState::default(), fontsets: Arc::default(),
        faces: snapshot.faces.clone(), text: snapshot.text.clone(), no_font: NoFont::default(),
    };
    let mut engine = test_fonts::engine();
    let measured = engine.measure(&input, &OneColumn).unwrap();
    assert_eq!(measured.glyphs.len(), snapshot.text.utf8.chars().count());
    let mut expected = Vec::new();
    for (ch, &(advance, _)) in snapshot.text.utf8.chars().zip(&measured.glyphs) {
        if matches!(ch, '\u{64e}' | '\u{5b8}' | '\u{5b9}' | '\n') { assert_eq!(advance, 0); }
        if advance > 0 { expected.push(advance); }
    }
    let frame = engine.layout(&snapshot, 1).unwrap();
    let mut drawn: Vec<_> = frame.glyphs().filter_map(|glyph| match glyph {
        FrameGlyph::Char { width, slot_id, byte: Some(at), .. } | FrameGlyph::Shaped { width, slot_id, byte: Some(at), .. }
            if width > 0.0 => Some((slot_id.row, at, px::extent(width))),
        _ => None,
    }).collect();
    drawn.sort_unstable();
    assert_eq!(drawn.into_iter().map(|g| g.2).collect::<Vec<_>>(), expected);
}

#[test]
fn a_mixed_line_wraps_and_scrolls_like_a_fresh_walk() {
    let mut engine = test_fonts::engine();
    let mut presentation = 0;
    for text in ["שלום עולם 123 English", "ABC السلام عليكم 123 xyz"] {
        let mut snapshot = window(text);
        snapshot.width = 84;
        let space = text.find(' ').unwrap();
        snapshot.stretches.push(Stretch { byte: space, width: StretchWidth::AlignTo(58, romacs_layout_input::AlignEdge::Left), tree: None, rule: None });
        for (wrap, shift) in [(LineWrap::Window, 0), (LineWrap::Word, 0), (LineWrap::Truncate, 13)] {
            snapshot.wrap = wrap;
            snapshot.hscroll = Hscroll::uniform(shift);
            for start in [0, space + 1] {
                snapshot.start_byte = start;
                for point in text[start..].char_indices().map(|(i, _)| i + start).chain([text.len()]) {
                    snapshot.point_byte = point;
                    presentation += 1;
                    engine.layout(&snapshot, presentation).unwrap();
                }
            }
        }
    }
    assert_eq!(engine.counts().1, 0);
}
