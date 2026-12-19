//! Click a real glyph through the public posn API. The painted block can
//! belong to the previous grapheme while both posn queries stay canonical.
use super::{Hosted, hosted};
use romacs_display_protocol::Color;

fn click(h: &mut Hosted, pos: usize, right: bool) -> String {
    let edge = if right { "(- width 2)" } else { "1" };
    h.eval(&format!(r"(let* ((p (posn-at-point {pos}))
              (width (car (nth 9 p))) (xy (nth 2 p))
              (hit (posn-at-x-y (+ (car xy) {edge}) (+ (cdr xy) 2) (selected-window))))
        (goto-char (nth 5 hit))
        (romacs--mouse-caret hit)
        (list (nth 5 hit) (point) (nth 5 (posn-at-point (point)))))"))
}

/// The actual glyph bytes selected for inversion, in window order.
fn blocks(h: &mut Hosted) -> Vec<Option<u32>> {
    let snapshot = std::rc::Rc::new(h.vm.frame_snapshot(h.width, h.height).unwrap());
    let id = h.vm.selected_window_id().unwrap();
    let (frame, ends) = h.engine.borrow_mut().layout_frame(&snapshot, 1, Some((id, Color::WHITE))).unwrap();
    h.vm.display_apply_layout(&ends).unwrap();
    let text = &snapshot.windows.iter().find(|w| w.snapshot.id == id).unwrap().snapshot.text.utf8;
    snapshot.windows.iter().filter(|w| &w.snapshot.text.utf8 == text).map(|w| {
        let cursor = frame.window_cursors.iter().find(|c| c.window_id.get() == w.snapshot.id.cast_signed()).unwrap();
        cursor.char_cell.and_then(|c| c.byte)
    }).collect()
}

#[test]
fn click_and_arrow_use_the_painted_side_of_a_split() {
    let mut h = hosted();
    h.eval(r#"(progn (setq mode-line-format '("%b")) (erase-buffer)
            (insert "aאבz") (goto-char 1) (set-window-start nil 1))"#);
    h.paint();
    assert_eq!(click(&mut h, 1, false), "(1 1 1)");
    assert_eq!(click(&mut h, 1, true), "(1 2 2)");
    assert_eq!(blocks(&mut h), [Some(0)]);
    assert_eq!(h.eval("(move-point-visually 1)"), "3");
    assert_eq!(blocks(&mut h), [Some(3)]);
    assert_eq!(click(&mut h, 3, false), "(3 4 4)");
    assert_eq!(blocks(&mut h), [Some(3)]);
    assert_eq!(click(&mut h, 4, false), "(4 4 4)");
    assert_eq!(blocks(&mut h), [Some(5)]);
    assert_eq!(click(&mut h, 2, false), "(2 2 2)");
    assert_eq!(click(&mut h, 2, true), "(2 2 2)");
}

#[test]
fn affinity_survives_gc_and_is_local_to_the_window() {
    let mut h = hosted();
    h.eval(r#"(progn (setq mode-line-format '("%b")) (erase-buffer)
        (insert "aابz") (goto-char 2) (set-window-start nil 1)
        (let ((half (/ (window-pixel-width) 2)))
          (set-window-new-pixel nil (- (window-pixel-width) half))
          (setq other (split-window-internal nil half t 0.5)))
        (set-window-point other 2))"#);
    h.paint();
    assert_eq!(click(&mut h, 1, true), "(1 2 2)");
    h.vm.collect_garbage();
    assert_eq!(blocks(&mut h), [Some(0), Some(1)]);
    let (line, column) = h.vm.canonical_cell();
    h.width += column * 12;
    h.vm.set_frame_geometry(h.width, h.height, line, column).unwrap();
    assert_eq!(h.eval("(list (point) (window-point other))"), "(2 2)");
    assert_eq!(blocks(&mut h), [Some(0), Some(1)]);
    h.eval("(progn (save-excursion (goto-char 1) (insert \"x\")) (set-window-start nil 1) (set-window-start other 1))");
    assert_eq!(h.eval("(point)"), "3");
    assert_eq!(blocks(&mut h), [Some(1), Some(2)]);
}

#[test]
fn split_clicks_paint_opposite_edges_of_the_same_bar_cell() {
    let mut h = hosted();
    h.eval(r#"(progn (setq cursor-type 'bar) (insert "aאב") (goto-char 1) (set-window-start nil 1))"#);
    h.paint();
    assert_eq!(click(&mut h, 1, false), "(1 1 1)");
    let leading = h.paint().cursor.unwrap();
    assert_eq!(click(&mut h, 1, true), "(1 2 2)");
    let trailing = h.paint().cursor.unwrap();
    assert!(trailing.0 > leading.0, "{leading:?} {trailing:?}");
    assert_eq!(click(&mut h, 3, true), "(3 3 3)");
    let right = h.paint().cursor.unwrap();
    assert_eq!(click(&mut h, 3, false), "(3 4 4)");
    let left = h.paint().cursor.unwrap();
    assert!(left.0 < right.0, "{left:?} {right:?}");
}
