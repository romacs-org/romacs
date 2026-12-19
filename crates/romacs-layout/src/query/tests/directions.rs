//! Hard-line context must survive cache hits, omitted text and row restarts.
use super::*;
use romacs_layout_input::BidiPolicy;

#[test]
fn warm_arrows_reuse_the_fitted_order_without_filtering_it_in_place() {
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let ctx = hold.ctx(20, 20.0, LineWrap::Truncate, Hscroll::default());
    let text = plain_slice("xאבy");
    let view = SliceView::new(&text);
    let arrangements = || romacs_display_protocol::call_count::of("layout.visual-arrangements");
    let cold = arrangements();
    q_x(&mut engine, &view, &ctx, 0);
    let warm = arrangements();
    assert!(warm > cold);
    for (pos, right, anchor, next) in [
        (0, true, Some((0, 5)), 5),
        (0, true, None, 3),
        (3, true, None, 1),
        (1, false, None, 3),
        (5, false, Some((1, 6)), 0),
        (5, false, None, 1),
    ] {
        let query = Query::Visual { pos, right, anchor };
        assert_eq!(engine.query(&view, &ctx, &OneColumn, query).unwrap(), Reply::Visual(next));
        assert_eq!(arrangements(), warm);
    }
}

#[test]
fn neutral_lines_keep_their_own_paragraph_in_queries_and_snapshots() {
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let mut ctx = hold.ctx(100, 40.0, LineWrap::Window, Hscroll::default());
    let mut snapshot = crate::metrics_snapshot(&hold.faces[0]);
    snapshot.width = ctx.width;
    snapshot.height = 40;
    snapshot.wrap = ctx.wrap;
    snapshot.chrome.left_fringe = ctx.left_fringe;
    snapshot.chrome.right_fringe = ctx.right_fringe;
    snapshot.text = plain_slice("123\n123\n");
    for rtl in [true, false] {
        ctx.bidi = BidiPolicy::for_lines([(0, rtl), (4, !rtl)]);
        snapshot.bidi = ctx.bidi.clone();
        for pos in [0, 4] {
            snapshot.point_byte = pos;
            let query = q_x(&mut engine, &SliceView::new(&snapshot.text), &ctx, pos);
            let end = engine.store.window(&snapshot, None, ((0.0, 0.0), crate::ink::Room::default()), None, ctx.no_font, &OneColumn).unwrap();
            assert_eq!(end.point, Some(query));
            let x = if (pos == 0) == rtl { 70.0 } else { 0.0 };
            assert_eq!(crate::Px(query.x), crate::Px(x));
        }
    }
}

#[test]
fn bracket_policy_participates_in_the_row_key() {
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let mut ctx = hold.ctx(160, 40.0, LineWrap::Window, Hscroll::default());
    let text = plain_slice("a (אב) גדהו");
    let view = SliceView::new(&text);
    let close = "a (אב".len();
    for (inhibit, x, wrapped) in [(false, 50.0, 1), (true, 80.0, 2), (false, 50.0, 2)] {
        ctx.bidi = BidiPolicy::fixed(false).with_inhibit_bpa(inhibit);
        assert_eq!(crate::Px(q_x(&mut engine, &view, &ctx, close).x), crate::Px(x));
        assert_eq!(engine.counts().0.rows_wrapped, wrapped);
    }
}

#[test]
fn truncation_cannot_hide_the_first_strong_character() {
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let ctx = hold.ctx(80, 40.0, LineWrap::Truncate, Hscroll::default());
    let text = plain_slice(&format!("{}א", "-".repeat(300)));
    let view = SliceView::new(&text);
    let q = Query::Project { start: 0, limit: text.utf8.len(), rows: 1 };
    assert_eq!(engine.query(&view, &ctx, &OneColumn, q).unwrap(), Reply::Projection(None));
    let place = q_x(&mut engine, &view, &ctx, 0);
    assert_eq!(crate::Px(place.x), crate::Px(70.0));
    assert!(place.truncated_left && !place.truncated_right);
    assert_eq!(q_xy(&mut engine, &view, &ctx, 0, 73.0, 3.0).unwrap().byte, 0);
}

#[test]
fn a_continuation_keeps_an_offscreen_override() {
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let ctx = hold.ctx(40, 40.0, LineWrap::Window, Hscroll::default());
    let text = plain_slice("a\u{202e}bcdefghij\u{202c}");
    let view = SliceView::new(&text);
    // The first row contains a,b,c,d and the zero-width override.
    let start = "a\u{202e}bcd".len();
    for (x, at) in [(5.0, start + 3), (35.0, start)] {
        assert_eq!(q_pos(&mut engine, &view, &ctx, start, Goal::Window(x)), at);
        assert_eq!(q_xy(&mut engine, &view, &ctx, start, x, 3.0).unwrap().byte, at);
        assert_eq!(q_xy(&mut engine, &view, &ctx, 0, x, 13.0).unwrap().byte, at);
    }
    let span = q_span(&mut engine, &view, &ctx, start, start + 3);
    assert_eq!(span.rows.len(), 1);
    assert_eq!(span.rows[0].start, start);
    assert_eq!(crate::Px(span.widest), crate::Px(30.0));
}

#[test]
fn rtl_scroll_hides_the_reading_start_on_the_right() {
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let ctx = hold.ctx(40, 40.0, LineWrap::Truncate, Hscroll::uniform(20));
    let text = plain_slice("אבגדהוזח");
    let view = SliceView::new(&text);
    assert!(q_vis(&mut engine, &view, &ctx, 0, Some(0)).unwrap().right_hidden);
    assert!(q_vis(&mut engine, &view, &ctx, 0, Some(14)).unwrap().left_hidden);
    let middle = q_vis(&mut engine, &view, &ctx, 0, Some(6)).unwrap();
    assert!(!middle.left_hidden && !middle.right_hidden);
    assert_eq!(crate::Px(middle.rect[0]), crate::Px(20.0));
    assert_eq!(q_xy(&mut engine, &view, &ctx, 0, 21.0, 3.0).unwrap().byte, 6);
    let leftmost = q_vis(&mut engine, &view, &ctx, 0, Some(10)).unwrap();
    assert_eq!(crate::Px(leftmost.text_x), crate::Px(-20.0));
    assert_eq!(q_pos(&mut engine, &view, &ctx, 0, Goal::Text(leftmost.text_x)), 10);
}

#[test]
fn continuation_space_uses_the_fringe_on_the_reading_end() {
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let mut ctx = hold.ctx(40, 40.0, LineWrap::Window, Hscroll::default());
    ctx.left_fringe = 0;
    let text = plain_slice("אבגדה");
    let view = SliceView::new(&text);
    for (rtl, next) in [(false, 8), (true, 6)] {
        ctx.bidi = BidiPolicy::fixed(rtl);
        assert_eq!(q_rows(&mut engine, &view, &ctx, 0, 1).pos, next);
    }
}
