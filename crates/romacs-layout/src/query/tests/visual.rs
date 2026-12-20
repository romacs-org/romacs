//! Hand-written display byte itineraries. Test both directions on the
//! same engine, including neighbors beyond the viewport.
use super::{CtxHold, plain_slice};
use crate::LayoutEngine;
use romacs_layout_input::{Hscroll, LineWrap, OneColumn, Query, Reply, SliceView};

fn itinerary(text: &str, width: u32, wrap: LineWrap, rtl: bool, bytes: &[usize]) {
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let slice = plain_slice(text);
    let view = SliceView::new(&slice);
    let ctx = hold.ctx(width, 10.0, wrap, Hscroll::default());
    let mut step = |pos, right| engine.query(&view, &ctx, &OneColumn, Query::Visual { pos, right, anchor: None }).unwrap();
    for pair in bytes.windows(2) {
        assert_eq!(step(pair[0], !rtl), Reply::Visual(pair[1]), "forward {pair:?} in {text:?}");
        assert_eq!(step(pair[1], rtl), Reply::Visual(pair[0]), "backward {pair:?} in {text:?}");
    }
    assert_eq!(step(bytes[0], rtl), Reply::VisualBoundary { end: false });
    assert_eq!(step(text.len(), !rtl), Reply::VisualBoundary { end: true });
}

#[test]
fn mixed_runs_and_numbers_follow_physical_neighbors() {
    itinerary("xאבy", 200, LineWrap::Window, false, &[0, 3, 1, 5, 6]);
    itinerary("א12ב", 200, LineWrap::Window, true, &[0, 3, 2, 4, 6]);
    itinerary("اabب", 10, LineWrap::Truncate, true, &[0, 3, 2, 4, 6]);
}

#[test]
fn wrapped_rows_resume_at_the_reading_edge() {
    itinerary("aאבגדz", 20, LineWrap::Window, false, &[0, 1, 5, 3, 7, 9, 10]);
    itinerary("אabcdב", 20, LineWrap::Window, true, &[0, 2, 4, 3, 5, 6, 8]);
}

#[test]
fn row_end_distinguishes_the_last_logical_stop_from_the_edit_limit() {
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let ctx = hold.ctx(50, 100.0, LineWrap::Word, Hscroll::default());
    for (text, caret, limit) in [
        ("aא בבבבב", 3, 4),
        ("aa\u{200b}bbbbb", 1, 5),
        ("aא\u{200b}בבבבב", 1, 6),
        ("aאב\u{200b}בבבבב", 3, 8),
        ("aب\u{64e}\u{200b}تتتتت", 1, 8),
        ("aאב\nnext", 5, 5),
    ] {
        let slice = plain_slice(text);
        let view = SliceView::new(&slice);
        for (exclusive, goal) in [(false, caret), (true, limit)] {
            let q = Query::RowEnd { from: 1, anchor: 0, exclusive };
            assert_eq!(engine.query(&view, &ctx, &OneColumn, q).unwrap(), Reply::PositionAt(goal), "{text:?}");
        }
    }
}

#[test]
fn stops_omit_combining_marks_and_formatting_controls() {
    itinerary("a\u{301}👩\u{200d}💻b", 200, LineWrap::Window, false, &[0, 3, 14, 15]);
    itinerary("ש\u{5b8}ל", 200, LineWrap::Window, true, &[0, 4, 6]);
    itinerary("ل\u{64e}ا", 200, LineWrap::Window, true, &[0, 4, 6]);
    itinerary("x\u{2067}אב\u{2069}y", 200, LineWrap::Window, false, &[0, 6, 4, 11, 12]);
}

#[test]
fn hard_line_breaks_and_empty_lines_are_stops() {
    itinerary("a\n\nxאבy\n", 200, LineWrap::Window, false, &[0, 1, 2, 3, 6, 4, 8, 9, 10]);
    itinerary("אב\nגד", 200, LineWrap::Window, true, &[0, 2, 4, 5, 7, 9]);
}

#[test]
fn shared_source_anchors_skip_display_strings_across_rows() {
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let ctx = hold.ctx(20, 10.0, LineWrap::Window, Hscroll::default());
    for (text, past) in [("a1234z", 5), ("a12\n34z", 6), ("aאבגדz", 9)] {
        let slice = plain_slice(text);
        let view = SliceView::new(&slice);
        let q = Query::Visual { pos: 1, right: true, anchor: Some((1, past)) };
        assert_eq!(engine.query(&view, &ctx, &OneColumn, q).unwrap(), Reply::Visual(past));
    }
}

#[test]
fn hard_break_enters_the_new_direction_at_its_reading_start() {
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let ctx = hold.ctx(200, 10.0, LineWrap::Window, Hscroll::default());
    let slice = plain_slice("a\n12א");
    let view = SliceView::new(&slice);
    // Strong Hebrew sets the base, so the rightmost cell is '2'.
    for (pos, expected) in [(1, 3), (3, 1)] {
        let q = Query::Visual { pos, right: true, anchor: None };
        assert_eq!(engine.query(&view, &ctx, &OneColumn, q).unwrap(), Reply::Visual(expected));
    }
}

#[test]
fn scrolled_motion_uses_the_current_buffer_policy() {
    use romacs_layout_input::BidiPolicy;
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let mut ctx = hold.ctx(20, 10.0, LineWrap::Truncate, Hscroll::uniform(20));
    let slice = plain_slice("aאבz");
    let view = SliceView::new(&slice);
    let q = Query::Visual { pos: 0, right: true, anchor: None };
    for (policy, expected) in [(BidiPolicy::fixed(false), 3), (BidiPolicy::disabled(), 1), (BidiPolicy::default(), 3)] {
        ctx.bidi = policy;
        assert_eq!(engine.query(&view, &ctx, &OneColumn, q).unwrap(), Reply::Visual(expected));
    }
}

#[test]
fn split_carets_require_two_physical_edges_on_the_same_row() {
    use romacs_layout_input::view::Split;
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let mut check = |text, width, cell, point, expected: Option<(bool, bool)>| {
        let slice = plain_slice(text);
        let view = SliceView::new(&slice);
        let ctx = hold.ctx(width, 100.0, LineWrap::Window, Hscroll::default());
        let split = expected.map(|(cell_rtl, row_rtl)| Split { cell, point, cell_rtl, row_rtl });
        for (pos, before) in [(cell, false), (point, true)] {
            let query = Query::Split { win_start: 0, pos, before };
            assert_eq!(engine.query(&view, &ctx, &OneColumn, query).unwrap(), Reply::Split(split), "{text} width {width}");
        }
    };
    check("aאבz", 100, 0, 1, Some((false, false)));
    check("aאבz", 100, 1, 3, None);
    check("aאבz", 100, 3, 5, Some((true, false)));
    check("aאבz", 10, 0, 1, Some((false, false)));
    // L1 turns this otherwise RTL space back to LTR at the soft break.
    check("aא ב", 30, 3, 4, Some((false, false)));
    check("aא ב", 30, 1, 3, Some((true, false)));
    check("aא ב", 40, 3, 4, None);
    check("aאב", 100, 3, 5, Some((true, false)));
    check("אבa", 100, 4, 5, Some((false, true)));
    check("אב", 100, 2, 4, None);
    check("aאבz", 100, 0, 1, Some((false, false)));
    check("اَabب", 100, 0, 4, Some((true, true)));
    check("א12ב", 100, 2, 3, None);
    check("a\u{200f}ב", 100, 0, 1, None);
}

#[test]
fn cancelled_visual_queries_retry_from_complete_geometry() {
    use romacs_layout_input::cancel::{STOPPED, with_probe};
    use std::cell::Cell;

    let hold = CtxHold::new();
    let slice = plain_slice(&"שלום سَلام 12 ".repeat(128));
    let view = SliceView::new(&slice);
    for wrap in [LineWrap::Window, LineWrap::Truncate] {
        let ctx = hold.ctx(210, 80.0, wrap, Hscroll::default());
        let query = |engine: &mut LayoutEngine| engine.query(&view, &ctx, &OneColumn,
            Query::Visual { pos: slice.utf8.len(), right: true, anchor: None });
        let expected = query(&mut LayoutEngine::cells(10, 10)).unwrap();
        for stop in [1, 5, 9, 14, 17] {
            let polls = Cell::new(0);
            let mut engine = LayoutEngine::cells(10, 10);
            let answer = with_probe(move || {
                polls.set(polls.get() + 1);
                polls.get() == stop
            }, || query(&mut engine));
            assert_eq!(answer.unwrap_err(), STOPPED);
            assert_eq!(query(&mut engine).unwrap(), expected);
        }
    }
}
