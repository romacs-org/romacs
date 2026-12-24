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

#[test]
fn paint_lisp_and_clicks_agree_on_where_the_text_stands() {
    let mut h = beside();
    let (inside, outside) = ("((left-fringe 0 0 right-fringe) (left-fringe 0 0 right-fringe))", "((left-margin 0 0 right-margin) (left-margin 0 0 right-margin))");
    for (sides, edges) in [
        ("(set-window-margins w 0 0)", inside),
        ("(set-window-margins w 3 5)", inside),
        ("(set-window-fringes w 20 3 nil)", inside),
        ("(set-window-fringes w 20 3 t)", outside),
        ("(set-window-fringes w 0 0 t)", outside),
    ] {
        h.eval(&format!("(dolist (w (list (selected-window) (next-window))) {sides})"));
        let told = h.eval("(mapcar (lambda (w) (list (car (window-edges w t nil t)) (window-body-width w t))) (list (selected-window) (next-window)))");
        let painted: Vec<String> = shown(&mut h).iter().map(|(x, width)| format!("({x} {width})")).collect();
        assert_eq!(told, format!("({})", painted.join(" ")), "{sides}");
        assert_eq!(h.eval(EDGES), edges, "{sides}");
    }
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
