use romacs_vm::Vm;
#[path = "support/lisp_path.rs"]
mod lisp_path;
use lisp_path::{library, load_path};
include!("support/eval.rs");

fn check(source: &str, expected: &str, key: &str) {
    let mut vm = Vm::new();
    let actual = eval_display(&mut vm, source);
    assert_eq!(actual.as_deref(), Ok(expected), "{key}: {actual:?}");
}

#[test]
fn body_and_point() {
    check("(with-temp-buffer (insert \"aλbc\") (goto-char 3) (list (save-excursion) (save-excursion (goto-char 1) 42) (point)))", "(nil 42 3)", "SAVE_EXCURSION_BODY_POINT");
}
#[test]
fn moving_marker_and_left_bias() {
    check("(with-temp-buffer (insert \"aλbc\") (goto-char 3) (save-excursion (goto-char 1) (insert \"Ж\")) (let ((p (point))) (save-excursion (insert \"Q\")) (list p (point))))", "(4 4)", "SAVE_EXCURSION_MOVING_LEFT_MARKER");
}
#[test]
fn restores_buffer() {
    check("(with-temp-buffer (insert \"abc\") (goto-char 2) (let ((b (current-buffer))) (save-excursion (set-buffer (get-buffer-create \"other\" t)) (insert \"xyz\")) (list (eq b (current-buffer)) (point))))", "(t 2)", "SAVE_EXCURSION_BUFFER");
}
#[test]
fn abnormal_exits_and_nested() {
    check("(with-temp-buffer (insert \"abcdef\") (goto-char 2) (let ((r (catch 'x (save-excursion (goto-char 3) (save-excursion (goto-char 5)) (throw 'x (point)))))) (list r (point) (condition-case nil (save-excursion (goto-char 6) (error \"stop\")) (error (point))))))", "(3 2 2)", "SAVE_EXCURSION_UNWIND");
}
#[test]
fn dead_original_is_not_restored() {
    check("(let* ((b (get-buffer-create \"saved\" t)) (other (get-buffer-create \"survivor\" t))) (set-buffer b) (save-excursion (kill-buffer b) (set-buffer other)) (list (eq other (current-buffer)) (buffer-live-p b)))", "(t nil)", "SAVE_EXCURSION_DEAD_BUFFER");
}
#[test]
fn narrowing_clips_restored_point() {
    check("(with-temp-buffer (insert \"abcdef\") (goto-char 2) (save-excursion (narrow-to-region 4 6)) (point))", "4", "SAVE_EXCURSION_NARROWING");
}
#[test]
fn native_restore_ignores_redefinitions() {
    // Point MUST move inside the excursion, or restoring 2 is indistinguishable
    // from never restoring: a mutant routing restoration through the mutable
    // `goto-char' function cell survived this test until the move was added.
    // Pinned GNU returns 2 for this fixture.
    check("(with-temp-buffer (insert \"abc\") (goto-char 2) (save-excursion (goto-char 1) (fset 'goto-char (lambda (&rest args) 99))) (point))", "2", "SAVE_EXCURSION_NATIVE_RESTORE");
}
#[test]
fn selected_window_point() {
    check("(progn (set-buffer (get-buffer-create \"shown\" t)) (insert \"abcdef\") (goto-char 2) (set-window-buffer nil (current-buffer)) (let* ((a (selected-window)) (h (window-pixel-height a)) (half (/ h 2)) (w (progn (set-window-new-pixel a (- h half)) (split-window-internal a half nil 0.5)))) (save-excursion (goto-char 5) (select-window w)) (list (point) (window-point a) (eq w (selected-window)))))", "(2 2 t)", "SAVE_EXCURSION_WINDOW_POINT");
}
#[test]
fn gc_keeps_saved_state() {
    let mut vm = Vm::new();
    vm.set_collection_floor(1);
    let before = vm.heap_stats().collections;
    let actual = eval_display(&mut vm, "(with-temp-buffer (insert \"aλbc\") (goto-char 3) (save-excursion (let ((n 0)) (while (< n 3000) (cons n n) (setq n (1+ n)))) (goto-char 1) (insert \"Ж\")) (point))");
    assert_eq!(actual.as_deref(), Ok("4"), "SAVE_EXCURSION_GC_ROOTS: {actual:?}");
    assert!(vm.heap_stats().collections > before, "SAVE_EXCURSION_GC_RAN");
}

#[test]
fn remove_overlays_after_subr() {
    let root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.set_load_path(&load_path(&root)).unwrap();
    for file in ["debug-early.el", "byte-run.el", "backquote.el", "subr.el"] {
        vm.load_file(&library(&root, file)).unwrap();
    }
    let actual = eval_display(&mut vm, "(progn (fset 'overlays-count (lambda (beg end) (length (overlays-in beg end)))) (append (with-temp-buffer (insert \"foo\") (make-overlay (point) (point)) (list (overlays-count (point-min) (point-max)) (progn (remove-overlays) (overlays-count (point-min) (point-max))))) (with-temp-buffer (insert \"foo\") (goto-char 2) (make-overlay (point) (point)) (list (overlays-count 1 2) (progn (narrow-to-region 1 2) (overlays-count 1 2)) (overlays-count 2 2) (overlays-count (point-max) (point-max)) (progn (remove-overlays) (overlays-count (point-min) (point-max)))))))");
    // An empty overlay counts at the end of the accessible text alone.
    assert_eq!(actual.as_deref(), Ok("(1 0 0 0 1 1 0)"), "SAVE_EXCURSION_REMOVE_OVERLAYS: {actual:?}");
}

#[test]
fn window_not_originally_showing_buffer() {
    check("(let* ((a (selected-window)) (h (window-pixel-height a)) (half (/ h 2)) (w (progn (set-window-new-pixel a (- h half)) (split-window-internal a half nil 0.5)))) (set-buffer (get-buffer-create \"not-shown\" t)) (insert \"abcdef\") (goto-char 2) (save-excursion (goto-char 5) (set-window-buffer a (current-buffer)) (select-window w)) (list (point) (window-point a) (eq w (selected-window))))", "(2 5 t)", "SAVE_EXCURSION_WINDOW_NOT_SHOWN");
}
#[test]
fn window_no_longer_showing_buffer() {
    check("(progn (set-buffer (get-buffer-create \"shown\" t)) (insert \"abcdef\") (goto-char 2) (set-window-buffer nil (current-buffer)) (let* ((a (selected-window)) (h (window-pixel-height a)) (half (/ h 2)) (w (progn (set-window-new-pixel a (- h half)) (split-window-internal a half nil 0.5)))) (save-excursion (goto-char 5) (let ((b (get-buffer-create \"replacement\" t))) (with-current-buffer b (insert \"abcdef\")) (set-window-buffer a b) (select-window w) (set-window-point a 4))) (list (point) (window-point a) (eq w (selected-window)))))", "(2 4 t)", "SAVE_EXCURSION_WINDOW_CHANGED");
}

#[test]
fn excursion_restores_point_in_unibyte_buffers() {
    // A unibyte buffer keeps its saved point in a marker, as GNU does.
    // Pinned GNU answers (42 2) for this fixture.
    check("(with-temp-buffer (set-buffer-multibyte nil) (insert \"abc\") (goto-char 2) (condition-case c (list (save-excursion (goto-char 1) 42) (point)) (error c)))", "(42 2)", "SAVE_EXCURSION_UNIBYTE");
}

/// `ex-a`, selected, shows "shown" (abcdef) at 2, and `ex-b` is beside it.
/// The garbage made before `ex-a` leaves each compacting collection a
/// window to move.
fn beside(vm: &mut Vm) {
    vm.install_lisp_prelude().unwrap();
    vm.set_gc_moving(true);
    vm.set_gc_verify(true);
    eval_display(vm, r#"(progn
        (setq ex-n 0) (while (< ex-n 200) (make-marker) (setq ex-n (1+ ex-n)))
        (fset 'ex-split (lambda (w)
          (let* ((h (window-pixel-height w)) (half (/ h 2)))
            (set-window-new-pixel w (- h half)) (split-window-internal w half nil 0.5))))
        (set-buffer (get-buffer-create "shown" t)) (insert "abcdef") (goto-char 2)
        (setq ex-b (selected-window) ex-a (ex-split ex-b))
        (set-window-buffer ex-a (current-buffer)) (set-window-buffer ex-b (current-buffer))
        (select-window ex-a) (goto-char 2))"#).unwrap();
}

fn check_beside(source: &str, expected: &str) {
    let mut vm = Vm::new();
    beside(&mut vm);
    let before = vm.heap_stats().collections;
    assert_eq!(eval_display(&mut vm, source).as_deref(), Ok(expected), "{source}");
    assert!(vm.heap_stats().collections > before, "it collected");
}

/// `backtrace-eval` swaps the excursion's state with the current one, so its
/// record names the window selected in the body after the first inspection,
/// which itself sees the window's point as it was when the excursion began.
/// The body's end still restores the window the excursion began in.
#[test]
fn debugger_swaps_keep_the_window_the_excursion_began_in() {
    check_beside(r"(progn
        (fset 'ex-body (lambda ()
          (save-excursion
            (goto-char 5) (select-window ex-b) (goto-char 5)
            (setq ex-during (backtrace-eval '(progn (garbage-collect) (list (point) (window-point ex-a))) 0 'ex-body) ex-after (point))
            (set-window-point ex-a 4)
            (setq ex-second (backtrace-eval '(list (point) (window-point ex-a)) 0 'ex-body))
            (throw 'leave 42))))
        (list (catch 'leave (ex-body)) ex-during ex-after ex-second (point) (window-point ex-a) (eq ex-b (selected-window))))",
        "(42 (2 2) 5 (2 4) 2 2 t)");
}

/// An excursion in a hidden buffer inside a shown one's, both left by a
/// throw, an error or a quit: the shown one's window gets its point back.
#[test]
fn abnormal_exits_restore_the_outer_excursion_s_window() {
    for exit in ["(throw 'leave nil)", "(error \"stop\")", "(signal 'quit nil)"] {
        check_beside(&format!(r#"(progn
            (select-window ex-a)
            (catch 'leave (condition-case nil
              (save-excursion
                (goto-char 5) (select-window ex-b)
                (set-buffer (get-buffer-create "hidden" t))
                (save-excursion (insert "xyz") (garbage-collect) {exit}))
              ((error quit) nil)))
            (list (buffer-name) (point) (window-point ex-a) (eq ex-b (selected-window))))"#),
            "(\"shown\" 2 2 t)");
    }
}

/// The window gets the point the buffer got, inside what the body narrowed.
#[test]
fn an_indirect_buffer_s_window_gets_the_clipped_point() {
    check_beside(r#"(progn
        (setq ex-c (make-indirect-buffer (current-buffer) "indirect"))
        (set-window-buffer ex-a ex-c) (set-buffer ex-c) (goto-char 2)
        (save-excursion (goto-char 5) (narrow-to-region 3 6) (select-window ex-b) (garbage-collect))
        (list (eq (current-buffer) ex-c) (point) (window-point ex-a) (window-point ex-b)))"#,
        "(t 3 3 2)");
}

/// The body waits while another turn selects `ex-b`, moves `ex-a`'s point,
/// perhaps to another buffer, and collects. The body's end restores `ex-a`
/// if the body then left it and it still shows the buffer, and it leaves
/// `ex-b` selected.
#[test]
fn a_parked_excursion_restores_its_window_under_another_selection() {
    use romacs_core::{Step, TurnId, Wait, Woke};
    let moved = "(set-window-point ex-a 4)";
    let reused = r#"(progn (set-buffer (get-buffer-create "other" t)) (insert "uvwxyz")
        (set-window-buffer ex-a (current-buffer)) (set-window-point ex-a 4))"#;
    for (woken, meanwhile, expected) in [
        ("(select-window ex-b)", moved, r#"(2 "shown" 2 t)"#),
        (r#"(progn (select-window ex-b) (set-buffer "other") (goto-char 6))"#, reused, r#"(4 "other" 2 t)"#),
        ("nil", reused, r#"(4 "other" 6 t)"#),
    ] {
        let mut vm = Vm::new();
        beside(&mut vm);
        let step = vm.run_turn(TurnId(1), &format!("(save-excursion (goto-char 5) (condition-case nil (sleep-for 60) (quit nil)) {woken})")).unwrap();
        assert!(matches!(step, Step::Waiting(Wait::Poll { .. })), "the body's wait parks its turn: {step:?}");
        let before = vm.heap_stats().collections;
        eval_display(&mut vm, &format!("(progn (select-window ex-b) (goto-char 6) {meanwhile} (garbage-collect))")).unwrap();
        assert!(vm.heap_stats().collections > before, "it collected");
        assert_eq!(vm.resume_turn(TurnId(1), Woke::Quit).unwrap(), Step::Done);
        assert_eq!(
            eval_display(&mut vm, "(list (window-point ex-a) (buffer-name (window-buffer ex-a)) (window-point ex-b) (eq ex-b (selected-window)))").as_deref(),
            Ok(expected), "{woken} {meanwhile}");
    }
}
