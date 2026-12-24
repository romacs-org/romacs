//! Where a window's text stands beside its margins, fringes and divider:
//! what is painted, what Lisp is told and where a click lands are one
//! answer (`romacs_core::window_geometry::Sides`).
use super::*;

/// Two windows side by side on a window system, `hosted`'s left one selected.
fn beside() -> Hosted {
    let mut h = hosted_with(Some((1213, 800)));
    h.vm.set_display_host(Some(Box::new(crate::fonts::Display::new().unwrap())));
    assert!(h.vm.open_display());
    h.eval(r#"(progn (modify-frame-parameters nil '((left-fringe . 8) (right-fringe . 8) (right-divider-width . 5)))
      (erase-buffer) (dotimes (_ 9) (insert "some words to click on, long enough to wrap in any window here, whatever stands beside it\n"))
      (set-window-buffer (next-window) (current-buffer)))"#);
    h
}

/// Each window's text as `(LEFT WIDTH)`, from the frame's own edges.
fn shown(h: &mut Hosted) -> Vec<(u32, u32)> {
    let (width, height) = (h.width, h.height);
    h.vm.frame_snapshot(width, height).unwrap().windows.iter().take(2).map(|w| (w.x, w.snapshot.width)).collect()
}

/// What a click lands on at the pixels either side of each edge of each
/// window's text: its part, or how far its x is from the text's own, 0.
const EDGES: &str = "(mapcar (lambda (w) (let* ((l (- (car (window-edges w t nil t)) (window-pixel-left w))) (r (+ l (window-body-width w t))))
    (mapcar (lambda (x) (let ((p (posn-at-x-y x 30 w t))) (or (posn-area p) (- x l (car (posn-x-y p)))))) (list (1- l) l (1- r) r))))
  (list (selected-window) (next-window)))";

/// What `EDGES` says where the fringes stand next to the text.
const INSIDE: &str = "((left-fringe 0 0 right-fringe) (left-fringe 0 0 right-fringe))";

/// H's two windows paint their text where Lisp says it is, and clicks land
/// at EDGES beside it.
fn agree(h: &mut Hosted, edges: &str, context: &str) {
    let told = h.eval("(mapcar (lambda (w) (list (car (window-edges w t nil t)) (window-body-width w t))) (list (selected-window) (next-window)))");
    let painted: Vec<String> = shown(h).iter().map(|(x, width)| format!("({x} {width})")).collect();
    assert_eq!(told, format!("({})", painted.join(" ")), "{context}");
    assert_eq!(h.eval(EDGES), edges, "{context}");
}

#[test]
fn paint_lisp_and_clicks_agree_on_where_the_text_stands() {
    let mut h = beside();
    let (inside, outside) = (INSIDE, "((left-margin 0 0 right-margin) (left-margin 0 0 right-margin))");
    for (sides, edges) in [
        ("(set-window-margins w 0 0)", inside),
        ("(set-window-margins w 3 5)", inside),
        ("(set-window-fringes w 20 3 nil)", inside),
        ("(set-window-fringes w 20 3 t)", outside),
        ("(set-window-fringes w 0 0 t)", outside),
    ] {
        h.eval(&format!("(dolist (w (list (selected-window) (next-window))) {sides})"));
        agree(&mut h, edges, sides);
    }
}

/// Dragging the divider a pixel at a time past where a page's measure fits
/// each window: its text keeps the measure's pixels, only its place moves,
/// and lines wrap, `:align-to` lands and point goes down as in a window
/// that wide. The window's own margins stay as they were set.
#[test]
fn a_measured_page_keeps_its_lines_as_its_window_is_dragged() {
    let mut h = beside();
    h.eval(r#"(progn (setq window-resize-pixelwise t romacs-measure 40 truncate-partial-width-windows nil truncate-lines nil word-wrap nil line-move-visual t)
      (erase-buffer) (insert (make-string 90 ?a) "\nb" (propertize " " 'display '(space :align-to 10)) "C"
                             (propertize " " 'display '(space :align-to (- right 2))) "D\n")
      (set-window-margins (next-window) 2 1))"#);
    let column: i64 = h.eval("(frame-char-width)").parse().unwrap();
    // The left window from a pixel narrower than its sides and the measure need.
    let from = format!("(window-resize nil (- (+ (* 40 {column}) 16 5 -1) (window-pixel-width)) t t t)");
    let mut widths = vec![];
    for step in 0..4 {
        h.eval(if step == 0 { &from } else { "(window-resize nil 1 t t t)" });
        agree(&mut h, INSIDE, &format!("step {step}"));
        let both = h.eval("(mapcar (lambda (w) (list (window-body-width w t) (window-width w) (- (car (window-edges w t nil t)) (window-pixel-left w)) (window-margins w))) (list (selected-window) (next-window)))");
        widths.push(both.split_once(") (").map(|(left, _)| left.trim_start_matches('(').to_owned()).unwrap());
        assert!(both.contains(&format!("({} 40 ", 40 * column)), "the wide window reads in 40 columns: {both}");
        assert!(both.ends_with("(2 . 1)))"), "its own margins stand: {both}");
    }
    let m = 40 * column;
    assert_eq!(widths, [format!("{} 39 8 (nil)", m - 1), format!("{m} 40 8 (nil)"), format!("{m} 40 8 (nil)"), format!("{m} 40 9 (nil)")]);
    let left = shown(&mut h)[0].0;
    let paint = h.paint();
    let at = |c: char| px::truncate(paint.glyphs.iter().find(|g| g.0 == c && g.5 == GlyphRowRole::Text).unwrap().1) - i64::from(left);
    assert_eq!((at('C'), at('D')), (10 * column, 38 * column));
    assert_eq!(h.eval("(progn (goto-char 6) (setq last-command nil) (list (romacs--line-move 1 nil) (point) (progn (setq last-command 'next-line) (romacs--line-move 1 nil)) (point)))"), "(t 46 t 86)");
    // Clicks in the room at either side of the wide window's second row.
    let click = |x: &str| format!("(let* ((w (next-window)) (y (+ 3 (cdr (posn-x-y (posn-at-point 41 w))))) (at (posn-at-x-y {x} y w t)) (event (list 'mouse-1 at 1)))
        (save-selected-window (funcall (key-binding (vector (posn-area at) 'mouse-1)) event) (list (posn-area at) (eq (selected-window) w) (window-point w))))");
    assert_eq!(h.eval(&format!("(list {} {})", click("30"), click("(- (window-pixel-width w) 40)"))), "((left-margin t 41) (right-margin t 80))");
}

/// The mini-window grows for the rows its text takes between its margins.
#[test]
fn the_mini_window_counts_rows_between_its_margins() {
    let mut h = beside();
    h.eval("(progn (setq resize-mini-windows t) (with-current-buffer (window-buffer (minibuffer-window)) (erase-buffer) (insert (make-string 100 ?x))))");
    let mut lines = |margin: u32| {
        h.eval(&format!("(progn (set-window-margins (minibuffer-window) {margin} {margin}) (redisplay t))"));
        shown(&mut h);
        h.eval("(/ (window-pixel-height (minibuffer-window)) (frame-char-height))")
    };
    assert_eq!([lines(0), lines(20), lines(0)], ["1", "2", "1"]);
}
