//! A prompt owns its candidate buffer only until it exits.
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
use romacs_core::{Step, TurnId, Wait, Woke};
include!("support/eval_ok.rs");

#[test]
fn the_next_prompt_can_write_candidates_while_the_previous_caller_waits() {
    let mut vm = gnu_lisp::gnu_lisp(&[]);
    eval(&mut vm, r#"(require 'romacs-complete)
        (setq panel (romacs-complete--candidates-buffer))
        (with-current-buffer panel (insert "previous candidates"))"#);
    let read = r#"(progn
        (let ((executing-kbd-macro t) (unread-command-events (list 13))
              (minibuffer-setup-hook (list (lambda ()
                  (with-current-buffer (romacs-complete--candidates-buffer) (erase-buffer)))))
              (minibuffer-exit-hook '(romacs-complete--minibuffer-exit)))
          (setq answer (read-from-minibuffer "Eval: " "1")))
        (condition-case nil (sleep-for 60) (quit nil)))"#;
    let step = vm.run_turn(TurnId(1), read).unwrap();
    assert!(matches!(step, Step::Waiting(Wait::Poll { .. })), "{step:?}");
    assert_eq!(eval(&mut vm, "(list answer (minibuffer-depth) (buffer-size panel))"), r#"("1" 0 0)"#);
    let update = r#"(with-current-buffer (romacs-complete--candidates-buffer) (insert "next"))"#;
    assert_eq!(vm.run_turn(TurnId(2), update).unwrap(), Step::Done);
    assert_eq!(eval(&mut vm, "(list (with-current-buffer panel (buffer-string)) (romacs-turn-claim-throughs))"),
               r#"("next" nil)"#);
    assert_eq!(vm.resume_turn(TurnId(1), Woke::Quit).unwrap(), Step::Done);
}
