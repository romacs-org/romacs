//! A second turn must leave the parked writer's next insertion alone.
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
use romacs_core::{ClaimKey, Step, TurnId, Wait, Woke};
use romacs_vm::Vm;
include!("support/eval_ok.rs");

const OWNER: TurnId = TurnId(1);
const PEER: TurnId = TurnId(2);
const VIEW: &str = r#"(with-current-buffer "held" (list (buffer-string) (point) (point-min) (point-max)))"#;

fn writer(setup: &str) -> Vm {
    let mut vm = gnu_lisp::gnu_lisp(&[]);
    eval(&mut vm, r#"(switch-to-buffer (get-buffer-create "held"))"#);
    // Catch the explicit wake so no wall clock delay controls the handoff.
    let form = format!(r#"(progn (insert "abcd") (goto-char 3) {setup}
        (condition-case nil (sleep-for 60) (quit nil)) (insert "!"))"#);
    let step = vm.run_turn(OWNER, &form).unwrap();
    assert!(matches!(step, Step::Waiting(Wait::Poll { .. })), "{step:?}");
    vm
}

#[track_caller]
fn handoff(vm: &mut Vm, peer: &str, inserted: &str) {
    let before = eval(vm, VIEW);
    let step = vm.run_turn(PEER, peer).unwrap();
    let Step::Waiting(Wait::Claim(key @ ClaimKey::Buffer(_))) = step else {
        panic!("{peer} bypassed the writer: {step:?}");
    };
    assert_eq!(eval(vm, VIEW), before, "{peer} changed the buffer before waiting");
    assert!(vm.take_handed_turns().is_empty());
    eval(vm, "(garbage-collect)");
    assert_eq!(vm.resume_turn(OWNER, Woke::Quit).unwrap(), Step::Done);
    assert_eq!(eval(vm, VIEW), inserted);
    assert_eq!(vm.take_handed_turns(), [(PEER, key)]);
    assert_eq!(vm.resume_turn(PEER, Woke::Claimed(key)).unwrap(), Step::Done);
    assert_eq!(eval(vm, "(romacs-turn-claim-throughs)"), "nil");
}

#[test]
fn selected_window_claims_its_buffer_and_retries_with_the_moved_marker() {
    let mut vm = writer("(setq target (copy-marker 4))");
    handoff(&mut vm, r#"(with-current-buffer (get-buffer-create "other")
        (setq result (set-window-point nil target)))"#, r#"("ab!cd" 4 1 6)"#);
    assert_eq!(eval(&mut vm, "(list result (window-point) (point))"), "(5 5 5)");
}

#[test]
fn selection_waits_but_an_unselected_marker_and_unchanged_point_do_not() {
    let split = "(setq other (split-window) original (selected-window))";
    let frame = "(setq original (selected-window)
                       child (romacs--create-frame `((parent-frame . ,(selected-frame)) (width . 30) (height . 8)))
                       other (frame-selected-window child))
                 (set-window-buffer other (current-buffer))";
    for (setup, select) in [
        (split, "(select-window other)"),
        (split, "(set-frame-selected-window nil other)"),
        (frame, "(select-frame child)"),
    ] {
        let mut vm = writer(setup);
        let noop = "(progn (widen) (narrow-to-region 1 5) (set-window-point nil 3) (set-window-point other 1))";
        assert_eq!(vm.run_turn(TurnId(3), noop).unwrap(), Step::Done);
        handoff(&mut vm, select, r#"("ab!cd" 4 1 6)"#);
        assert_eq!(eval(&mut vm, "(list (eq other (selected-window)) (point) (window-point original))"), "(t 1 4)");
    }
}

#[test]
fn selecting_a_fresh_frame_leaves_the_parked_writers_point_alone() {
    let mut vm = writer("(setq original (selected-window)) (narrow-to-region 2 4)");
    let peer = "(progn
        (setq child (romacs--create-frame `((parent-frame . ,(selected-frame)) (width . 30) (height . 8)))
              other (frame-selected-window child)
              initial (list (window-point other) (window-old-point other)))
        (select-frame child t))";
    assert_eq!(vm.run_turn(PEER, peer).unwrap(), Step::Done);
    let windows = "(list (eq child (selected-frame)) (eq other (selected-window))
                         (eq (window-buffer original) (window-buffer other))
                         (window-point original) (window-point other))";
    assert_eq!(eval(&mut vm, "(list initial (romacs-turn-claim-throughs))"), "((3 3) nil)");
    assert_eq!(eval(&mut vm, windows), "(t t t 3 3)");
    assert_eq!(eval(&mut vm, VIEW), r#"("bc" 3 2 4)"#);
    assert_eq!(vm.resume_turn(OWNER, Woke::Quit).unwrap(), Step::Done);
    // The writer advances in its own window, then selection returns to the child.
    assert_eq!(eval(&mut vm, windows), "(t t t 4 3)");
    assert_eq!(eval(&mut vm, VIEW), r#"("b!c" 3 2 5)"#);
}

#[test]
fn echo_frame_setup_outside_a_turn_preserves_the_parked_point() {
    let mut vm = writer("nil");
    // Echo display runs outside a turn while save waits. The toast's
    // make-frame briefly selects the child before installing its buffer.
    let setup = "(let* ((root (selected-frame))
                        (child (romacs--create-frame
                                `((parent-frame . ,root) (minibuffer . ,(minibuffer-window root))
                                  (visibility . nil) (width . 30) (height . 8)))))
                   (normal-erase-is-backspace-setup-frame child)
                   (list (eq root (selected-frame)) (point) (romacs-turn-claim-throughs)))";
    assert_eq!(eval(&mut vm, setup), "(t 3 nil)");
    assert_eq!(vm.resume_turn(OWNER, Woke::Quit).unwrap(), Step::Done);
    assert_eq!(eval(&mut vm, VIEW), r#"("ab!cd" 4 1 6)"#);
}

#[test]
fn invalid_narrowing_signals_with_original_arguments_before_claiming() {
    let mut vm = writer("(narrow-to-region 2 4)");
    let peer = "(let ((m (point-marker)))
        (setq result
              (list (condition-case e (narrow-to-region 0 2) (error e))
                    (condition-case e (narrow-to-region 6 1) (error e))
                    (condition-case e (narrow-to-region m 0)
                      (args-out-of-range (eq m (cadr e))))
                    (condition-case e (narrow-to-region 1 100000000000000000000) (error e))
                    (point-min) (point-max) (point))))";
    assert_eq!(vm.run_turn(PEER, peer).unwrap(), Step::Done);
    assert_eq!(eval(&mut vm, "result"),
        "((args-out-of-range 0 2) (args-out-of-range 6 1) t (args-out-of-range 1 100000000000000000000) 2 4 3)");
    assert_eq!(vm.resume_turn(OWNER, Woke::Quit).unwrap(), Step::Done);
}

#[test]
fn narrowing_waits_even_when_only_the_bounds_change() {
    for (bounds, expected) in [("2 1", r#"("a" 2 1 2)"#), ("2 4", r#"("b!" 4 2 4)"#)] {
        let mut vm = writer("nil");
        handoff(&mut vm, &format!("(narrow-to-region {bounds})"), r#"("ab!cd" 4 1 6)"#);
        assert_eq!(eval(&mut vm, VIEW), expected);
    }
}

#[test]
fn widen_and_erase_wait_before_changing_the_accessible_region() {
    for (op, expected) in [("(widen)", r#"("ab!cd" 4 1 6)"#), ("(erase-buffer)", r#"("" 1 1 1)"#)] {
        let mut vm = writer("(narrow-to-region 2 4)");
        handoff(&mut vm, op, r#"("b!c" 4 2 5)"#);
        assert_eq!(eval(&mut vm, VIEW), expected);
    }
}

#[test]
fn cancelling_a_labeled_widen_keeps_the_label_and_bounds() {
    let mut vm = writer("(internal--labeled-narrow-to-region 2 4 'held)");
    let step = vm.run_turn(PEER, "(condition-case nil (internal--labeled-widen 'held) (quit nil))").unwrap();
    assert!(matches!(step, Step::Waiting(Wait::Claim(ClaimKey::Buffer(_)))), "{step:?}");
    assert_eq!(vm.resume_turn(PEER, Woke::Quit).unwrap(), Step::Done);
    assert_eq!(vm.resume_turn(OWNER, Woke::Quit).unwrap(), Step::Done);
    assert!(vm.take_handed_turns().is_empty());
    eval(&mut vm, "(widen)");
    assert_eq!(eval(&mut vm, VIEW), r#"("b!c" 4 2 5)"#);
    eval(&mut vm, "(internal--labeled-widen 'held)");
    assert_eq!(eval(&mut vm, VIEW), r#"("ab!cd" 4 1 6)"#);
}

#[test]
fn delete_char_claims_before_calling_lisp_to_amalgamate_undo() {
    let mut vm = writer("(setq seen nil) (fset 'undo-auto-amalgamate (lambda () (push (point) seen)))");
    handoff(&mut vm, "(delete-char 1)", r#"("ab!cd" 4 1 6)"#);
    assert_eq!(eval(&mut vm, "(list seen (buffer-string))"), r#"((4) "ab!d")"#);
}
