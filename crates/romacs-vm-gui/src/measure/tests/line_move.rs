//! `romacs--line-move`, the motion of C-n and C-p, over the host's layout:
//! visual rows to a kept goal x, logical lines to a goal column, folds,
//! fields, the buffer's ends and rows taller than the window.
use super::*;

/// A hosted window showing TEXT (which may set the window's start), with
/// point at POINT and every option `line-move` reads at GNU's default, as
/// an interactive session has them; a display host decodes images.
fn with_text(text: &str, point: u32) -> Hosted {
    let mut h = hosted();
    h.vm.set_display_host(Some(Box::new(crate::fonts::Display::new().unwrap())));
    assert!(h.vm.open_display());
    h.eval(&format!(r"(progn (erase-buffer) (kill-all-local-variables) (delete-all-overlays)
      (setq noninteractive nil truncate-lines nil truncate-partial-width-windows nil word-wrap nil
            line-move-visual t goal-column nil track-eol nil line-move-ignore-invisible t auto-window-vscroll t
            temporary-goal-column 0 last-command nil this-command 'next-line scroll-conservatively 0
            defining-kbd-macro nil executing-kbd-macro nil inhibit-field-text-motion nil)
      (set-window-vscroll nil 0 t) (set-window-start nil 1) {text} (goto-char {point}))"));
    h.paint();
    h
}

/// `romacs--line-move` ARG lines after LAST-COMMAND (a symbol or nil): what
/// it answered and where point went.
fn line_move(h: &mut Hosted, arg: i64, last: &str, vscroll: bool) -> String {
    h.eval(&format!("(progn (setq last-command '{last}) (list (romacs--line-move {arg} {}) (point)))", if vscroll { "t" } else { "nil" }))
}

/// Visual motion keeps the x a run of line motion started from, as
/// `temporary-goal-column` (COL . 0), across a shorter line; a run that
/// starts anew takes point's x again.
#[test]
fn visual_rows_keep_the_runs_goal_x() {
    let mut h = with_text(r#"(insert "abcdefghij\nab\nabcdefghijkl\n")"#, 9);
    assert_eq!(line_move(&mut h, 1, "nil", false), "(t 14)", "the short line's end");
    assert_eq!(h.eval("temporary-goal-column"), "(8.0 . 0)");
    assert_eq!(line_move(&mut h, 1, "next-line", false), "(t 23)", "column 8 again");
    h.eval("(goto-char 14)");
    assert_eq!(line_move(&mut h, 1, "forward-char", false), "(t 17)", "a new run starts at column 2");
    assert_eq!(line_move(&mut h, -2, "next-line", false), "(t 3)");
}

const CONTINUED: &str = r#"(insert "abcd\n" (make-string 150 ?x) "\nlast\n")"#;

/// Over a continued line visual motion steps its screen rows, as
/// `(vertical-motion (cons COL ARG))` does, and batch steps buffer lines.
#[test]
fn visual_motion_steps_screen_rows() {
    let mut h = with_text(CONTINUED, 3);
    let rows = h.eval("(save-excursion (goto-char 3) (vertical-motion '(2.0 . 2)) (point))");
    assert_eq!(line_move(&mut h, 2, "nil", false), format!("(t {rows})"));
}
#[test]
fn batch_motion_steps_buffer_lines() {
    let mut h = with_text(CONTINUED, 3);
    h.eval("(setq noninteractive t)");
    assert_eq!(line_move(&mut h, 2, "nil", false), "(t 159)", "batch moves by buffer lines");
}

const UNEVEN: &str = r#"(insert "abcdefghij\nab\nabcdefghijkl\n\nxyz")"#;

/// Logical motion: `goal-column`, `track-eol` from an end of line (not
/// from an empty line's start), and `line-move-visual` nil.
#[test]
fn logical_lines_to_the_goal_column() {
    let mut h = with_text(UNEVEN, 2);
    h.eval("(setq goal-column 5)");
    assert_eq!(line_move(&mut h, 1, "nil", false), "(t 14)");
    assert_eq!(line_move(&mut h, 1, "next-line", false), "(t 20)");
}
#[test]
fn logical_lines_track_an_end_of_line() {
    let mut h = with_text(UNEVEN, 11);
    h.eval("(setq line-move-visual nil track-eol t)");
    assert_eq!(line_move(&mut h, 1, "nil", false), "(t 14)");
    assert_eq!(h.eval("(eq temporary-goal-column most-positive-fixnum)"), "t");
    assert_eq!(line_move(&mut h, 1, "next-line", false), "(t 27)");
    h.eval("(goto-char 28)");
    assert_eq!(line_move(&mut h, 1, "nil", false), "(t 29)", "an empty line's start is no end of line");
}

/// Folded text: both kinds of motion step over hidden lines;
/// `line-move-ignore-invisible` nil counts them in logical motion, and
/// `move-to-column` on the hidden line then skips its hidden text to the
/// newline that shows, as pinned GNU lands (19).
#[test]
fn folded_lines_are_skipped() {
    let text = r#"(insert "a1" (propertize "\nhidden1\nhidden2" 'invisible t) "\nb1\n")"#;
    let mut h = with_text(text, 2);
    assert_eq!(line_move(&mut h, 1, "nil", false), "(t 21)", "visual");
    assert_eq!(line_move(&mut h, -1, "next-line", false), "(t 2)", "visual, up");
    h.eval("(setq line-move-visual nil)");
    assert_eq!(line_move(&mut h, 1, "nil", false), "(t 21)", "logical");
    assert_eq!(line_move(&mut h, -1, "next-line", false), "(t 2)", "logical, up");
    h.eval("(setq line-move-ignore-invisible nil)");
    assert_eq!(line_move(&mut h, 1, "nil", false), "(t 19)", "hidden lines counted");
}

/// Logical motion into another field is held at its edge, as
/// `constrain-to-field` holds it, unless the old position has
/// `inhibit-line-move-field-capture` or field motion is off.
fn field_motion(capture: &str, setup: &str, want: &str) {
    let mut h = with_text(&format!(r#"(progn (insert (propertize "Prompt: " 'field 'prompt 'rear-nonsticky t) (propertize "first\nsecond" {capture})) (setq line-move-visual nil))"#), 16);
    h.eval(setup);
    assert_eq!(line_move(&mut h, -1, "nil", false), want);
}
#[test]
fn logical_motion_is_held_at_its_inputs_start() { field_motion("'input t", "nil", "(t 9)"); }
#[test]
fn a_position_that_captures_no_field_holds_no_motion() { field_motion("'inhibit-line-move-field-capture t", "nil", "(t 2)"); }
#[test]
fn field_motion_off_holds_no_motion() { field_motion("'input t", "(setq inhibit-field-text-motion t)", "(t 2)"); }

/// At the buffer's ends: visual motion goes where `vertical-motion` does,
/// logical motion to the line's end (going down) or start (up); both
/// answer nil.
#[test]
fn short_moves_answer_nil() {
    let mut h = with_text(r#"(insert "abc\ndefgh")"#, 3);
    assert_eq!(line_move(&mut h, 1, "nil", false), "(t 7)");
    assert_eq!(line_move(&mut h, 1, "next-line", false), "(nil 10)", "visual: to the end, where vertical-motion goes");
    h.eval("(setq line-move-visual nil)");
    assert_eq!(line_move(&mut h, 1, "nil", false), "(nil 10)", "logical, down");
    h.eval("(goto-char 2)");
    assert_eq!(line_move(&mut h, -1, "nil", false), "(nil 1)", "logical, up");
}

const TALL: &str = r#"(let ((h (* 3 (window-body-height nil t))))
  (insert "top\n" (propertize "pic" 'display `(image :type svg :data ,(format "<svg xmlns='http://www.w3.org/2000/svg' width='40' height='%d'><rect width='40' height='%d'/></svg>" h h))) "\nafter\n")
  (set-window-start nil 5))"#;

/// A row taller than the window: C-n scrolls through it a row height at a
/// time, point staying, then moves on; C-p scrolls back; C-p from below
/// starts the window at it, showing its last row height. Rows shorter than
/// the window, keyboard macros and TRY-VSCROLL nil never scroll.
#[test]
fn tall_rows_step_through_vscroll() {
    let mut h = with_text(TALL, 5);
    assert_eq!(line_move(&mut h, 1, "next-line", true), "(t 5)");
    let step: u32 = h.eval("(window-vscroll nil t)").parse().unwrap();
    assert!(step > 0);
    assert_eq!(line_move(&mut h, 1, "next-line", true), "(t 5)");
    assert_eq!(h.eval("(window-vscroll nil t)"), (2 * step).to_string());
    assert_eq!(line_move(&mut h, -1, "next-line", true), "(t 5)");
    assert_eq!(h.eval("(window-vscroll nil t)"), step.to_string(), "C-p scrolls back");
    h.eval("(setq scroll-conservatively 101)");
    assert_eq!(line_move(&mut h, 1, "next-line", true), "(t 5)", "at any scroll-conservatively");
}

/// C-n moves on from the tall row at once after SETUP.
fn never_scrolls(setup: &str) {
    let mut h = with_text(TALL, 5);
    h.eval(setup);
    assert_eq!(line_move(&mut h, 1, "next-line", true), "(t 9)", "{setup}");
}
#[test]
fn a_keyboard_macro_steps_over_a_tall_row() { never_scrolls("(setq executing-kbd-macro \"x\")"); }
#[test]
fn motion_steps_over_a_tall_row_without_auto_window_vscroll() { never_scrolls("(setq auto-window-vscroll nil)"); }

#[test]
fn motion_up_onto_a_tall_row_shows_its_last_row_height() {
    let mut h = with_text(TALL, 9);
    h.eval("(progn (set-window-start nil 9) (goto-char 9))");
    assert_eq!(line_move(&mut h, -1, "next-line", true), "(t 5)");
    assert_eq!(h.eval("(window-start)"), "5");
    let height: u32 = h.eval("(* 3 (window-body-height nil t))").parse().unwrap();
    let vscroll: u32 = h.eval("(window-vscroll nil t)").parse().unwrap();
    assert!(vscroll > 0 && vscroll < height, "{vscroll} of {height}");
}

#[test]
fn a_tall_heading_is_just_a_row() {
    let mut h = with_text(r#"(insert "a\n" (propertize "BIG" 'face 'hosted-big) "\nb\n")"#, 1);
    assert_eq!(line_move(&mut h, 1, "next-line", true), "(t 3)", "a tall heading is just a row");
    assert_eq!(h.eval("(window-vscroll nil t)"), "0");
}

/// A unibyte buffer, painted or just edited, moves as a multibyte one.
fn a_unibyte_buffer_moves(visual: &str) {
    let mut h = with_text(r#"(insert "abc\ndefgh\nij")"#, 2);
    h.eval(&format!("(setq line-move-visual {visual})"));
    h.eval("(set-buffer-multibyte nil)");
    assert_eq!(line_move(&mut h, 1, "nil", false), "(t 6)", "visual {visual}");
    h.eval("(progn (goto-char 1) (insert \"xy\") (goto-char 2))");
    assert_eq!(line_move(&mut h, 1, "nil", false), "(t 8)", "visual {visual}, after an edit");
    assert_eq!(line_move(&mut h, -1, "next-line", false), "(t 2)", "visual {visual}, back up");
}
#[test]
fn unibyte_buffers_move_by_visual_rows() { a_unibyte_buffer_moves("t"); }
#[test]
fn unibyte_buffers_move_by_logical_lines() { a_unibyte_buffer_moves("nil"); }

/// Moving in a buffer the selected window does not show leaves that
/// window's start and vscroll alone, over a tall row too.
#[test]
fn another_buffer_leaves_the_window_alone() {
    let mut h = with_text(TALL, 5);
    assert_eq!(h.eval(r#"(with-temp-buffer (insert "a\nb\n") (goto-char 3) (list (romacs--line-move -1 nil) (point)))"#), "(t 1)");
    assert_eq!(h.eval("(list (window-start) (window-vscroll nil t))"), "(5 0)");
}

/// A string replacing a line, or shown before it, can take several rows at
/// one position, as an Org table row whose cells wrap does. One step down
/// or up leaves it, or point would stay there for ever. Its rows still
/// count one by one, and a row that shows other text too is not passed.
fn a_step_leaves(show: &str) {
    let mut h = with_text(&format!(r#"(insert "a\nrow one\nrow two\nlast\n") {show}"#), 1);
    h.eval("(setq temporary-goal-column '(0.0 . 0))");
    let walk: Vec<String> = [1, 1, 1, -1, -1, -1].map(|arg| line_move(&mut h, arg, "next-line", false)).into();
    assert_eq!(walk, ["(t 3)", "(t 11)", "(t 19)", "(t 11)", "(t 3)", "(t 1)"], "{show}");
}
#[test]
fn a_step_leaves_a_string_of_several_rows() {
    a_step_leaves(r#"(put-text-property 3 10 'display "r1\nr2")"#);
}
#[test]
fn a_step_leaves_an_overlays_string_of_several_rows() {
    a_step_leaves(r#"(overlay-put (make-overlay 3 10) 'display "r1\nr2\nr3")"#);
}
#[test]
fn a_step_leaves_a_string_that_wraps() {
    a_step_leaves(r"(put-text-property 3 10 'display (make-string 300 ?w))");
}
#[test]
fn a_step_leaves_a_string_before_a_line() {
    a_step_leaves(r#"(overlay-put (make-overlay 3 5) 'before-string "b1\nb2\n")"#);
}
#[test]
fn a_step_leaves_a_string_whose_rows_end_in_a_stretch() {
    a_step_leaves(r#"(overlay-put (make-overlay 3 5) 'before-string (concat "b1" (propertize " " 'display '(space :width 9)) "\nb2"))"#);
}
#[test]
fn a_strings_rows_count_one_by_one() {
    let mut h = with_text(r#"(insert "X\nb\nc\nd") (put-text-property 1 2 'display "r1\nr2")"#, 1);
    assert_eq!(h.eval("(list (vertical-motion 100) (point))"), "(4 8)", "r2, b, c, d");
}
#[test]
fn motion_up_from_a_string_reaches_the_row_of_the_text_before_it() {
    let mut h = with_text(r#"(insert "top\nabcX\nend") (overlay-put (make-overlay 8 9) 'before-string "b\n")"#, 8);
    assert_eq!(h.eval("(list (vertical-motion '(0 . -1)) (point))"), "(-1 5)", "to the row of abc");
}
#[test]
fn motion_down_from_a_string_stays_on_the_row_that_shows_other_text() {
    let mut h = with_text(r#"(insert "abcXdef\nnext") (put-text-property 4 5 'display "long\nz")"#, 4);
    assert_eq!(h.eval("(list (vertical-motion '(3 . 1)) (point))"), "(1 7)", "to f on the row of zdef");
}

/// Where a finger left the text, keys leave it: motion inside the window
/// moves point alone, and past an edge the text goes by the pixels that
/// show point's row whole, not by a row and what was hidden of one.
#[test]
fn keys_keep_the_text_where_a_finger_left_it() {
    let mut h = with_text(r#"(dotimes (i 90) (insert (format "%d " i) (if (= (% i 7) 3) (propertize "BIG" 'face 'hosted-big) "") "\n"))"#, 1);
    let body: i64 = h.eval("(window-body-height nil t)").parse().unwrap();
    // How far down the text the window begins, and where point's row does and ends.
    let place = |h: &mut Hosted| -> [i64; 3] {
        let depth = |at: &str| format!("(cdr (window-text-pixel-size nil 1 {at}))");
        ["(+ (window-vscroll nil t) DEPTH)".replace("DEPTH", &depth("(window-start)")), depth("(pos-bol)"), depth("(pos-bol 2)")]
            .map(|form| h.eval(&form).parse().unwrap())
    };
    for conservative in [0, 101] {
        for finger in [7, 13, 312] {
            h.eval(&format!("(progn (setq scroll-conservatively {conservative}) (goto-char 1) (set-window-start nil 1) (set-window-vscroll nil 0 t) (romacs-scroll-pixels {finger}))"));
            h.paint();
            let ([mut top, ..], mut kept, mut moved) = (place(&mut h), 0, 0);
            assert_eq!(top, finger);
            for arg in [1; 40].into_iter().chain([-1; 60]) {
                line_move(&mut h, arg, "next-line", true);
                h.paint();
                let [now, begins, ends] = place(&mut h);
                let want = if begins < top { begins } else { top.max(ends - body) };
                assert_eq!(now, want, "scroll-conservatively {conservative}, {finger} px, {arg}: from {top}, point's row {begins} to {ends}");
                if now == top { kept += 1 } else { moved += 1 }
                top = now;
            }
            assert!(kept > 30 && moved > 20, "kept {kept}, moved {moved}");
        }
    }
}

/// A picture taller than the window, scrolled so that its end shows with
/// text below: C-p from there moves point, not the picture.
#[test]
fn motion_up_below_a_tall_row_moves_point() {
    let mut h = with_text(TALL, 5);
    h.eval("(progn (goto-char (point-max)) (insert \"more\\nand more\\n\") (goto-char 5) (romacs-scroll-pixels (- (* 3 (window-body-height nil t)) 90)) (goto-char 15))");
    h.paint();
    let vscroll = h.eval("(window-vscroll nil t)");
    assert_eq!(line_move(&mut h, -1, "next-line", true), "(t 9)");
    h.paint();
    assert_eq!(h.eval("(list (window-start) (window-vscroll nil t))"), format!("(5 {vscroll})"));
}

/// A first row taller than the window has nothing above it to move to:
/// C-p shows the last of it that a key or a finger hid.
#[test]
fn motion_up_shows_the_top_of_a_tall_first_row() {
    for hide in ["(romacs--line-move 1 t)", "(romacs-scroll-pixels 1)", "(romacs-scroll-pixels 7)"] {
        let mut h = with_text(r#"(insert (propertize "X" 'display '(space :width 9 :height 200)) "\nmore\n")"#, 1);
        h.eval(hide);
        h.paint();
        assert_ne!(h.eval("(window-vscroll nil t)"), "0", "{hide}");
        assert_eq!(line_move(&mut h, -1, "next-line", true), "(t 1)", "{hide}");
        h.paint();
        assert_eq!(h.eval("(list (window-start) (window-vscroll nil t))"), "(1 0)", "{hide}");
    }
}

/// Point goes back up to a character shown as several rows, whose first
/// are above the window's edge: they are shown again.
#[test]
fn a_string_cut_at_the_edge_shows_point_on_its_first_row() {
    let mut h = with_text(r#"(insert "X\nb\nc\n") (dotimes (_ 90) (insert "more\n")) (put-text-property 1 2 'display "r1\nr2\nr3")"#, 1);
    h.eval("(progn (goto-char 3) (romacs-scroll-pixels 30))");
    h.paint();
    assert_eq!(h.eval("(list (point) (window-start))"), "(3 1)");
    assert_ne!(h.eval("(window-vscroll nil t)"), "0");
    h.eval("(goto-char 1)");
    h.paint();
    assert_eq!(h.eval("(list (point) (window-start) (window-vscroll nil t))"), "(1 1 0)");
}

/// However much of a row above the edge was hidden, point sent a long way
/// down is on a row the window shows.
#[test]
fn a_long_way_down_from_a_tall_row_shows_point() {
    for finger in [80, 200] {
        let mut h = with_text(r#"(insert (propertize "X" 'display '(space :width 9 :height 60)) "\n") (dotimes (i 200) (insert (propertize (format "%d\n" i) 'face 'bold)))"#, 1);
        h.eval(&format!("(progn (setq scroll-conservatively 101) (romacs-scroll-pixels {finger}))"));
        h.paint();
        assert_eq!(h.eval("(window-vscroll nil t)"), finger.to_string());
        h.eval("(progn (goto-char (point-min)) (forward-line 150))");
        h.paint();
        assert_eq!(h.eval("(pos-visible-in-window-p)"), "t", "{finger} px");
    }
}
