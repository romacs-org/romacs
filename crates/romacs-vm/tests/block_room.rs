//! The room boxes keep around their lines (`:pad`): what Lisp asks of a
//! window is where its rows are drawn, whichever view of the text answers.
use romacs_layout::LayoutEngine;
use romacs_layout_input::{Block, OneColumn, Sides, WindowEnd, WindowSnapshot};
use romacs_vm::Vm;
include!("support/eval_ok.rs");
#[path = "support/gui_probe.rs"]
#[expect(dead_code, reason = "uses the session, not the probe runner")]
mod gui_probe;

fn session() -> Vm {
    let mut vm = gui_probe::gnu_session();
    eval(&mut vm, r##"(progn
      (defface room-card '((t :background "#102030")) "")
      (setq romacs-display-check t)
      (defun room (text &rest plist) (propertize text 'romacs-block (cons 'romacs-block plist)))
      (erase-buffer))"##);
    vm
}

/// The window as drawn, and its rows.
fn drawn(vm: &mut Vm) -> (WindowSnapshot, WindowEnd) {
    let (line, column) = vm.canonical_cell();
    let frame = vm.frame_snapshot(1216, 876).unwrap();
    let ends = LayoutEngine::cells(line, column).lay_out(&frame, &OneColumn).unwrap();
    vm.display_apply_layout(&ends).unwrap();
    let told = vm.take_display_diagnostics();
    assert!(told.iter().all(|told| !told.contains("display-check")), "{told:?}");
    (frame.windows[0].snapshot.as_ref().clone(), ends[0].clone())
}

/// The pad of each box, and none for one that only paints.
fn sides(vm: &mut Vm) -> Vec<Sides> { drawn(vm).0.blocks.iter().map(|block: &Block| block.room.pad).filter(|pad| !pad.is_none()).collect() }

#[test]
fn a_pad_is_given_for_every_side_for_two_or_for_each() {
    let mut vm = session();
    let four = |left, top, right, bottom| Sides { left, top, right, bottom };
    for (pad, expected) in [("8", four(8, 8, 8, 8)), ("(12 . 4)", four(12, 4, 12, 4)), ("(1 2 3 4)", four(1, 2, 3, 4))] {
        eval(&mut vm, &format!("(progn (erase-buffer) (insert (room \"one\\n\" :face 'room-card :pad '{pad})))"));
        assert_eq!(sides(&mut vm), [expected]);
        // Nothing drawn, and yet its room.
        eval(&mut vm, &format!("(progn (erase-buffer) (insert (room \"one\\n\" :pad '{pad})))"));
        assert_eq!(sides(&mut vm), [expected]);
    }
    // From its category, as other properties.
    eval(&mut vm, "(progn (put 'room-kind 'romacs-block '(romacs-block :pad 8)) (erase-buffer) (insert (propertize \"one\n\" 'category 'room-kind)))");
    assert_eq!(sides(&mut vm), [four(8, 8, 8, 8)]);
    for wrong in ["-1", "(1 2 3)", "wide", "(1 . x)", "1.0e9"] {
        eval(&mut vm, &format!("(progn (erase-buffer) (insert (room \"one\\n\" :face 'room-card :pad '{wrong})))"));
        assert_eq!(sides(&mut vm), [], "{wrong}");
    }
}

/// Defect: a flash, a hover or a search hit over a card moving its text.
#[test]
fn an_overlay_s_box_moves_no_text_unless_it_has_a_pad() {
    let mut vm = session();
    eval(&mut vm, r#"(progn (insert "say\n" (room "one two\nthree\nfour\n" :id 1 :face 'room-card :pad '(20 . 6)) "end\n")
        (setq ov (make-overlay 5 8)))"#);
    let mut placed = |overlay: &str| {
        eval(&mut vm, overlay);
        let (_, end) = drawn(&mut vm);
        let places = eval(&mut vm, "(prin1-to-string (mapcar (lambda (at) (posn-x-y (posn-at-point at))) (number-sequence 1 22)))");
        (end.rows, places)
    };
    let card = placed("nil");
    for (from, to) in [(5, 8), (9, 11), (13, 18), (5, 24), (1, 28)] {
        for box_ in [":face room-card", ":face room-card :extent inline", ":id row :face room-card :motion selection", ":face room-card :pad 9 :motion selection"] {
            let over = placed(&format!("(progn (move-overlay ov {from} {to}) (overlay-put ov 'romacs-block '(romacs-block {box_})))"));
            assert_eq!(over, card, "{box_} over {from} to {to}");
        }
    }
    assert_eq!(placed("(delete-overlay ov)"), card);
    // One with a pad has its say.
    assert_ne!(placed("(progn (move-overlay ov 5 24) (overlay-put ov 'romacs-block '(romacs-block :pad 1)))"), card);
}

/// Defect: redisplay finds no room in the cards after a fold, takes point for
/// in view, and leaves it below the window.
#[test]
fn point_stays_in_view_in_cards_after_a_fold() {
    let mut vm = session();
    eval(&mut vm, r#"(progn (insert "say\n") (dotimes (_ 200) (insert "in the fold\n"))
        (setq buffer-invisibility-spec '(folded)) (put-text-property 5 (point) 'invisible 'folded) (goto-char 1))"#);
    drawn(&mut vm);
    // Thirty lines fit, and thirty cards do not.
    eval(&mut vm, r#"(progn (goto-char (point-max)) (dotimes (i 30) (insert (room "card\n" :id i :face 'room-card :pad '(20 . 20)))) (forward-line -1))"#);
    let (window, end) = drawn(&mut vm);
    let row = end.rows.iter().rfind(|row| row.start <= window.point_byte).unwrap();
    assert!(window.start_byte + row.start > 0 && row.y + row.height <= end.body_height, "{row:?} of {}", end.body_height);
}

/// Lines in boxes, nested and side by side, of a text and of overlays.
const TEXTS: &str = r#"(progn
  (defun room-below (n) (setq room-dice (% (+ (* room-dice 1103515245) 12345) 2147483648)) (% (/ room-dice 65536) n))
  (defun room-pick (list) (nth (room-below (length list)) list))
  (defun room-pad () (room-pick (list 0 7 '(12 . 4) '(3 0 40 9) '(0 20 0 0) (cons (room-below 30) (room-below 30)))))
  (defun room-boxes (depth)
    (let (boxes) (dotimes (_ depth) (push (list 'romacs-block :id (cl-incf room-id) :face 'room-card :pad (room-pad)) boxes)) boxes))
  (defun room-fill (seed)
    (setq room-dice seed room-id 0)
    ;; A buffer that once had a `display' never again answers from its plain text.
    (switch-to-buffer (generate-new-buffer "room"))
    (dotimes (_ 14)
      (let ((from (point)) (boxes (room-boxes (room-below 3))))
        (dotimes (_ (1+ (room-below 4)))
          (dotimes (_ (room-pick '(0 1 4 40))) (insert (room-pick (if (= (% seed 4) 1) '("word " "two words ") '("word " "λόγος " "שלום " "two words " "αβ γδ ")))))
          (insert "\n"))
        (when boxes (put-text-property from (point) 'romacs-block boxes))
        (when (zerop (room-below 5))
          (overlay-put (make-overlay from (point)) 'romacs-block (list 'romacs-block :face 'room-card :pad (room-pad))))))
    ;; Half of the texts show a letter by another, which looks the same: with
    ;; those that are not ASCII, their plain text is never asked.
    (when (zerop (% seed 2)) (put-text-property 1 2 'display (buffer-substring-no-properties 1 2)))
    (setq truncate-lines (zerop (room-below 3)) word-wrap (zerop (room-below 2)))
    (goto-char 1) (set-window-start nil 1))
  (defun room-letter (from to)
    (let ((at (+ from (room-below (min 60 (- to from)))))) (and (eq (char-syntax (char-after at)) ?w) (room-shows at) at)))
  ;; Truncated lines hide some text, and those that run right to left even their first.
  (defun room-shows (at) (or (not truncate-lines) (pos-visible-in-window-p at)))
  ;; An edit, after which the window as drawn answers nothing.
  (defun room-touch () (save-excursion (goto-char (point-max)) (insert "x") (delete-char -1)))
  ;; What differs from ROWS, a (START Y HEIGHT) for each row drawn.
  (defun room-differs (rows)
    (let ((first (caar rows)) differs)
      (while (cdr rows)
        (let* ((row (pop rows)) (start (car row)) (y (nth 1 row)) (to (caar rows)) (at (room-letter start to)))
          ;; The place is the text's, under the room; a line is 25 pixels.
          (let ((place (nth 1 (pos-visible-in-window-p start nil t))))
            (unless (or (not (room-shows start)) (<= y place (- (+ y (nth 2 row)) 25))) (push (list 'visible row place) differs)))
          (unless (eq (progn (goto-char start) (vertical-motion 1) (point)) to) (push (list 'down row (point)) differs))
          (unless (eq (progn (goto-char to) (vertical-motion -1) (point)) start) (push (list 'up row (point)) differs))
          (when at
            (let* ((x (car (posn-x-y (posn-at-point at)))) (hit (and x (posn-at-x-y (+ 4 x) (+ y (/ (nth 2 row) 2))))))
              (unless (eq (posn-point hit) at) (push (list 'click row at x (posn-point hit)) differs))))))
      ;; An empty line is not measured by its start.
      (let ((size (window-text-pixel-size nil first (1- (caar rows)) nil 100000)))
        (unless (or (memq (char-before (1- (caar rows))) '(nil ?\n)) (eq (cdr size) (nth 1 (car rows)))) (push (list 'size (car rows) size) differs)))
      differs)))"#;

#[test]
fn lisp_finds_rows_and_letters_where_they_are_drawn() {
    let mut vm = session();
    eval(&mut vm, "(require 'cl-lib)");
    eval(&mut vm, TEXTS);
    let mut roomy = 0;
    for seed in 1..=40 {
        eval(&mut vm, &format!("(room-fill {seed})"));
        let (window, end) = drawn(&mut vm);
        roomy += window.blocks.iter().filter(|block| !block.room.pad.is_none()).count();
        // Window start is the buffer's, so a byte of the window is one of the text.
        let rows: Vec<_> = end.rows.iter().filter(|row| row.y + row.height <= end.body_height)
            .map(|row| format!("({} {} {})", window.text.utf8[..row.start].chars().count() + 1, row.y, row.height)).collect();
        let rows = rows.concat();
        let differs = eval(&mut vm, &format!("(let ((rows (mapcar (lambda (row) (mapcar #'truncate row)) '({rows}))))
            (prin1-to-string (append (room-differs rows) (progn (room-touch) (room-differs rows)))))"));
        assert_eq!(differs, "\"nil\"", "seed {seed} rows {rows} in {}", eval(&mut vm, "(prin1-to-string (list truncate-lines word-wrap (buffer-string)))"));
    }
    assert!(roomy > 150, "{roomy}");
}
