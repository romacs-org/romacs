//! Redisplay runs `fontification-functions` over the text a window shows,
//! as GNU's display iterator does in `handle_fontified_prop` (xdisp.c).
use romacs_vm::Vm;
include!("support/eval_ok.rs");
use self::eval as printed;

/// Ten rows of 20 pixels, no mode line: the window shows lines 6 to 15.
const SETUP: &str = r#"
(progn
  (setq romacs-fl-log nil)
  (defface romacs-fl-face '((t (:foreground "red"))) "Fontified.")
  (defun romacs-fl-log (entry) (setq romacs-fl-log (cons entry romacs-fl-log)))
  (set-window-buffer nil (get-buffer-create "fl"))
  (set-buffer "fl")
  (set (make-local-variable 'mode-line-format) nil)
  (let ((i 0))
    (while (< i 60)
      (insert (format "line %02d %s\n" i (make-string 30 ?x)))
      (setq i (1+ i))))
  (setq romacs-fl-start (save-excursion (goto-char 1) (forward-line 5) (point)))
  (setq romacs-fl-end (save-excursion (goto-char romacs-fl-start) (forward-line 10) (point)))
  (put-text-property (save-excursion (goto-char romacs-fl-start) (forward-line -1) (point)) romacs-fl-start 'fontified t)
  (set-window-start nil romacs-fl-start)
  (goto-char romacs-fl-start)
  (set-window-point nil romacs-fl-start))
"#;

/// Each call fontifies fifty characters and gives the first four a face.
const CHUNKS: &str = "(setq fontification-functions (list (lambda (pos) (romacs-fl-log pos) (put-text-property pos (min (point-max) (+ pos 50)) 'fontified t) (put-text-property pos (+ pos 4) 'face 'romacs-fl-face))))";

fn romacs_vm(case: &str) -> Vm {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.set_frame_geometry(400, 200, 20, 10).unwrap();
    vm.eval_source(SETUP).unwrap();
    vm.eval_source(case).unwrap();
    vm
}

#[test]
fn unchanged_redisplay_calls_nothing() {
    let mut vm = romacs_vm(CHUNKS);
    vm.display_snapshot(400, 200).unwrap();
    let first = printed(&mut vm, "(reverse romacs-fl-log)");
    assert_eq!(first, "(196 246 296 346 396 446 496 546)");
    vm.display_snapshot(400, 200).unwrap();
    assert_eq!(printed(&mut vm, "(reverse romacs-fl-log)"), first);
    // Scrolling shows unfontified rows: only they are fontified.
    vm.eval_source("(set-window-start nil romacs-fl-end)").unwrap();
    vm.display_snapshot(400, 200).unwrap();
    assert_eq!(printed(&mut vm, "(reverse romacs-fl-log)"), "(196 246 296 346 396 446 496 546 596 646 696 746 796 846 896 946)");
}

/// The snapshot carries the faces fontification put there, on its first display.
#[test]
fn first_snapshot_shows_the_fontified_faces() {
    let mut vm = romacs_vm(CHUNKS);
    let snapshot = vm.display_snapshot(400, 200).unwrap();
    let red = snapshot.faces.iter().position(|face| face.foreground == [255, 0, 0]).expect("the red face");
    let start = snapshot.start_byte;
    let run = snapshot.text.face_runs.iter().find(|run| run.bytes.start == start).unwrap();
    assert_eq!((run.bytes.clone(), run.face.0), (start..start + 4, u32::try_from(red).unwrap()));
}

/// Collections inside the functions move nothing redisplay still reads.
#[test]
fn collections_during_fontification_keep_the_snapshot_intact() {
    let mut vm = romacs_vm("(setq fontification-functions (list (lambda (pos) (romacs-fl-log pos) (let ((i 0)) (while (< i 2000) (vector i (make-string 8 ?y)) (setq i (1+ i)))) (put-text-property pos (min (point-max) (+ pos 50)) 'fontified t) (put-text-property pos (+ pos 4) 'face 'romacs-fl-face))))");
    vm.set_collection_floor(1);
    let before = vm.heap_stats().collections;
    let snapshot = vm.display_snapshot(400, 200).unwrap();
    assert!(vm.heap_stats().collections > before);
    // The window publishes from its start, line 05.
    assert!(snapshot.text.utf8.starts_with("line 05 "));
    assert_eq!(printed(&mut vm, "(reverse romacs-fl-log)"), "(196 246 296 346 396 446 496 546)");
    assert_eq!(printed(&mut vm, "(buffer-name)"), "\"fl\"");
}

/// GNU calls a function that leaves `fontified' nil at every iterator stop
/// (property boundaries, at most 100 characters apart); Romacs once per nil
/// stretch and full redisplay (ledger/divergences VM2-FONTIFY1). Either way it
/// ends. A redisplay of a window nothing changed in walks no text, in
/// either (VM2-REDISPLAY2); `force-window-update' asks for a full one.
#[test]
fn a_function_that_never_fontifies_runs_once_per_stretch() {
    let mut vm = romacs_vm("(progn (put-text-property 250 260 'face 'romacs-fl-face) (put-text-property 300 320 'fontified t) (setq fontification-functions (list (lambda (pos) (romacs-fl-log pos)))))");
    vm.display_snapshot(400, 200).unwrap();
    assert_eq!(printed(&mut vm, "(reverse romacs-fl-log)"), "(196 320)");
    vm.eval_source("(force-window-update)").unwrap();
    vm.display_snapshot(400, 200).unwrap();
    assert_eq!(printed(&mut vm, "(reverse romacs-fl-log)"), "(196 320 196 320)");
}

/// Text a function inserts cannot keep the walk going: a walk ends at the
/// end the window had before it ran, and changed text starts at most three.
/// Each call inserts two characters and fontifies the one after them, so a
/// walk advances one original character in three per call: 130 calls over
/// the 390 the window first showed, then the lines they lengthened.
#[test]
fn a_function_that_grows_the_text_ends() {
    let mut vm = romacs_vm("(setq fontification-functions (list (lambda (pos) (romacs-fl-log pos) (save-excursion (goto-char pos) (insert \"++\")) (put-text-property (+ pos 2) (+ pos 3) 'fontified t))))");
    vm.display_snapshot(400, 200).unwrap();
    assert_eq!(printed(&mut vm, "(length romacs-fl-log)"), "589");
}

#[test]
fn killing_the_displayed_buffer_ends_fontification_not_redisplay() {
    let mut vm = romacs_vm("(setq fontification-functions (list (lambda (pos) (romacs-fl-log pos) (kill-buffer \"fl\"))))");
    let snapshot = vm.display_snapshot(400, 200).unwrap();
    assert_eq!(printed(&mut vm, "romacs-fl-log"), "(196)");
    assert_eq!(printed(&mut vm, "(buffer-live-p (window-buffer))"), "t");
    assert!(!snapshot.text.utf8.starts_with("line 00"));
    assert_eq!(vm.take_display_diagnostics(), Vec::<String>::new());
}

#[test]
fn deleting_the_window_drops_it_from_the_frame() {
    // Romacs's window primitives, as GNU's window.el is not loaded.
    let mut vm = romacs_vm("(progn \
        (setq romacs-fl-a (selected-window)) \
        (let ((half (/ (window-pixel-height romacs-fl-a) 2))) \
          (set-window-new-pixel romacs-fl-a half) \
          (setq romacs-fl-b (split-window-internal romacs-fl-a half nil 0.5))) \
        (set-window-buffer romacs-fl-b (get-buffer-create \"other\")) \
        (setq fontification-functions (list (lambda (pos) (romacs-fl-log pos) (put-text-property pos (point-max) 'fontified t) (let ((parent (window-parent romacs-fl-a))) (set-window-new-pixel parent (window-pixel-height parent)) (set-window-new-pixel romacs-fl-b (window-pixel-height parent))) (delete-window-internal romacs-fl-a)))))");
    let frame = vm.frame_snapshot(400, 400).unwrap();
    assert_eq!(printed(&mut vm, "(list (window-live-p romacs-fl-a) (window-live-p romacs-fl-b))"), "(nil t)");
    // The minibuffer and the remaining window.
    assert_eq!(frame.windows.len(), 2);
    assert_eq!(printed(&mut vm, "(length romacs-fl-log)"), "1");
    assert_eq!(vm.take_display_diagnostics(), Vec::<String>::new());
}

/// A failure outside the functions themselves is a display diagnostic: a
/// watcher of `fontification-functions` that signals as the walk binds it.
#[test]
fn a_failing_walk_is_a_diagnostic() {
    let mut vm = romacs_vm("(progn (setq fontification-functions (list (lambda (pos) (romacs-fl-log pos)))) (add-variable-watcher 'fontification-functions (lambda (_symbol _value operation _where) (when (eq operation 'let) (error \"walk\")))))");
    let snapshot = vm.display_snapshot(400, 200).unwrap();
    assert!(snapshot.text.utf8.starts_with("line 05"));
    assert_eq!(printed(&mut vm, "romacs-fl-log"), "nil");
    assert_eq!(vm.take_display_diagnostics().len(), 1);
}

/// One line per call: the position of each line redisplay fontifies.
const LINE_PER_CALL: &str = "(defun romacs-fl-line (pos) (romacs-fl-log pos) (put-text-property pos (save-excursion (goto-char pos) (forward-line 1) (point)) 'fontified t))";

/// No `fontified` nil in the ROWS lines from window start.
const ROWS_FONTIFIED: &str = "(lambda (rows) (not (text-property-any (window-start) (save-excursion (goto-char (window-start)) (forward-line rows) (point)) 'fontified nil)))";

/// Layout paints from -vscroll: a 7-pixel vscroll over ten 20-pixel rows
/// shows part of an eleventh, which redisplay fontifies too.
#[test]
fn a_vscrolled_window_fontifies_its_partial_last_row() {
    let mut vm = romacs_vm(&format!("(progn {LINE_PER_CALL} (setq fontification-functions (list 'romacs-fl-line)) (set-window-vscroll nil 7 t))"));
    let snapshot = vm.display_snapshot(400, 200).unwrap();
    assert_eq!(snapshot.vscroll_px, 7);
    assert_eq!(printed(&mut vm, "(length romacs-fl-log)"), "11");
    assert_eq!(printed(&mut vm, &format!("(funcall {ROWS_FONTIFIED} 11)")), "t");
}

/// Four short lines a function deletes bring four long ones into the
/// window: redisplay fontifies the rows it then shows, not the shorter range
/// it began with.
#[test]
fn rows_brought_into_view_by_a_deletion_are_fontified() {
    let mut vm = romacs_vm(&format!("(progn {LINE_PER_CALL} \
        (save-excursion (goto-char romacs-fl-start) (insert \"s\\ns\\ns\\ns\\n\")) \
        (setq fontification-functions (list (lambda (pos) (unless romacs-fl-log (delete-region pos (+ pos 8))) (romacs-fl-line pos)))))"));
    let snapshot = vm.display_snapshot(400, 200).unwrap();
    assert_eq!(snapshot.text.utf8[snapshot.start_byte..].lines().next(), Some(format!("line 05 {}", "x".repeat(30)).as_str()));
    assert_eq!(printed(&mut vm, &format!("(funcall {ROWS_FONTIFIED} 10)")), "t");
    assert_eq!(printed(&mut vm, "(length romacs-fl-log)"), "10");
}

/// Lines 07 to 11 of the window's ten, 195 characters: four chunks of the
/// chunk function below.
const HIDE: &str = "(setq romacs-fl-hide (cons (save-excursion (goto-char romacs-fl-start) (forward-line 2) (point)) (save-excursion (goto-char romacs-fl-start) (forward-line 7) (point))))";

/// Fifty characters a call, the first four of them in a face, ending where
/// `invisible` changes as `jit-lock-function` ends its chunk: a hidden
/// stretch's first character is then unfontified when the walk reaches it.
const CHUNK: &str = "(setq fontification-functions (list (lambda (pos) (romacs-fl-log pos) (let ((end (next-single-char-property-change pos 'invisible nil (min (point-max) (+ pos 50))))) (put-text-property pos end 'fontified t) (put-text-property pos (min end (+ pos 4)) 'face 'romacs-fl-face)))))";

/// Whether lines 07 to 11 are all fontified.
const HIDDEN_FONTIFIED: &str = "(not (text-property-any (car romacs-fl-hide) (cdr romacs-fl-hide) 'fontified nil))";

/// Text an unfold reveals is fontified by the next redisplay: an overlay
/// deleted, or `buffer-invisibility-spec` changed.
#[test]
fn unfolded_text_is_fontified_by_the_next_redisplay() {
    for (name, hide, unfold) in [
        ("overlay", "(setq romacs-fl-fold (make-overlay (car romacs-fl-hide) (cdr romacs-fl-hide))) (overlay-put romacs-fl-fold 'invisible t)", "(delete-overlay romacs-fl-fold)"),
        ("spec", "(setq buffer-invisibility-spec '(outline)) (put-text-property (car romacs-fl-hide) (cdr romacs-fl-hide) 'invisible 'outline)", "(setq buffer-invisibility-spec nil)"),
    ] {
        let mut vm = romacs_vm(&format!("(progn {HIDE} {CHUNK} {hide})"));
        vm.display_snapshot(400, 200).unwrap();
        assert_eq!(printed(&mut vm, HIDDEN_FONTIFIED), "nil", "{name}: hidden text is left");
        vm.eval_source(unfold).unwrap();
        vm.display_snapshot(400, 200).unwrap();
        assert_eq!(printed(&mut vm, HIDDEN_FONTIFIED), "t", "{name}: revealed text is fontified");
        assert_eq!(vm.take_display_diagnostics(), Vec::<String>::new(), "{name}");
    }
}

/// An overlay whose `window` is another window hides nothing in this one.
#[test]
fn an_overlay_hides_text_only_in_its_window() {
    let mut vm = romacs_vm(&format!("(progn {HIDE} \
        (setq romacs-fl-a (selected-window)) \
        (let ((half (/ (window-pixel-height romacs-fl-a) 2))) \
          (set-window-new-pixel romacs-fl-a half) \
          (setq romacs-fl-b (split-window-internal romacs-fl-a half nil 0.5))) \
        (set-window-buffer romacs-fl-b (current-buffer)) \
        (put-text-property (point-min) (point-max) 'fontified t) \
        (put-text-property (+ (car romacs-fl-hide) 80) (+ (car romacs-fl-hide) 120) 'fontified nil) \
        (let ((o (make-overlay (car romacs-fl-hide) (cdr romacs-fl-hide)))) (overlay-put o 'invisible t) (overlay-put o 'window romacs-fl-b)))"));
    let found = "(list (- (romacs--fontify-next romacs-fl-a romacs-fl-start romacs-fl-end) (car romacs-fl-hide)) (romacs--fontify-next romacs-fl-b romacs-fl-start romacs-fl-end))";
    assert_eq!(printed(&mut vm, found), "(80 nil)");
}
