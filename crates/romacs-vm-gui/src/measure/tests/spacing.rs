//! `line-spacing`: rows stand apart by it, and what Lisp is told, where a
//! click lands and how far a command moves follow the rows as painted.
use super::*;

/// A frame of 20 lines on a window system, which alone has line spacing,
/// without fringes: x counts from the window's edge as it is painted.
fn windowed() -> Hosted {
    let mut h = hosted();
    h.vm.set_display_host(Some(Box::new(crate::fonts::Display::new().unwrap())));
    assert!(h.vm.open_display());
    h.eval("(modify-frame-parameters nil '((left-fringe . 0) (right-fringe . 0)))");
    h
}

fn heights(paint: &Paint) -> Vec<i64> { paint.rows.iter().map(|row| px::truncate(row.height)).collect() }

#[test]
fn spaced_rows_answer_as_they_are_painted() {
    let mut h = windowed();
    for spacing in ["3", "0.5", "nil"] {
        h.eval(&format!("(setq line-spacing {spacing})"));
        for insert in [
            r#"(insert "short\n\nwrapped " (make-string 70 ?w) "\nend")"#,
            r#"(insert "a\tb " (propertize "BIG" 'face 'hosted-big) " and small\nnext")"#,
        ] { agree(&mut h, insert); }
    }
}

/// After FORM each row is ABOVE and BELOW taller than its text, Lisp is told
/// so, and the cursor is as tall as the text.
fn check_room(h: &mut Hosted, form: &str, above: i64, below: i64) {
    h.eval(form);
    let paint = h.paint();
    let text = h.eval("(default-font-height)").parse::<i64>().unwrap();
    let row = text + above + below;
    assert_eq!(heights(&paint)[..3], [row; 3], "{form}");
    for told in ["(default-line-height)", "(window-default-line-height)"] {
        assert_eq!(h.eval(told), row.to_string(), "{form}: {told}");
    }
    let (_, y, _, height) = paint.cursor.unwrap();
    assert_eq!((px::truncate(y - paint.rows[1].y), px::truncate(height)), (above, text), "{form}");
}

/// The odd pixel is above the text. Setting the variable or the frame's
/// parameter alone moves the rows, on text that stays as it is.
#[test]
fn a_row_grows_by_its_spacing_and_its_cursor_does_not() {
    let mut h = windowed();
    let line = i64::from(h.vm.canonical_cell().0);
    h.eval(r#"(progn (erase-buffer) (insert "one\ntwo\nthree") (goto-char 5) (set-window-start nil 1))"#);
    for (form, above, below) in [
        ("(setq line-spacing 3)", 2, 1),
        ("(setq line-spacing '(1 . 4))", 1, 4),
        ("(setq line-spacing nil)", 0, 0),
        ("(modify-frame-parameters nil '((line-spacing . 4)))", 2, 2),
        ("(modify-frame-parameters nil '((line-spacing . 7)))", 4, 3),
        ("(modify-frame-parameters nil '((line-spacing . nil)))", 0, 0),
        ("(progn (modify-frame-parameters nil '((line-spacing . 4))) (setq line-spacing 0))", 0, 0),
        ("(modify-frame-parameters nil '((line-spacing . nil)))", 0, 0),
        ("(setq line-spacing 1.0)", line - line / 2, line / 2),
        // Each part is made pixels by itself.
        ("(setq line-spacing '(2 . 0.5))", 2, line / 2),
        // More than two lines of room is two lines of it.
        ("(setq line-spacing 70000)", line, line),
    ] { check_room(&mut h, form, above, below); }
    // A fraction is of the row a zoom made.
    h.eval("(setq-local line-spacing nil face-remapping-alist '((default (:height 2.0) default)))");
    let text = heights(&h.paint())[0];
    assert!(text > line, "{text} > {line}");
    h.eval("(setq line-spacing 1.0)");
    assert_eq!(heights(&h.paint())[..3], [2 * text; 3]);
}

/// What Lisp is told of a zoomed buffer's font is what is painted, in the
/// buffer alone that is zoomed: text sized by it, as a table fitted to
/// `window-max-chars-per-line`, had the columns of the text unzoomed.
#[test]
fn a_zoomed_buffer_says_the_font_it_is_painted_in() {
    let mut h = windowed();
    h.eval(r#"(progn (erase-buffer) (insert "mmmmmmmmmmm\nm") (goto-char 11) (set-window-start nil 1))"#);
    let frame_font = h.eval("(frame-parameter nil 'font)");
    let mut columns = Vec::new();
    for zoom in ["1.0", "1.44", "2.0", "0.7"] {
        h.eval(&format!("(setq-local line-spacing 0.3 face-remapping-alist '((default (:height {zoom}) default)))"));
        let paint = h.paint();
        let (x, _, _, height) = paint.cursor.unwrap();
        let (width, height) = (px::truncate(x / 10.0), px::truncate(height));
        for (told, painted) in [
            ("(list (default-font-width) (window-font-width))", format!("({width} {width})")),
            ("(list (default-font-height) (window-default-font-height) (window-font-height))", format!("({height} {height} {height})")),
        ] { assert_eq!(h.eval(told), painted, "{zoom}: {told}"); }
        columns.push(h.eval("(window-max-chars-per-line)").parse::<i64>().unwrap());
        assert_eq!(h.eval("(with-temp-buffer (face-font 'default))"), frame_font, "{zoom}");
        assert_eq!(h.eval("(frame-parameter nil 'font)"), frame_font, "{zoom}");
    }
    assert!(columns[0] > columns[1] && columns[1] > columns[2] && columns[3] > columns[0], "{columns:?}");
}

/// A display of more than one frame.
struct Frames;
impl romacs_vm::HostInput for Frames {
    fn top_level_frames(&mut self) -> bool { true }
    fn input_pending(&mut self) -> bool { false }
    fn redisplay(&mut self, _: romacs_vm::HostFrame) -> Result<Vec<romacs_vm::WindowEnd>, String> { Ok(vec![]) }
    fn next_event(&mut self, _: Option<std::time::Duration>) -> Result<romacs_vm::HostEvent, String> { Err("no keys".into()) }
}

/// The font of a face in a frame named is that frame's, not the selected one's.
#[test]
fn a_face_s_font_is_the_frame_s_asked_about() {
    let mut h = windowed();
    h.vm.set_host_input(Some(Box::new(Frames)));
    h.eval("(progn (setq other (romacs--create-frame nil)) (set-face-attribute 'default other :height 220))");
    let there = h.eval("(face-font 'default other)");
    assert_ne!(there, h.eval("(face-font 'default)"));
    assert_eq!(there, h.eval("(with-selected-frame other (face-font 'default))"));
}

/// Line numbers take pixels, not columns of a zoomed text: the columns told
/// are those painted beside them, and a search keeps the window where it
/// was while its match is in one of them.
#[test]
fn a_zoomed_line_has_the_columns_beside_its_number() {
    let mut h = windowed();
    h.eval("(progn (require 'isearch) (erase-buffer) (insert (make-string 60 ?m)) (goto-char 1)
        (setq truncate-lines t display-line-numbers t isearch-start-hscroll 0 isearch-other-end nil
              isearch-lazy-highlight nil isearch-message-function #'ignore))");
    for zoom in ["1.44", "2.0"] {
        h.eval(&format!("(progn (setq-local face-remapping-alist '((default (:height {zoom}) default))) (goto-char 1) (set-window-hscroll nil 0))"));
        let paint = h.paint();
        let (left, _, width, _) = paint.cursor.unwrap();
        // The last column is the truncation mark's.
        let columns = px::truncate((px::of(paint.window_width) - left) / width) - 1;
        assert_eq!(h.eval("(window-max-chars-per-line)"), columns.to_string(), "{zoom}");
        for (point, hscroll) in [(columns, "0"), (columns + 1, "20")] {
            assert_eq!(h.eval(&format!("(progn (goto-char {point}) (set-window-hscroll nil 20) (isearch-update) (window-hscroll))")), hscroll, "{zoom}: {point}");
        }
    }
}

/// Threads' rows in a zoomed list: the subject begins at its column of the
/// zoomed text and is cut before the tag or, without one, in the window.
#[test]
fn a_mail_row_fits_its_zoomed_list() {
    let mut h = windowed();
    h.eval("(require 'romacs-mail-search)");
    for zoom in ["1.0", "1.44"] {
        h.eval(&format!("(let ((list (get-buffer-create \"mails\")))
            (delete-other-windows) (set-window-buffer nil list) (set-buffer list) (romacs-list-mode)
            (setq-local face-remapping-alist '((default (:height {zoom}) default)) romacs-list-rows-columns romacs-mail-search--columns)
            (let ((page (with-temp-buffer (romacs-mail-search--format-page
                          (list :rows (mapcar (lambda (tag) (list tag 1764900300 (make-string 90 ?m) \"Bo\" 1 0 tag 0 tag)) '(\"work\" \"\"))) #'ignore list))))
              (romacs-list-rows-show (romacs-rows-sequence (plist-get page :rows) :id 0))))"));
        let paint = h.paint();
        let place = |ch| paint.glyphs.iter().filter(|glyph| glyph.0 == ch && glyph.5 == GlyphRowRole::Text).map(|glyph| (glyph.1, glyph.1 + glyph.3)).collect::<Vec<_>>();
        let (subject, tag, cut) = (place('m'), place('k'), place('…'));
        let column = subject[0].1 - subject[0].0;
        assert_eq!(px::truncate(subject[0].0), 20 * px::truncate(column), "{zoom}: {subject:?}");
        assert!(cut.len() == 2 && tag.len() == 1, "{zoom}: {cut:?} {tag:?}");
        assert!(cut[0].1 <= tag[0].0 - 3.0 * column, "{zoom}: {cut:?} {tag:?}");
        assert!(tag[0].1.max(cut[1].1) <= px::of(paint.window_width), "{zoom}: {cut:?} {tag:?}");
    }
}

/// Text put in a buffer from the minibuffer, as an agent's reply is, is
/// measured by the rows of the buffer, not by the mini-window's.
#[test]
fn a_buffer_measured_from_the_minibuffer_keeps_its_room() {
    let mut h = windowed();
    h.eval("(setq line-spacing 6)");
    let told = h.eval("(default-line-height)");
    assert_eq!(h.eval("(let ((buffer (current-buffer))) (with-selected-window (minibuffer-window) (with-current-buffer buffer (default-line-height))))"), told);
}

/// Room between rows does not make the display publish a whole long line.
#[test]
fn a_long_line_with_room_is_published_in_part() {
    let mut h = windowed();
    h.eval("(progn (erase-buffer) (insert (make-string 80000 ?x)) (goto-char 40000) (setq noninteractive nil truncate-partial-width-windows nil line-spacing 0.5))");
    let line = i64::from(h.vm.canonical_cell().0);
    assert_eq!(heights(&h.paint())[1], line + line / 2);
    let published = h.vm.frame_snapshot(h.width, h.height).unwrap().windows[0].snapshot.text.utf8.len();
    assert!(published < 16 * 1024, "{published} bytes");
}

/// The mark at the left of a scrolled row stands on the text's baseline,
/// also on a row the window's top cuts.
#[test]
fn the_left_truncation_mark_stands_with_its_text() {
    let mut h = windowed();
    h.eval(r#"(progn (erase-buffer) (dotimes (_ 5) (insert "abcdefghij\n")) (goto-char 8) (set-window-start nil 1)
        (setq auto-hscroll-mode nil truncate-lines t line-spacing '(9 . 0)) (set-window-hscroll nil 3) (set-window-vscroll nil 4 t))"#);
    let paint = h.paint();
    let place = |ch| paint.glyphs.iter().filter(|glyph| glyph.0 == ch && glyph.5 == GlyphRowRole::Text).map(|glyph| (glyph.2, glyph.4)).collect::<Vec<_>>();
    assert_eq!(place('$').len(), 5);
    assert_eq!(place('$'), place('e'));
}

/// The commands packages page by pixels with go the way their names say,
/// although a row's glyphs stand below its top by their room.
#[test]
fn precision_scrolling_moves_by_the_pixels_asked_for() {
    let mut h = windowed();
    h.eval("(require 'pixel-scroll)");
    for spacing in ["'(6 . 0)", "5"] {
        h.eval(&format!(r#"(progn (erase-buffer) (setq line-spacing {spacing}) (dotimes (_ 60) (insert "plain\n")) (goto-char 1) (set-window-start nil 1) (set-window-vscroll nil 0 t))"#));
        h.paint();
        let mut moved = 0;
        for (way, delta) in [("down", 5), ("down", 40), ("down", 71), ("up", 33), ("down", 20)] {
            h.eval(&format!("(pixel-scroll-precision-scroll-{way}-page {delta})"));
            h.paint();
            moved += if way == "down" { delta } else { -delta };
            assert_eq!(h.eval("(+ (window-vscroll nil t) (* (1- (line-number-at-pos (window-start))) (default-line-height)))"), moved.to_string(), "{spacing}");
        }
    }
}

/// The slices of a picture in a chat, each on a row with a prefix, meet: a
/// slice is as tall as a row with its spacing and stands on the same
/// baseline, whichever way the spacing divides.
#[test]
fn a_sliced_picture_has_no_seams() {
    let mut h = windowed();
    for spacing in ["0", "1", "2", "3", "4", "5", "'(8 . 0)", "'(0 . 7)", "'(2 . 9)"] {
        h.eval(&format!(r#"(progn (setq line-spacing {spacing}) (erase-buffer)
            (let* ((line (default-line-height))
                   (spec (list 'image :type 'svg :width 40 :height (* 3 line) :ascent 'center
                               :data "<svg xmlns='http://www.w3.org/2000/svg' width='40' height='90'><rect width='40' height='90'/></svg>")))
              (dotimes (row 3)
                (insert (propertize " " 'display (list (list 'slice 0 (* row line) 40 line) spec)) "\n")))
            (put-text-property 1 (point-max) 'line-prefix "| ")
            (goto-char 1) (set-window-start nil 1))"#));
        let line = h.eval("(default-line-height)").parse::<i64>().unwrap();
        assert_eq!(heights(&h.paint())[..3], [line; 3], "spacing {spacing}");
        // A press at the top of a slice is at the top of the picture.
        let press = h.eval("(let ((posn (posn-at-x-y 30 0))) (list (cdr (posn-object-x-y posn)) (cdr (posn-object-width-height posn))))");
        assert_eq!(press, format!("(0 {line})"), "spacing {spacing}");
    }
}

/// A press in the room a row has is on that row, and the page a command
/// moves by, the line it counts to and the margin it keeps are of the
/// rows that fit, not of the more that would fit without the room.
#[test]
fn clicks_and_scrolling_count_the_rows_that_show() {
    let mut h = windowed();
    let line = i64::from(h.vm.canonical_cell().0);
    h.eval(r#"(progn (erase-buffer) (dotimes (i 200) (insert (format "%03d\n" i))) (goto-char 1) (setq line-spacing 1.0))"#);
    h.paint();
    let row_at = |h: &mut Hosted, y: i64| h.eval(&format!("(/ (1- (posn-point (posn-at-x-y 0 {y}))) 4)"));
    assert_eq!([row_at(&mut h, line - 1), row_at(&mut h, 2 * line - 1), row_at(&mut h, 2 * line)], ["0", "0", "1"]);

    let fit = h.eval("(/ (window-body-height nil t) (* 2 (frame-char-height)))").parse::<i64>().unwrap();
    assert!((5..15).contains(&fit), "{fit}");
    assert_eq!(h.eval("(progn (move-to-window-line -1) (/ (1- (point)) 4))"), (fit - 1).to_string());
    assert_eq!(h.eval("(progn (goto-char 1) (scroll-up) (/ (1- (window-start)) 4))"), (fit - 2).to_string());
    h.paint();
    assert_eq!(h.eval("(progn (goto-char 401) (recenter -1) (- 100 (/ (1- (window-start)) 4)))"), (fit - 1).to_string());
    // Rows past the end of the text count as tall as the others.
    assert_eq!(h.eval("(progn (goto-char 797) (recenter -4) (- 199 (/ (1- (window-start)) 4)))"), (fit - 4).to_string());
    h.paint();
    assert_eq!(h.eval("(car (window-line-height -2))"), (2 * line).to_string());
    h.eval("(progn (setq scroll-margin 2 scroll-conservatively 101) (goto-char 1) (set-window-start nil 1))");
    h.paint();
    h.eval(&format!("(goto-char {})", 1 + 4 * (fit - 2)));
    h.paint();
    assert_eq!(h.eval("(/ (1- (window-start)) 4)"), "1");
}

/// The mini-window keeps its rows together: it grows by whole lines.
#[test]
fn the_mini_window_has_no_room_between_rows() {
    let mut h = windowed();
    let line = i64::from(h.vm.canonical_cell().0);
    h.eval(r#"(progn (setq resize-mini-windows t) (setq-default line-spacing 4)
        (with-current-buffer (window-buffer (minibuffer-window)) (erase-buffer) (insert "one\ntwo")))"#);
    h.paint();
    assert_eq!(h.eval("(cdr (window-text-pixel-size (minibuffer-window)))"), (2 * line).to_string());
    assert_eq!(h.eval("(window-pixel-height (minibuffer-window))"), (2 * line).to_string());
}

/// A page down starts with the last two whole rows of the page before, and
/// a page up ends with its first two, whatever the rows' heights: large
/// text, headings and pictures as well as spacing. `(move-to-window-line -1)`
/// is the last whole row.
#[test]
fn a_page_skips_no_row_however_tall() {
    let mut h = windowed();
    let picture = r#"(propertize " " 'display '(image :type svg :width 40 :height 90 :data "<svg xmlns='http://www.w3.org/2000/svg' width='40' height='90'/>"))"#;
    for (spacing, line) in [
        ("nil", "(propertize text 'face '(:height 2.0))".to_owned()),
        ("5", "(propertize text 'face '(:height 1.7))".to_owned()),
        ("nil", "(propertize text 'face '(:height 0.6))".to_owned()),
        ("0.5", "(if (= 0 (% i 5)) (propertize text 'face '(:height 2.5)) text)".to_owned()),
        ("nil", format!("(if (= 0 (% i 5)) (concat {picture} text) text)")),
    ] {
        h.eval(&format!(r#"(progn (erase-buffer) (setq line-spacing {spacing})
            (dotimes (i 200) (let ((text (format "%03d\n" i))) (insert {line}))) (goto-char 1) (set-window-start nil 1))"#));
        // The first and the last whole row as painted.
        let page = |h: &mut Hosted| {
            let paint = h.paint();
            let body = h.eval("(window-body-height nil t)").parse::<f32>().unwrap();
            let first = h.eval("(1- (line-number-at-pos (window-start)))").parse::<usize>().unwrap();
            let last = first + paint.rows.iter().filter(|row| row.y + row.height <= body).count() - 1;
            assert_eq!(h.eval("(save-excursion (move-to-window-line -1) (1- (line-number-at-pos)))"), last.to_string(), "{spacing} {line}");
            (first, last)
        };
        let mut before = page(&mut h);
        for _ in 0..3 {
            h.eval("(scroll-up)");
            let now = page(&mut h);
            assert_eq!(now.0, before.1 - 1, "down: {spacing} {line}");
            before = now;
        }
        for _ in 0..2 {
            h.eval("(scroll-down)");
            let now = page(&mut h);
            assert!(now.0 < before.0 && now.1 > before.0, "up: {spacing} {line}: {now:?} {before:?}");
            before = now;
        }
    }
}

/// The rows counted in a window are those it shows whole: not the row its
/// top cuts, nor the one below that shows only as far as that was scrolled.
/// Where a row is taller than the window it is the only one.
#[test]
fn a_cut_row_is_not_counted_as_shown() {
    let mut h = windowed();
    let line = i64::from(h.vm.canonical_cell().0);
    h.eval(r#"(progn (erase-buffer) (dotimes (i 200) (insert (format "%03d\n" i))) (goto-char 9) (set-window-start nil 5) (setq line-spacing 1.0) (set-window-vscroll nil 1 t))"#);
    h.paint();
    let fit = h.eval("(/ (1- (window-body-height nil t)) (* 2 (frame-char-height)))").parse::<i64>().unwrap();
    let row = |h: &mut Hosted, form: &str| h.eval(&format!("(progn {form} (/ (1- (point)) 4))")).parse::<i64>().unwrap();
    assert_eq!([row(&mut h, "(move-to-window-line 0)"), row(&mut h, "(move-to-window-line -1)")], [2, 1 + fit]);
    assert_eq!(h.eval("(progn (scroll-up) (/ (1- (window-start)) 4))"), fit.to_string());

    h.eval(&format!(r#"(let ((picture '(image :type svg :width 40 :height {} :data "<svg xmlns='http://www.w3.org/2000/svg' width='40' height='90'/>")))
        (erase-buffer) (insert "one\n" (propertize " " 'display picture) "\nthree\n") (goto-char 5) (set-window-start nil 5))"#, 40 * line));
    for vscroll in [0, line] {
        h.eval(&format!("(set-window-vscroll nil {vscroll} t)"));
        assert!(heights(&h.paint())[0] > 20 * line);
        for target in ["0", "nil", "-1"] {
            assert_eq!(h.eval(&format!("(progn (move-to-window-line {target}) (point))")), "5", "{target} at {vscroll}");
        }
    }
}

/// A page over a truncated line reads what the window shows of it, however
/// long it is. Painting reads all of one with a line number, so a page up,
/// which lays out the window it leads to, does too.
#[test]
fn a_page_reads_no_more_of_a_long_line_than_shows() {
    let mut h = windowed();
    let read = |h: &mut Hosted, form: &str| h.eval(&format!("(progn (romacs--display-stats t) {form} (alist-get 'window-text-bytes (romacs--display-stats)))")).parse::<usize>().unwrap();
    for numbers in ["nil", "t"] {
        h.eval(&format!(r#"(progn (erase-buffer) (setq truncate-lines t display-line-numbers {numbers} noninteractive nil)
            (dotimes (i 200) (insert (if (= i 60) (make-string 2000000 ?x) (propertize (format "%03d" i) 'face 'bold)) "\n"))
            (goto-char 1) (forward-line 50) (set-window-start nil (point)))"#));
        h.paint();
        let down = read(&mut h, "(scroll-up)");
        assert!(down < 200_000, "down, numbers {numbers}: {down} bytes");
        h.paint();
        let up = read(&mut h, "(scroll-down)");
        assert!(up < if numbers == "t" { 2_200_000 } else { 200_000 }, "up, numbers {numbers}: {up} bytes");
        h.paint();
    }
}

/// A zoom counts at once, before the window is painted again: where the
/// window ends, the margin kept around point, the height
/// Lisp is told and the row of a press.
#[test]
fn a_zoomed_row_counts_before_it_is_painted() {
    let mut h = windowed();
    h.eval(r#"(progn (require 'picture) (erase-buffer) (dotimes (i 200) (insert (format "%03d\n" i))) (goto-char 1) (set-window-start nil 1) (setq line-spacing 10))"#);
    h.paint();
    let told = h.eval("(progn (setq-local face-remapping-alist '((default (:height 2.0) default))) (window-end nil t))");
    let row = heights(&h.paint())[0];
    assert_eq!(told, h.eval("(window-end nil t)"));
    assert_eq!(h.eval("(window-default-line-height)"), row.to_string());

    let press = |h: &mut Hosted, y: i64| h.eval(&format!(
        "(let ((posn (posn-at-x-y 0 {y}))) (picture-mouse-set-point (list 'mouse-1 posn)) (list (line-number-at-pos) (cdr (with-selected-window (minibuffer-window) (posn-col-row posn)))))"));
    assert_eq!([press(&mut h, row - 1), press(&mut h, row)], ["(1 0)", "(2 1)"]);

    let fit = h.eval("(window-body-height nil t)").parse::<i64>().unwrap() / row;
    h.eval(&format!("(progn (setq scroll-margin 2 scroll-conservatively 101) (goto-char {}))", 1 + 4 * (fit - 2)));
    h.paint();
    assert_eq!(h.eval("(/ (1- (window-start)) 4)"), (2.min(fit / 4) - 1).to_string());
}

/// A window gets shorter, taller, narrower and wider.
const SIZES: [&str; 5] = ["(setq below (split-window nil -200 nil t))", "(window-resize nil 37 nil nil t)", "(delete-window below)",
    "(setq beside (split-window nil -200 t t))", "(delete-window beside)"];

/// A chat ends in a row as high as what its composer covers: at its end the
/// last words stay clear of it as it grows, shrinks and goes, and a reader
/// further up, who sees only the top of that row or none, stays where they
/// are.
#[test]
fn a_chat_s_last_words_stay_clear_of_its_composer() {
    let mut h = hosted_with(Some((900, 900)));
    let line = i64::from(h.vm.canonical_cell().0);
    // The spacing chats have, and none.
    for spacing in ["line-spacing", "nil"] {
        h.eval(&format!(r#"(progn (require 'romacs-agent-log) (romacs-agent-log-mode) (setq inhibit-read-only t line-spacing {spacing} header-line-format nil)
            (erase-buffer) (dotimes (i 200) (insert (format "%03d\n" i)))
            (setq romacs-agent-log--floating t romacs-agent-log--input (copy-marker (point-max)))
            (insert romacs-agent-log-foot-row) (romacs-agent-log-foot-cover nil 0) (romacs-agent-log-foot-show-end nil))"#));
        let row: i64 = h.eval("(default-line-height)").parse().unwrap();
        // What is free between the last words' row and what the composer covers.
        let free = |h: &mut Hosted, covered: i64| {
            h.paint();
            let below: i64 = h.eval("(- (window-body-height nil t) (nth 1 (pos-visible-in-window-p (- (point-max) 2) nil t)))").parse().unwrap();
            below - covered - row
        };
        let half = line / 2 - 1..=line / 2 + row - line + 1;
        for covered in [70, 260, 100, 0] {
            h.eval(&format!("(romacs-agent-log-foot-cover (and (> {covered} 0) (selected-window)) {covered})"));
            // Half a line, or the empty row that is left, stands between them,
            // and as much once the chat grew, by rows of any height.
            let own = if covered == 0 { row - 1..=row + 1 } else { half.clone() };
            for grown in ["", "(list 1.0)", "(list 1.0 1.0)", "(list 1.7)", "(list 0.3)", "(list 0.3 0.3)"] {
                h.eval(&format!(r#"(save-excursion (goto-char (- (point-max) 5)) (dolist (height {}) (insert (propertize "row\n" 'face (list :height height)))))"#, if grown.is_empty() { "nil" } else { grown }));
                let free = free(&mut h, covered);
                assert!(own.contains(&free), "{spacing}, {covered}, {grown}: {free} free of a line of {line}");
            }
        }
        // As much in a window that got taller, or shorter, and nothing else.
        h.eval("(romacs-agent-log-foot-cover (selected-window) 70)");
        for size in SIZES {
            h.eval(size);
            let free = free(&mut h, 70);
            assert!(half.contains(&free), "{spacing}, {size}: {free} free of a line of {line}");
        }
        // Point among the last words, where the reader left it.
        for covered in [260, 100] {
            h.eval(&format!("(progn (goto-char (point-max)) (forward-line -4) (romacs-agent-log-foot-cover (selected-window) {covered}))"));
            let free = free(&mut h, covered);
            assert!(half.contains(&free), "{covered}, point above: {free} free");
        }
        // And it is the end that stays down as the window's size changes.
        let place = "(list (window-start) (window-vscroll nil t))";
        for size in SIZES {
            h.eval(&format!("(progn (romacs-agent-log-foot-show-end nil) (forward-line -4) {size})"));
            let free = free(&mut h, 100);
            assert!(half.contains(&free), "{spacing}, {size}, point above: {free} free");
            assert_eq!(h.eval("(count-lines (point) (point-max))"), "5", "{size}");
            // A little further up it was not at the bottom.
            h.eval("(progn (romacs-agent-log-foot-show-end nil) (forward-line -4) (romacs-scroll-pixels -7))");
            h.paint();
            let up = h.eval(place);
            h.eval("(set-window-parameter nil 'below (split-window nil -60 nil t))");
            h.paint();
            assert_eq!(h.eval(place), up, "{size}, 7 pixels up");
            h.eval("(delete-window (window-parameter nil 'below))");
            h.paint();
            assert_eq!(h.eval(place), up, "{size}, 7 pixels up");
        }
        h.eval("(progn (goto-char (point-max)) (romacs-agent-log-foot-cover (selected-window) 70))");
        for up in [2, 40] {
            h.eval(&format!("(progn (romacs-agent-log-foot-show-end nil) (goto-char (window-start)) (forward-line -{up}) (set-window-start nil (point)))"));
            h.paint();
            let place = h.eval("(list (window-start) (point))");
            for covered in [260, 70] {
                h.eval(&format!("(romacs-agent-log-foot-cover (and (> {covered} 0) (selected-window)) {covered})"));
                h.paint();
                assert_eq!(h.eval("(list (window-start) (point))"), place, "{up} lines up, {covered} covered");
            }
        }
    }
}

/// A composer as tall as its chat's window or taller: the end is still at
/// the window's foot, and no more of a long chat is measured than shows.
#[test]
fn a_composer_can_cover_all_of_its_chat() {
    let mut h = hosted_with(Some((900, 900)));
    h.eval(r#"(progn (require 'romacs-agent-log) (romacs-agent-log-mode) (setq inhibit-read-only t header-line-format nil romacs-display-check nil)
        (erase-buffer) (dotimes (i 20000) (insert (format "%05d\n" i)))
        (setq romacs-agent-log--floating t romacs-agent-log--input (copy-marker (point-max)))
        (insert romacs-agent-log-foot-row))"#);
    let bytes = |h: &mut Hosted| h.eval("(or (nth 2 (assq 'layout.shown-bytes (romacs--host-calls))) 0)").parse::<i64>().unwrap();
    for more in [-9, 0, 45] {
        let before = bytes(&mut h);
        h.eval(&format!(r"(progn (goto-char 1) (romacs-agent-log-foot-cover (selected-window) (+ (window-body-height nil t) {more}))
            (set-window-start nil 1) (set-window-vscroll nil 0 t) (goto-char (point-max))
            (romacs-agent-log-foot-settle (selected-window)) (romacs-agent-log-foot-show-end (selected-window)))"));
        let laid = bytes(&mut h) - before;
        assert!(laid < 12_000, "{more}: {laid} bytes of 120000 laid out");
        h.paint();
        assert_eq!(h.eval("(progn (setq shown (window-text-pixel-size nil (window-start) (point-max))) (- (cdr shown) (window-vscroll nil t) (window-body-height nil t)))"), "0", "{more}");
    }
}

/// The room is the window's the composer is in, not the chat's: a small
/// window on the same chat ended in blank as high as the other's composer
/// and paged by a line, and each was put at the end as the other's grew.
#[test]
fn a_composer_takes_room_in_its_own_window_alone() {
    let mut h = hosted_with(Some((900, 900)));
    h.eval(r#"(progn (require 'romacs-agent-log-foot) (erase-buffer) (dotimes (i 200) (insert (format "%03d\n" i)))
        (setq romacs-agent-log--floating t romacs-agent-log--input (copy-marker (point-max)))
        (insert romacs-agent-log-foot-row) (defvar tall (selected-window)) (defvar small (split-window nil -12))
        (dolist (w (list tall small)) (romacs-agent-log-foot-show-end w)))"#);
    // The rows of the text each window ends with, above what it leaves blank.
    let state = "(mapcar (lambda (w) (list (window-start w) (window-point w))) (list small tall))";
    h.paint();
    let bare = h.eval(state);
    h.eval("(romacs-agent-log-foot-cover tall 300)");
    h.paint();
    let small = "(list (window-start small) (window-point small))";
    let at_rest = h.eval(small);
    assert!(bare.starts_with(&format!("({at_rest}")), "{bare}: {at_rest}");
    assert_ne!(h.eval(state), bare);
    // The composer moves: the window it left is as it was before it came.
    h.eval("(romacs-agent-log-foot-cover small 120)");
    h.paint();
    let tall = "(list (window-start tall) (window-point tall))";
    assert!(bare.ends_with(&format!("{})", h.eval(tall))), "{bare}: {}", h.eval(tall));
    assert_ne!(h.eval(small), at_rest);
    h.eval("(romacs-agent-log-foot-cover nil 0)");
    h.paint();
    assert_eq!(h.eval(state), bare);
}

/// An input is as high as the draft as drawn, whose rows are spaced by its
/// buffer, and its foot with the air over it: counted in the frame's lines,
/// the last of a draft was cut. Counting the rows of plain words lays out no
/// text.
#[test]
fn an_input_is_as_high_as_its_spaced_draft() {
    let mut h = windowed();
    h.eval(r#"(progn (require 'romacs-input) (defvar draft (generate-new-buffer " *draft*"))
        (with-current-buffer draft (setq-local line-spacing 0.2))
        (defvar session (romacs-input-create :owner (current-buffer) :buffer draft :foot-fn (lambda (_) "Model"))))"#);
    let line = i64::from(h.vm.canonical_cell().0);
    let foot = line + h.eval("romacs-input--foot-air").parse::<i64>().unwrap();
    for lines in 1..=6_i64 {
        h.eval(&format!(r#"(with-current-buffer draft (erase-buffer) (insert (mapconcat #'identity (make-list {lines} "word") "\n")))"#));
        let texts = |h: &mut Hosted| h.eval("(cdr (assq 'window-texts (romacs--display-stats)))");
        let before = texts(&mut h);
        let high: i64 = h.eval("(round (* (plist-get (cdr (romacs-input--session-geometry session (selected-window) (selected-frame))) :lines)
            (with-current-buffer draft (romacs-input--row-height (selected-frame)))))").parse().unwrap();
        assert_eq!(texts(&mut h), before, "{lines}: counted in a text of its own");
        let drawn: i64 = h.eval("(progn (set-window-buffer nil draft) (prog1 (cdr (window-text-pixel-size)) (set-window-buffer nil (romacs-input-session-owner session))))").parse().unwrap();
        let row: i64 = h.eval("(with-current-buffer draft (romacs-input--row-height (selected-frame)))").parse().unwrap();
        assert!(row > line && drawn >= lines * row, "{lines}: {drawn}, a row {row} of {line}");
        assert!((foot + drawn - 1..=foot + drawn + 4).contains(&high), "{lines}: {high} for {drawn} over a foot of {foot}");
    }
    // One that says none is not spaced, whatever text one reads is.
    let row = h.eval(r#"(progn (setq-default line-spacing 0.5)
        (defvar plain (romacs-input-create :owner (current-buffer) :buffer (generate-new-buffer " *plain*")))
        (with-current-buffer (romacs-input-session-buffer plain) (romacs-input--row-height (selected-frame))))"#);
    assert_eq!(row, line.to_string());
}
