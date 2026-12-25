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
/// that wide. A click there is on the row beside it. The window's own margins stay as they were set.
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
    // The room at either side of the wide window's second row, then its own
    // margins, which stand next to the fringes.
    let click = |x: &str| format!("(let* ((w (next-window)) (l (- (car (window-edges w t nil t)) (window-pixel-left w))) (r (+ l (window-body-width w t)))
        (y (+ 3 (cdr (posn-x-y (posn-at-point 41 w))))) (at (posn-at-x-y {x} y w t))) (list (posn-area at) (posn-point at)))");
    assert_eq!(h.eval(&format!("(list {} {} {} {})", click("30"), click("(- (window-pixel-width w) 40)"), click("(- l 9)"), click("(+ r 8)"))),
               "((nil 41) (nil 80) (left-margin 41) (right-margin 80))");
}

/// Where a full row's end shows, on the right fringe, is where Lisp finds
/// it again, whichever side of the margins the fringe is and whether a
/// window's own margins or its measure make them.
#[test]
fn the_end_of_a_full_row_is_found_where_it_is_told() {
    let mut h = beside();
    h.eval("(setq truncate-lines t auto-hscroll-mode nil window-resize-pixelwise t)");
    for measure in ["nil", "40"] {
        for margins in ["0 0", "3 5"] {
            for outside in ["nil", "t"] {
                h.eval(&format!("(let ((w (next-window))) (setq romacs-measure {measure}) (set-window-margins w {margins}) (set-window-fringes w 8 8 {outside})
                  (window-resize w (- (+ (* 40 (frame-char-width)) (if romacs-measure 101 0)) (window-body-width w t) (window-measure-room w)) t t t)
                  (erase-buffer) (insert (make-string (window-body-width w) ?a) \"\nb\") (set-window-point w (1+ (window-body-width w))))"));
                shown(&mut h);
                let found = h.eval("(let* ((w (next-window)) (told (posn-at-point (1+ (window-body-width w)) w)) (xy (posn-x-y told)) (at (posn-at-x-y (car xy) (cdr xy) w t)))
                  (list (posn-area told) (posn-area at) (equal (posn-x-y at) xy)))");
                assert_eq!(found, "(right-fringe right-fringe t)", "measure {measure}, margins {margins}, fringes outside {outside}");
            }
        }
    }
}

/// Line numbers follow the text's pixels: a window that grows around its
/// measure keeps them.
#[test]
fn line_numbers_stay_as_a_measured_window_grows() {
    let mut h = beside();
    h.eval("(progn (modify-frame-parameters nil '((left-fringe . 4) (right-fringe . 4) (right-divider-width . 0))) (setq window-resize-pixelwise t window-min-width 2 romacs-measure 10 display-line-numbers t display-line-numbers-width 4) (window-resize nil (- 190 (window-pixel-width)) t t t))");
    let mut widths = vec![];
    for _ in 0..12 {
        shown(&mut h);
        widths.push(h.eval("(list (window-body-width nil t) (line-number-display-width))"));
        h.eval("(window-resize nil 1 t t t)");
    }
    widths.dedup();
    assert_eq!(widths.len(), 1, "{widths:?}");
    assert!(!widths[0].ends_with(" 0)"), "{widths:?}");
}

/// What divides and resizes windows counts the room a measure leaves:
/// fitting settles at once, a click splits where it is, a width asked for
/// is the width given, sizes swap, and a preserved width is the window's.
#[test]
fn windows_are_resized_by_their_own_width_not_their_measure() {
    let mut h = beside();
    h.eval("(progn (setq window-resize-pixelwise t fit-window-to-buffer-horizontally t) (erase-buffer) (insert \"a few words\") (window-resize nil 200 t t t) (setq romacs-measure 30))");
    let fit = h.eval("(mapcar (lambda (_) (fit-window-to-buffer) (window-pixel-width)) '(1 2 3))");
    let plain = h.eval("(progn (setq romacs-measure nil) (mapcar (lambda (_) (fit-window-to-buffer) (window-pixel-width)) '(1 2 3)))");
    assert_eq!(fit, plain);
    // A click splits a window at its column, measured or not.
    let split = |measure: &str| format!("(progn (delete-other-windows) (setq romacs-measure {measure}) (redisplay t)
        (let* ((x (* 90 (frame-char-width))) (at (posn-at-x-y x 5 nil t))) (mouse-split-window-horizontally (list 'mouse-1 at 1 at)) (window-total-width)))");
    h.eval("(delete-other-windows)");
    let columns = [split("nil"), split("40")].map(|form| h.eval(&form).parse::<i64>().unwrap());
    assert!((columns[0] - 90).abs() <= 1 && (columns[1] - 90).abs() <= 1, "{columns:?}");
    // The bindings' own columns: a mode line's and a divider's are the
    // window's, measured or not, the text's start where it does.
    h.eval("(modify-frame-parameters nil '((bottom-divider-width . 6)))");
    let bound = |area: &str, measure: &str| format!("(progn (delete-other-windows) (setq romacs-measure {measure}) (split-window-below) (redisplay t)
        (let* ((edges (window-pixel-edges)) (y (cl-loop for y downfrom (1- (nth 3 edges)) to (nth 1 edges) if (eq (posn-area (posn-at-x-y 500 y nil t)) '{area}) return y))
               (at (posn-at-x-y (* 50 (frame-char-width)) y nil t)))
          (funcall (key-binding [{area} C-mouse-2] nil nil at) (list 'C-mouse-2 at 1 at))
          (window-total-width)))");
    for area in ["mode-line", "bottom-divider"] {
        let columns = ["nil", "40"].map(|measure| h.eval(&bound(area, measure)));
        assert_eq!(columns[0], columns[1], "{area}");
    }
    h.eval("(progn (delete-other-windows) (modify-frame-parameters nil '((bottom-divider-width . 0))) (setq romacs-measure 40) (split-window-right 90))");
    assert_eq!(h.eval("(let ((split-width-threshold 60)) (list (window-width) (window-splittable-p (selected-window) t)))"), "(40 t)");
    // `body-columns', a swap and a preserved width, 40 columns read of each.
    h.eval("(progn (window-resize nil (- 700 (window-pixel-width)) t t t) (window-preserve-size nil t t))");
    assert_eq!(h.eval("(list (window-size-fixed-p nil t) (progn (window-resize nil 40 t t t) (window-size-fixed-p nil t)) (window-width))"), "(t nil 40)");
    assert_eq!(h.eval("(let* ((a (selected-window)) (b (next-window)) (size (lambda (w) (- (window-pixel-width w) (window-right-divider-width w)))) (old (list (funcall size a) (funcall size b))))
        (window-swap-states a b t) (list (/= (car old) (cadr old)) (equal (list (funcall size b) (funcall size a)) old)))"), "(t t)");
    assert_eq!(h.eval("(let ((w (display-buffer-in-direction (current-buffer) '((direction . right) (window-width . (body-columns . 50)))))) (list (window-width w) (/ (+ (window-body-width w t) (window-measure-room w)) (frame-char-width))))"), "(40 50)");
}

/// Asked how much room its text wants, a measured window answers for the
/// measure it will show it in: longer lines take more rows, not columns.
#[test]
fn a_measured_text_is_fitted_in_its_measure() {
    let mut h = beside();
    h.eval("(progn (setq window-resize-pixelwise t fit-window-to-buffer-horizontally t romacs-measure 40) (erase-buffer) (insert (make-string 90 ?x)))");
    let cell = |columns: &str, lines: usize| format!("(equal (window-text-pixel-size nil nil nil {columns}) (cons (* 40 (frame-char-width)) (* {lines} (frame-char-height))))");
    assert_eq!(h.eval(&cell("nil", 3)), "t");
    assert_eq!(h.eval(&cell("(* 100 (frame-char-width))", 3)), "t");
    assert_eq!(h.eval("(progn (window-resize nil 100 t t t) (fit-window-to-buffer) (list (window-body-width) (window-measure-room)))"), "(40 0)");
    // Another buffer's text is measured as that buffer is shown.
    assert_eq!(h.eval("(with-temp-buffer (insert (make-string 45 ?x)) (window-resize nil 200 t t t)
        (mapcar (lambda (limit) (/ (car (buffer-text-pixel-size nil nil limit)) (frame-char-width))) '(nil t)))"), "(45 45)");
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
