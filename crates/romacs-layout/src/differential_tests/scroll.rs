//! A pixel scroll can drop a short glyph before the row leaves the window.
use super::{Rng, both, face, frame, placed_rows, tree};
use romacs_display_protocol::call_count;
use romacs_layout_input::{FaceHandle, FaceRun, InlineImage, LineWrap, Stretch, StretchWidth, WindowSnapshot};
use std::rc::Rc;
use std::sync::Arc;

fn window(text: &str) -> WindowSnapshot {
    let mut window = crate::metrics_snapshot(&face("Liberation Mono", 20.0));
    window.width = 300;
    window.height = 120;
    window.text.utf8 = text.into();
    window
}

#[test]
fn typing_in_two_panes_looks_up_each_painted_row_once() {
    let mut engine = crate::test_fonts::engine();
    let mut first = window("one\ntwo");
    let mut second = window("three\nfour");
    second.id = 2;
    for step in 1..=4 {
        first.text.utf8.push('x');
        first.point_byte = first.text.utf8.len();
        let snapshot = Rc::new(frame(vec![first.clone(), second.clone()]));
        let before = call_count::of("layout.row-lookups");
        let (painted, _) = engine.layout_frame(&snapshot, step, None).unwrap();
        assert_eq!(placed_rows(&painted).len(), 4);
        assert_eq!(call_count::of("layout.row-lookups") - before, 4);
    }
}

#[test]
fn scrolling_both_panes_keeps_rows_while_all_glyphs_survive() {
    let mut engine = crate::test_fonts::engine();
    let mut first = window("one\ntwo");
    let mut second = window("three\nfour");
    second.id = 2;
    let mut paint = |scroll| {
        first.vscroll_px = scroll;
        second.vscroll_px = scroll;
        let snapshot = Rc::new(frame(vec![first.clone(), second.clone()]));
        let (painted, _) = engine.layout_frame(&snapshot, u64::from(scroll) + 1, None).unwrap();
        placed_rows(&painted)
    };
    let original = paint(0);
    assert_eq!(original.len(), 4);
    for scroll in 1..=15 {
        let before = call_count::of("layout.row-lookups");
        let moved = paint(scroll);
        assert_eq!(moved.len(), original.len());
        assert!(original.iter().zip(&moved).all(|(a, b)| Arc::ptr_eq(a, b)), "scroll {scroll}");
        assert_eq!(call_count::of("layout.row-lookups") - before, 4, "scroll {scroll}");
    }
}

#[test]
fn clipping_each_pixel_agrees_with_whole_for_marks_images_and_connectors() {
    let mut engine = crate::test_fonts::engine();
    assert!(engine.store.check);
    let mut wrapped = window("XXXXXXXXXXXX\ntail");
    wrapped.width = 96;
    wrapped.wrap = LineWrap::Window;
    wrapped.faces.push(face("Liberation Mono", 36.0));
    wrapped.text.face_runs.push(FaceRun { bytes: 0..12, face: FaceHandle(1) });
    let mut mixed = window("  Xy\ntail");
    mixed.faces.push(face("Liberation Mono", 36.0));
    mixed.text.face_runs.push(FaceRun { bytes: 2..3, face: FaceHandle(1) });
    mixed.stretches.push(Stretch {
        byte: 0, width: StretchWidth::Width { width: 24, zero_ok: false }, tree: Some(tree(&mut Rng(11))), rule: None,
    });
    mixed.images.push(InlineImage {
        byte: 1, image: 7, surface: 0, presentation: romacs_display_protocol::SurfacePresentation::default(),
        width: 12, ascent: 7, descent: 2, body_x: 0, body_y: 0, source: (0, 0, 12, 9), full: (12, 9), relief: 0, relief_background: None,
    });
    mixed.point_byte = 1;
    let mut truncated = mixed.clone();
    truncated.wrap = LineWrap::Truncate;
    truncated.width = 40;
    let mut rtl = window("אבxג\ntail");
    rtl.faces.push(face("Liberation Mono", 9.0));
    rtl.text.face_runs.push(FaceRun { bytes: 4..5, face: FaceHandle(1) });
    rtl.point_byte = 4;
    for mut pane in [wrapped, mixed, truncated, rtl] {
        for scroll in 0..=80 {
            pane.vscroll_px = scroll;
            both(&mut engine, &frame(vec![pane.clone()]), u64::from(scroll) + 1);
        }
    }
}
