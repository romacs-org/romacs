use super::{face, frame};

#[test]
fn interrupted_bidi_frame_retries_with_the_original_glyphs_and_ends() {
    use romacs_layout_input::cancel::{STOPPED, with_probe};
    use std::{cell::Cell, rc::Rc};

    let mut window = crate::metrics_snapshot(&face("Liberation Sans", 16.0));
    window.width = 400;
    window.height = 120;
    window.text.utf8 = "שלום سَلَام 12 ".repeat(64);
    let input = Rc::new(frame(vec![window]));
    let mut engine = crate::test_fonts::engine();
    let polls = Cell::new(0);
    let interrupted = with_probe(move || {
        polls.set(polls.get() + 1);
        polls.get() == 12
    }, || engine.layout_frame(&input, 1, None));
    assert_eq!(interrupted.unwrap_err(), STOPPED);
    assert!(engine.last.is_none());
    let (again, ends) = engine.layout_frame(&input, 2, None).unwrap();
    let (fresh, expected) = crate::test_fonts::engine().layout_frame(&input, 2, None).unwrap();
    assert_eq!(ends, expected);
    assert!(again.glyphs().eq(fresh.glyphs()));
}
