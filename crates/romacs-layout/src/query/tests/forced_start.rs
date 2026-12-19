//! Point placement and arrows use the same row breaks as the viewport.
use super::*;
use romacs_layout_input::{FrameSnapshot, MeasureInput, Measured, WindowEnd};
use romacs_vm::{LayoutHost, Vm};

#[test]
fn forced_rows_keep_hidden_neighbors_and_rewrap_the_rest_of_the_line() {
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let mut ctx = hold.ctx(30, 30.0, LineWrap::Window, Hscroll::default());
    let text = plain_slice("aאבגדה");
    let view = SliceView::new(&text);
    for (start, order) in [(1, [0, 5, 3, 1, 9, 7, 11]), (0, [0, 3, 1, 9, 7, 5, 11])] {
        ctx.start_byte = Some(start);
        for pair in order.windows(2) {
            for (pos, right, expected) in [(pair[0], true, pair[1]), (pair[1], false, pair[0])] {
                let q = Query::Visual { pos, right, anchor: None };
                assert_eq!(engine.query(&view, &ctx, &OneColumn, q).unwrap(), Reply::Visual(expected), "{start} {pair:?}");
            }
        }
        for &pos in order.iter().filter(|&&at| (start..text.utf8.len()).contains(&at)) {
            let placed = q_vis(&mut engine, &view, &ctx, start, Some(pos)).unwrap();
            let x = q_x(&mut engine, &view, &ctx, pos).x;
            assert_eq!(crate::Px(x), crate::Px(placed.rect[0]));
            assert_eq!(q_xy(&mut engine, &view, &ctx, start, x + 5.0, placed.row_y + 5.0).unwrap().byte, pos);
        }
    }
}

#[test]
fn forced_rtl_row_keeps_the_hidden_arabic_base() {
    let (mut engine, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let mut ctx = hold.ctx(30, 30.0, LineWrap::Window, Hscroll::default());
    let text = plain_slice("اabcde");
    let view = SliceView::new(&text);
    ctx.start_byte = Some(2);
    // The Arabic letter is offscreen. Read the Latin row from its right edge.
    for (pos, right, expected) in [(3, true, 4), (4, true, 0), (0, false, 4), (2, false, 6)] {
        let q = Query::Visual { pos, right, anchor: None };
        assert_eq!(engine.query(&view, &ctx, &OneColumn, q).unwrap(), Reply::Visual(expected));
    }
    let place = q_x(&mut engine, &view, &ctx, 4);
    assert_eq!(crate::Px(place.x), crate::Px(20.0));
    assert!(place.rtl_width.is_some());
}

struct Cells {
    engine: LayoutEngine,
    start: usize,
}

impl LayoutHost for Cells {
    fn measure(&mut self, input: &MeasureInput, columns: &dyn Columns) -> Result<Measured, String> {
        self.engine.measure(input, columns)
    }

    fn lay_out(&mut self, frame: &FrameSnapshot, columns: &dyn Columns) -> Result<Vec<WindowEnd>, String> {
        self.engine.lay_out(frame, columns)
    }

    fn query(&mut self, view: &dyn TextView, ctx: &WindowCtx<'_>, columns: &dyn Columns, q: Query) -> Result<Reply, String> {
        let ctx = WindowCtx { width: 30, left_fringe: 8, right_fringe: 8, ..ctx.clone() };
        if let Query::Visual { pos, .. } = q {
            assert_eq!(ctx.start_byte, Some(self.start));
            assert_eq!(pos, self.start + 2);
            let Reply::XOf(place) = self.engine.query(view, &ctx, columns, Query::XOf { pos: pos + 2 })? else { panic!() };
            assert_eq!(crate::Px(place.x), crate::Px(0.0));
        }
        self.engine.query(view, &ctx, columns, q)
    }
}

#[test]
fn marker_reaches_plain_and_materialized_visual_queries_in_view_bytes() {
    // The second case materializes only the second line, hiding its first byte.
    for (setup, start, marker) in [
        (r#"(insert "p\naאבגדה")"#, 3, 4),
        (r#"(insert "p\nxaאבגדה") (put-text-property 3 4 'invisible t)"#, 1, 5),
    ] {
        let mut vm = Vm::new();
        vm.set_frame_geometry(800, 600, 10, 10).unwrap();
        vm.eval_source("(setq truncate-lines nil truncate-partial-width-windows nil word-wrap nil
                              buffer-invisibility-spec t bidi-display-reordering t
                              nobreak-char-display nil glyphless-char-display nil)").unwrap();
        vm.eval_source(setup).unwrap();
        vm.eval_source(&format!("(set-window-start nil {marker}) (goto-char {})", marker + 1)).unwrap();
        vm.set_layout_host(Some(Box::new(Cells { engine: LayoutEngine::cells(10, 10), start })));
        assert_eq!(vm.eval_source("(move-point-visually -1)").unwrap().as_integer().unwrap(), marker + 2);
        assert_eq!(vm.eval_source("(romacs--move-to-visual-row-end)").unwrap().as_integer().unwrap(), marker + 2);
        assert_eq!(vm.eval_source("(romacs--move-to-visual-row-end t)").unwrap().as_integer().unwrap(), marker + 3);
    }
}
