use super::{LayoutEngine, LineWrap, face, frame};

#[test]
fn clipped_reordered_rows_publish_the_painted_logical_ranges() {
    let mut engine = LayoutEngine::cells(10, 10);
    for (text, width, point, spans) in [
        ("aאבגדהz", 30, 0, vec![0..1, 7..11]),
        ("אבגדהוזח", 40, 2, std::iter::once(0..8).collect()),
    ] {
        let mut window = crate::metrics_snapshot(&face("Liberation Sans", 16.0));
        window.width = width;
        window.height = 60;
        window.chrome.left_fringe = 8;
        window.chrome.right_fringe = 8;
        window.wrap = LineWrap::Truncate;
        window.text.utf8 = text.to_string();
        window.point_byte = point;
        let input = frame(vec![window]);
        let ends = engine.lay_out(&input, &romacs_layout_input::OneColumn).unwrap();
        assert_eq!(ends[0].visual_spans, spans);
    }
}
