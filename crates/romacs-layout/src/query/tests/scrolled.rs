//! A place some pixels from a window's top: `Query::Scrolled`.
use super::*;
use romacs_layout_input::Scrolled;

fn q_scrolled(eng: &mut LayoutEngine, view: &dyn TextView, ctx: &WindowCtx<'_>, start: usize, y: f32) -> (usize, f32, f32) {
    match eng.query(view, ctx, &OneColumn, Query::Scrolled { start, y }).unwrap() {
        Reply::Scrolled(Scrolled { start, y, short }) => (start, y, short),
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
    for (start, y, want) in [
        // Down, through a line's own rows and into the next line's.
        (0, 0.0, (0, 0.0, 0.0)), (0, 9.0, (0, 9.0, 0.0)), (0, 10.0, (4, 0.0, 0.0)), (4, 13.0, (8, 3.0, 0.0)), (8, 14.0, (10, 4.0, 0.0)),
        // The last row with text stops at the top, not the empty one after it.
        (0, 80.0, (28, 0.0, 0.0)), (0, 83.0, (28, 0.0, 3.0)), (28, 7.0, (28, 0.0, 7.0)),
        // Up, by whole rows and parts of them.
        (14, -3.0, (10, 7.0, 0.0)), (14, -10.0, (10, 0.0, 0.0)), (10, -1.0, (8, 9.0, 0.0)), (10, -25.0, (0, 5.0, 0.0)),
        // The text's top, exactly and past it.
        (10, -30.0, (0, 0.0, 0.0)), (10, -34.0, (0, 0.0, 4.0)), (0, -7.0, (0, 0.0, 7.0)),
    ] {
        assert_eq!(q_scrolled(&mut eng, &view, &ctx, start, y), want, "{y} from {start}");
    }
    // A last row taller than the window goes on until its foot shows.
    let low = hold.ctx(40, 6.0, LineWrap::Window, Hscroll::default());
    assert_eq!(q_scrolled(&mut eng, &view, &low, 28, 3.0), (28, 3.0, 0.0));
    assert_eq!(q_scrolled(&mut eng, &view, &low, 28, 9.0), (28, 4.0, 5.0));
}
