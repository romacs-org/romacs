//! A place some pixels from a window's top: `Query::Scrolled` on real rows.
//! What it does with their heights is `query/place.rs`'s to test.
use super::*;
use romacs_layout_input::{Scrolled, Travel};

fn q_scrolled(eng: &mut LayoutEngine, view: &dyn TextView, ctx: &WindowCtx<'_>, (start, y): (usize, f32), by: f32) -> (usize, f32, f32) {
    match eng.query(view, ctx, &OneColumn, Query::Scrolled { start, y, travel: Travel::Pixels(by) }).unwrap() {
        Reply::Scrolled(Scrolled { start, y, moved, .. }) => (start, y, moved),
        _ => panic!(),
    }
}

/// Rows of 10 pixels, four letters of each line's nine and a newline a row:
/// `abcd` `efgh` `i`.
#[test]
fn pixels_from_the_top_find_the_row_there_and_what_the_text_ends_short_of() {
    let (mut eng, hold) = (LayoutEngine::cells(10, 10), CtxHold::new());
    let slice = plain_slice("abcdefghi\nabcdefghi\nabcdefghi\n");
    let (view, ctx) = (SliceView::new(&slice), hold.ctx(40, 50.0, LineWrap::Window, Hscroll::default()));
    for (from, by, want) in [
        // Down, through a line's own rows and into the next line's.
        ((0, 0.0), 9.0, (0, 9.0, 9.0)), ((0, 0.0), 10.0, (4, 0.0, 10.0)), ((4, 3.0), 10.0, (8, 3.0, 10.0)), ((8, 0.0), 14.0, (10, 4.0, 14.0)),
        // The last row with text stops at the top, not the empty one after it.
        ((0, 0.0), 80.0, (28, 0.0, 80.0)), ((0, 0.0), 83.0, (28, 0.0, 80.0)), ((28, 0.0), 7.0, (28, 0.0, 0.0)),
        // Up, by whole rows and parts of them.
        ((14, 0.0), -3.0, (10, 7.0, -3.0)), ((14, 0.0), -10.0, (10, 0.0, -10.0)), ((10, 0.0), -1.0, (8, 9.0, -1.0)), ((10, 2.0), -27.0, (0, 5.0, -27.0)),
        // The text's top, exactly and past it.
        ((10, 0.0), -30.0, (0, 0.0, -30.0)), ((10, 0.0), -34.0, (0, 0.0, -30.0)), ((0, 0.0), -7.0, (0, 0.0, 0.0)),
        // From within a row, where a window's width changed: on from the
        // whole of it, and to the beginning of the text.
        ((16, 0.0), 10.0, (20, 0.0, 10.0)), ((16, 4.0), -3.0, (16, 1.0, -3.0)), ((16, 0.0), -3.0, (10, 7.0, -3.0)),
        ((6, 0.0), -3.0, (0, 7.0, -3.0)), ((2, 0.0), -3.0, (0, 0.0, 0.0)),
    ] {
        assert_eq!(q_scrolled(&mut eng, &view, &ctx, from, by), want, "{by} from {from:?}");
    }
    // A last row taller than the window goes on until its foot shows, and
    // the empty row after it as far as that leaves some of it.
    let low = hold.ctx(40, 6.0, LineWrap::Window, Hscroll::default());
    assert_eq!(q_scrolled(&mut eng, &view, &low, (28, 0.0), 3.0), (28, 3.0, 3.0));
    assert_eq!(q_scrolled(&mut eng, &view, &low, (28, 0.0), 12.0), (28, 9.0, 9.0));
}
