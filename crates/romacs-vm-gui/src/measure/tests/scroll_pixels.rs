//! Text under a finger moves by the finger's pixels (`romacs-scroll-pixels`).
use super::*;
use std::collections::BTreeMap;

/// Ninety lines, each after a label of its own: headings in a larger face,
/// low rows, lines that wrap, hidden text and tall pictures among plain ones.
const MIXED: &str = r#"(progn
  (setq word-wrap t) (delete-all-overlays) (erase-buffer) (setq buffer-invisibility-spec '(gone))
  (dotimes (i 90)
    (insert (+ ?a (/ i 26)) (+ ?a (% i 26)) " ")
    (pcase (% i 9)
      (0 (insert (propertize "Heading" 'face 'hosted-big)))
      (2 (dotimes (_ 9) (insert "some words to wrap ")))
      (4 (insert "shown" (propertize (make-string 300 ?h) 'invisible 'gone) " again"))
      (3 (dotimes (_ 12) (insert (propertize "low" 'face '(:height 0.3)) "\n")))
      (6 (let ((over (make-overlay (- (point) 3) (point))))
           (overlay-put over 'before-string (propertize "Of its own row\n" 'face 'hosted-big))))
      (5 (insert (propertize (string-join (make-list 12 "gone\n")) 'invisible 'gone) "after"))
      ;; An empty line under a heading, as a commit can start with.
      (8 (when (< i 80)
           (insert "\n")
           (overlay-put (make-overlay (point) (point)) 'before-string (propertize "Over none\n" 'face 'hosted-big))))
      (7 (when (= (% i 2) 1)
           (insert (propertize " " 'display '(image :type svg :width 20 :height 130
                     :data "<svg xmlns='http://www.w3.org/2000/svg' width='20' height='130'/>"))))))
    (insert "\n")))"#;
const PLAIN: &str = r#"(progn (erase-buffer)
  (dotimes (i 90) (insert (+ ?a (/ i 26)) (+ ?a (% i 26)) (if (= (% i 5) 2) (make-string 80 ?w) " plain") "\n")))"#;

/// Where each line's label is.
fn labels(paint: &Paint) -> BTreeMap<String, f32> {
    let mut rows: BTreeMap<i64, (f32, Vec<(f32, char)>)> = BTreeMap::new();
    for &(char, x, y, _, _, role) in &paint.glyphs {
        if role == GlyphRowRole::Text { rows.entry(px::truncate(y * 8.0)).or_insert((y, vec![])).1.push((x, char)); }
    }
    rows.into_values().filter_map(|(y, mut row)| {
        row.sort_by(|a, b| a.0.total_cmp(&b.0));
        let [(_, a), (_, b), (_, ' ' | 'w'), ..] = row[..] else { return None };
        ("abcd".contains(a) && b.is_ascii_lowercase()).then(|| (format!("{a}{b}"), y))
    }).collect()
}

/// Move the text by PIXELS and paint it. The pixels moved, by which each
/// line on screen before and after went; redisplay leaves the place alone.
fn step(h: &mut Hosted, pixels: i64) -> i64 {
    const PLACE: &str = "(list (window-start) (window-vscroll nil t) (window-point))";
    let before = labels(&h.paint());
    let moved = h.eval(&format!("(romacs-scroll-pixels {pixels})")).parse::<i64>().unwrap();
    let place = h.eval(PLACE);
    let after = labels(&h.paint());
    assert_eq!(h.eval(PLACE), place, "redisplay moved the text {pixels} had moved");
    for (label, y) in &before {
        if let Some(now) = after.get(label) { assert_eq!(px::truncate(y - now), moved, "{label} by {pixels}"); }
    }
    let shared = before.keys().filter(|label| after.contains_key(*label)).count();
    assert!(pixels.abs() > 60 || shared > 0, "{before:?} {after:?}");
    moved
}

/// A page goes through a row taller than the window by the window's height
/// less the rows it keeps, and a line of a wheel by a plain row's: by rows,
/// the rest of a tall picture never showed. Both ways, below and above
/// plain rows it shares the window with.
#[test]
fn a_row_taller_than_the_window_shows_page_by_page() {
    let mut h = hosted();
    h.vm.set_display_host(Some(Box::new(crate::fonts::Display::new().unwrap())));
    assert!(h.vm.open_display());
    let [body, line] = ["(window-body-height nil t)", "(default-line-height)"].map(|form| h.eval(form).parse::<i64>().unwrap());
    for before in [0, 2, 30] {
        for context in [0, 2] {
            h.eval(&format!(r#"(progn (setq next-screen-context-lines {context}) (erase-buffer) (dotimes (_ {before}) (insert "before\n"))
                (insert (propertize " " 'display '(image :type svg :width 20 :height {} :data "<svg xmlns='http://www.w3.org/2000/svg' width='20' height='9'/>")) "\n")
                (dotimes (_ 60) (insert "after\n")) (goto-char 1) (set-window-start nil 1) (set-window-vscroll nil 0 t))"#, 7 * body / 2));
            // How far down the text the window is, once painted.
            let place = |h: &mut Hosted, form: &str| {
                h.eval(form);
                let now = "(+ (window-vscroll nil t) (cdr (window-text-pixel-size nil 1 (window-start))))";
                let (asked, _) = (h.eval(now), h.paint());
                assert_eq!(h.eval(now), asked, "redisplay kept the place of {form}");
                asked.parse::<i64>().unwrap()
            };
            let (top, end) = (before * line, before * line + 7 * body / 2);
            let page = body - context * line;
            let mut at = 0;
            while at < end {
                let next = place(&mut h, "(scroll-up)");
                assert!(next > at && next - at <= body, "{before} before, {context} kept: down from {at} to {next}");
                if at >= top && at + body < end { assert_eq!(next - at, page, "{before} before, {context} kept: down from {at}"); }
                at = next;
            }
            while at > 0 {
                let next = place(&mut h, "(scroll-down)");
                assert!(next < at && at - next <= body, "{before} before, {context} kept: up from {at} to {next}");
                if at > top && at < end { assert_eq!(at - next, page.min(at), "{before} before, {context} kept: up from {at}"); }
                at = next;
            }
            h.eval(&format!("(progn (goto-char 1) (forward-line {before}) (set-window-start nil (point)))"));
            assert_eq!([place(&mut h, "(scroll-up 1)"), place(&mut h, "(scroll-up 3)"), place(&mut h, "(scroll-down 2)")], [1, 4, 2].map(|lines| top + lines * line));
            // Several at once, into it from either side and out again.
            let start = (before - 2).max(0) * line;
            h.eval(&format!("(progn (goto-char 1) (forward-line {}) (set-window-start nil (point)) (set-window-vscroll nil 0 t))", (before - 2).max(0)));
            assert_eq!([place(&mut h, "(scroll-up 5)"), place(&mut h, "(scroll-down 5)")], [start + 5 * line, start]);
            h.eval(&format!("(progn (goto-char 1) (forward-line {}) (set-window-start nil (point)) (set-window-vscroll nil 0 t))", before + 3));
            assert_eq!([place(&mut h, "(scroll-down 5)"), place(&mut h, "(scroll-up 5)")], [end - 3 * line, end + 2 * line]);
        }
    }
}

#[test]
fn text_moves_by_the_pixels_asked_for_whatever_its_rows() {
    let mut h = hosted();
    h.vm.set_display_host(Some(Box::new(crate::fonts::Display::new().unwrap())));
    assert!(h.vm.open_display());
    for (text, spacing, margin) in [(PLAIN, "nil", 0), (PLAIN, "5", 3), (MIXED, "nil", 0), (MIXED, "'(3 . 1)", 2)] {
        h.eval(&format!("(progn {text} (setq line-spacing {spacing} scroll-margin {margin}) (goto-char 1) (set-window-start nil 1) (set-window-vscroll nil 0 t))"));
        assert_eq!(step(&mut h, -5), 0, "above the text");
        let (mut down, mut steps) = (0, [1, 7, 25, 40, 3, 58, 900].iter().cycle());
        if margin > 0 {
            for pixels in [90, 7, 25, 40, 3, 58, 170] { down += step(&mut h, pixels); }
        } else {
            while { let &pixels = steps.next().unwrap(); let moved = step(&mut h, pixels); down += moved; moved == pixels } {}
            // Its last line is at the top, as the last a wheel's lines stop at.
            assert_eq!(h.eval("(list (window-start) (window-vscroll nil t))"),
                h.eval("(list (save-excursion (goto-char (point-max)) (forward-line -1) (point)) 0)"), "{text}");
            assert_eq!(step(&mut h, 9), 0, "below the text");
        }
        while down > 0 {
            let &pixels = steps.next().unwrap();
            let moved = step(&mut h, -pixels);
            assert_eq!(moved, -pixels.min(down));
            down += moved;
        }
        assert_eq!(h.eval("(list (window-start) (window-vscroll nil t))"), "(1 0)");
        // The way as one step, past what the window shows.
        assert_eq!(h.eval("(+ (romacs-scroll-pixels 4000) (romacs-scroll-pixels -4000))"), "0");
    }
    // A picture taller than the window is no last row while text follows.
    h.eval(r#"(progn (erase-buffer) (insert (propertize " " 'display '(image :type svg :width 20 :height 1600
        :data "<svg xmlns='http://www.w3.org/2000/svg' width='20' height='1600'/>")) (make-string 90 ?\n)) (set-window-start nil 1))"#);
    for depth in [900, 1350, 1580] {
        assert_eq!(h.eval(&format!("(list (romacs-scroll-pixels {depth}) (romacs-scroll-pixels {}))", -depth)), format!("({depth} {})", -depth));
    }
}

/// How far down its text the window is, painted.
fn depth(h: &mut Hosted) -> i64 {
    h.paint();
    h.eval("(+ (window-vscroll nil t) (cdr (window-text-pixel-size nil 1 (window-start))))").parse().unwrap()
}

const TALL: &str = r#"(propertize " " 'display '(image :type svg :width 20 :height 1600 :data "<svg xmlns='http://www.w3.org/2000/svg' width='20' height='1600'/>"))"#;

/// Where a window is stays a place its text has: a taller one showed blank
/// under a picture that ends the text, and no small step up moved it.
#[test]
fn a_window_starts_at_a_place_its_text_has() {
    let mut h = hosted();
    h.vm.set_display_host(Some(Box::new(crate::fonts::Display::new().unwrap())));
    assert!(h.vm.open_display());
    let body = "(window-body-height nil t)";
    h.eval(&format!(r#"(progn (erase-buffer) (insert "one\ntwo\n" {TALL}) (goto-char 1) (split-window) (set-window-start nil 1) (romacs-scroll-pixels 9000))"#));
    let (low, top) = (h.eval(body).parse::<i64>().unwrap(), 2 * h.eval("(default-line-height)").parse::<i64>().unwrap());
    assert_eq!(depth(&mut h), top + 1600 - low);
    h.eval("(delete-other-windows)");
    let tall = h.eval(body).parse::<i64>().unwrap();
    assert!(tall > low + 50);
    assert_eq!(depth(&mut h), top + 1600 - tall, "its foot stays at the window's");
    // Asked before a redisplay too.
    h.eval("(set-window-vscroll nil 1590 t)");
    assert_eq!(h.eval("(romacs-scroll-pixels -10)"), "-10");
    assert_eq!(depth(&mut h), top + 1600 - tall - 10);
    // Another buffer has a start of its own, and a configuration its place.
    h.eval(r#"(progn (setq places (current-window-configuration) chat (current-buffer)) (switch-to-buffer "*other*") (dotimes (_ 9) (insert "other\n")))"#);
    h.paint();
    assert_eq!(h.eval("(list (window-start) (window-vscroll nil t))"), "(1 0)");
    h.eval("(set-window-configuration places)");
    assert_eq!(depth(&mut h), top + 1600 - tall - 10);
    // Without that buffer the one it shows keeps its own.
    h.eval(r#"(progn (switch-to-buffer "*other*") (forward-line -3) (kill-buffer chat) (set-window-configuration places))"#);
    h.paint();
    assert_eq!(h.eval("(list (buffer-name) (window-start) (window-vscroll nil t))"), "(\"*other*\" 1 0)");
}

/// A finger moves point only off a row that redisplay would not leave it
/// on: rows of other heights than the plain one fill `scroll-margin` with
/// fewer or more of them.
#[test]
fn point_stays_on_its_row_inside_the_margin() {
    let mut h = hosted();
    for height in ["0.4", "1.0", "2.6"] {
        h.eval(&format!(r#"(progn (erase-buffer) (setq scroll-margin 2) (dotimes (i 90) (insert (propertize (format "%d\n" i) 'face '(:height {height})))))"#));
        let [body, line] = ["(window-body-height nil t)", "(default-line-height)"].map(|form| h.eval(form).parse::<i64>().unwrap());
        for row in 0..12 {
            h.eval(&format!("(progn (goto-char 1) (forward-line 20) (set-window-start nil (point)) (set-window-vscroll nil 0 t) (forward-line {row}))"));
            let at = "(let ((box (pos-visible-in-window-p nil nil t))) (list (point) (or (nth 1 box) -1) (line-pixel-height)))";
            let read = |shown: String| shown.trim_matches(['(', ')']).split(' ').map(|n| n.parse::<i64>().unwrap()).collect::<Vec<_>>();
            let before = read(h.eval(at));
            assert_eq!(h.eval("(romacs-scroll-pixels 3)"), "3");
            let after = read(h.eval(at));
            let fits = before[1] - 3 >= 2 * line && before[1] - 3 + before[2] <= body - 2 * line;
            assert_eq!(after[0] == before[0], fits, "{height}, row {row}: {before:?} {after:?}, {body} high");
            let place = "(list (window-start) (window-vscroll nil t) (point))";
            let left = h.eval(place);
            h.paint();
            assert_eq!(h.eval(place), left, "{height}, row {row}: redisplay leaves it");
        }
    }
}
