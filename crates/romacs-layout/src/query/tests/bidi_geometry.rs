//! Fixed cell expectations independent of both layout walkers.
use super::*;
use romacs_layout_input::BidiPolicy;

fn check_cells(engine: &mut LayoutEngine, ctx: &WindowCtx<'_>, s: &str, origin: f32, visual: &[usize]) {
    let text = plain_slice(s);
    let view = SliceView::new(&text);
    let bytes: Vec<_> = s.char_indices().map(|(byte, _)| byte).collect();
    assert_eq!(bytes.len(), visual.len());
    let mut left = origin;
    for &index in visual {
        let byte = bytes[index];
        let place = q_x(engine, &view, ctx, byte);
        assert_eq!(crate::Px(place.x), crate::Px(left), "{s:?} char {index}");
        let click = left + 4.0;
        let hit = q_xy(engine, &view, ctx, 0, click, 3.0).expect("a visible cell");
        assert_eq!(hit.byte, byte, "xy {s:?} char {index}");
        assert_eq!(q_pos(engine, &view, ctx, 0, Goal::Window(click)), byte);
        left += 10.0;
    }
}

#[test]
fn mixed_text_keeps_digits_in_reading_order() {
    let mut engine = LayoutEngine::cells(10, 10);
    let hold = CtxHold::new();
    let ctx = hold.ctx(120, 80.0, LineWrap::Window, Hscroll::default());
    check_cells(&mut engine, &ctx, "a אב 12", 0.0, &[0, 1, 5, 6, 4, 3, 2]);
    check_cells(&mut engine, &ctx, "اب 12 a", 50.0, &[6, 5, 3, 4, 2, 1, 0]);
    check_cells(&mut engine, &ctx, "אב ١٢", 70.0, &[3, 4, 2, 1, 0]);
}

#[test]
fn direction_changes_invalidate_plain_and_mixed_cached_lines() {
    let mut engine = LayoutEngine::cells(10, 10);
    let hold = CtxHold::new();
    let mut ctx = hold.ctx(100, 80.0, LineWrap::Window, Hscroll::default());
    for rtl in [false, true, false] {
        ctx.bidi = BidiPolicy::fixed(rtl);
        let x = if rtl { 70.0 } else { 0.0 };
        check_cells(&mut engine, &ctx, "123", x, &[0, 1, 2]);
        check_cells(&mut engine, &ctx, "אבג", x, &[2, 1, 0]);
    }
    ctx.bidi = BidiPolicy::disabled();
    check_cells(&mut engine, &ctx, "אבג", 0.0, &[0, 1, 2]);
}

#[test]
fn a_wrapped_rtl_run_is_reordered_once_per_row() {
    let hold = CtxHold::new();
    let ctx = hold.ctx(40, 100.0, LineWrap::Window, Hscroll::default());
    let mut engine = LayoutEngine::cells(10, 10);
    let text = plain_slice("aאבגדהוזחטי");
    let view = SliceView::new(&text);
    // Each row starts at a logical byte, even when the viewport starts there.
    for (start, y, order) in [(0, 3.0, &[0, 5, 3, 1][..]), (7, 13.0, &[13, 11, 9, 7]), (15, 23.0, &[19, 17, 15])] {
        let mut x = 0.0;
        for &byte in order {
            assert_eq!(crate::Px(q_x(&mut engine, &view, &ctx, byte).x), crate::Px(x));
            assert_eq!(q_xy(&mut engine, &view, &ctx, 0, x + 3.0, y).unwrap().byte, byte);
            assert_eq!(q_pos(&mut engine, &view, &ctx, start, Goal::Window(x + 3.0)), byte);
            x += 10.0;
        }
    }
}

#[test]
fn scrolling_to_rtl_eol_keeps_the_unscrolled_coordinate() {
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let text = plain_slice("אבגדהוזח");
    let view = SliceView::new(&text);
    for shift in [0, 60, 0] {
        let ctx = hold.ctx(40, 40.0, LineWrap::Truncate, Hscroll::uniform(shift));
        let end = q_x(&mut engine, &view, &ctx, 16);
        assert!(end.at_eol);
        assert_eq!(crate::Px(end.line_x), crate::Px(-50.0));
        if shift == 60 {
            assert_eq!(crate::Px(end.x), crate::Px(10.0));
            let hit = q_vis(&mut engine, &view, &ctx, 0, Some(16)).unwrap();
            assert!(!hit.left_hidden && !hit.right_hidden);
        } else {
            assert!(end.truncated_left);
            assert_eq!(q_x(&mut engine, &view, &ctx, 2).coverage, romacs_layout_input::RowCoverage::Spans);
        }
    }
}
