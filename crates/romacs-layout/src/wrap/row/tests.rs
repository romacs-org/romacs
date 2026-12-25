//! Physical cell positions from hand-ordered lines, in logical UTF-8 bytes.
use crate::{LayoutEngine, Px};
use romacs_layout_input::{
    BidiPolicy, Decor, Face, FontAlternativeState, FontSelectionState, Hscroll, LineWrap,
    NoFont, OneColumn, Query, Reply, SliceView, TextSlice, WindowCtx,
};
use std::sync::Arc;

fn check_cells(text: &str, width: u32, wrap: LineWrap, shift: u32, rows: &[(f32, &[usize])]) {
    let faces = [Face {
        foreground: [255; 3], background: [0; 3], family: "monospace".into(),
        pixel_size: 16.0, weight: 400, italic: false, width: 5, decor: Decor::default(),
    }];
    let ctx = WindowCtx {
        window_id: 1, width, body_height: 100.0, vscroll_px: 0, hscroll: Hscroll::uniform(shift),
        wrap, tab_width: 8, left_fringe: 8, right_fringe: 8, line_glyphs: [None; 2],
        line_numbers: None, spacing: romacs_layout_input::Spacing::default(), faces: &faces, start_byte: None, point_byte: None, bidi: BidiPolicy::default(),
        font_selection: FontSelectionState::default(), font_alternatives: &FontAlternativeState::default(),
        fontsets: &Arc::default(), no_font: &NoFont::default(),
    };
    let slice = TextSlice { utf8: text.into(), face_runs: vec![], raw: vec![], extends: vec![] };
    let view = SliceView::new(&slice);
    let mut engine = LayoutEngine::cells(10, 10);
    let mut ask = |q| engine.query(&view, &ctx, &OneColumn, q).expect("cell query");
    let mut y = 5.0;
    for &(mut x, bytes) in rows {
        for &pos in bytes {
            let Reply::XOf(place) = ask(Query::XOf { pos }) else { panic!("XOf") };
            assert_eq!(Px(place.x), Px(x), "{text:?} at {pos}");
            for dx in [1.0, 9.0] {
                let Reply::PositionAtXy(Some(hit)) = ask(Query::PositionAtXy { win_start: 0, x: x + dx, y })
                    else { panic!("hit") };
                assert_eq!(hit.byte, pos, "{text:?} at ({x}, {y})");
            }
            x += 10.0;
        }
        y += 10.0;
    }
}

#[test]
fn wrap_keeps_logical_ranges_and_reorders_each_mixed_row() {
    check_cells("aאבגדהוזחb", 30, LineWrap::Window, 0,
        &[(0.0, &[0, 3, 1]), (0.0, &[9, 7, 5]), (0.0, &[15, 13, 11]), (0.0, &[17, 18])]);
    check_cells("אabcdefghב", 30, LineWrap::Window, 0,
        &[(0.0, &[2, 3, 0]), (0.0, &[4, 5, 6]), (0.0, &[7, 8, 9]), (10.0, &[12, 10])]);
}

#[test]
fn rtl_end_and_scroll_use_physical_coordinates() {
    check_cells("אב12", 80, LineWrap::Window, 0, &[(30.0, &[6, 4, 5, 2, 0])]);
    check_cells("אבגדהו", 30, LineWrap::Truncate, 20, &[(0.0, &[8, 6, 4])]);
}

#[test]
fn arabic_word_wrap_moves_whole_words() {
    check_cells("اب جد", 40, LineWrap::Word, 0, &[(10.0, &[4, 2, 0]), (10.0, &[9, 7, 5])]);
}

#[test]
fn niqqud_and_directional_marks_add_no_click_targets() {
    check_cells("א\u{05b0}\u{200f}ב", 50, LineWrap::Window, 0, &[(20.0, &[9, 7, 0])]);
}

#[test]
fn exact_fit_eol_has_its_own_stop_in_the_reading_end_fringe() {
    check_cells("אבג", 30, LineWrap::Window, 0, &[(-10.0, &[6, 4, 2, 0])]);
    check_cells("aאב", 30, LineWrap::Window, 0, &[(0.0, &[0, 3, 1, 5])]);
}

#[test]
fn full_rows_paint_the_newline_in_the_correct_fringe() {
    use crate::{Color, ink, metrics_snapshot, new_frame, px, test_fonts};
    use romacs_display_protocol::FrameGlyph;

    let mut engine = test_fonts::engine();
    for (text, rtl) in [("אבג", true), ("aאב", false)] {
        let mut window = metrics_snapshot(&test_fonts::face("Liberation Sans", 20.0));
        window.text.utf8 = text.to_owned();
        window.point_byte = text.len();
        window.height = 80;
        window.width = 300;
        window.chrome.left_fringe = 3;
        window.chrome.right_fringe = 4;
        let sample = engine.layout(&window, 1).expect("measure text");
        window.width = sample.glyphs().filter_map(|g| match g {
            FrameGlyph::Char { width, byte: Some(_), .. } | FrameGlyph::Shaped { width, byte: Some(_), .. } => Some(px::extent(width)),
            _ => None,
        }).sum();
        assert!(window.width > 0);
        let mut frame = new_frame(1, window.width + 7, window.height, 2, engine.store.catalog).expect("frame");
        let cursor = Some((true, Color::from_pixel(0x00ff_ffff)));
        engine.store.cache.begin();
        let end = engine.store.window(&window, Some((&mut frame, &mut 0)), ((3.0, 0.0), ink::Room::default()),
                                      cursor, &NoFont::default(), &OneColumn).expect("window");
        engine.store.cache.finish();
        assert_eq!(end.rows.len(), 1);
        let cursor = frame.active_cursor().expect("fringe cursor");
        assert!(cursor.char_cell.is_none());
        let expected = if rtl { (0.0, 3.0) } else { (3.0 + px::of(window.width), 4.0) };
        assert_eq!((Px(cursor.x), Px(cursor.width)), (Px(expected.0), Px(expected.1)));
    }
}
