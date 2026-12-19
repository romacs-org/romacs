//! A prompt owns its candidate and preview buffers only until it exits.
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
use romacs_core::{Step, TurnId, Wait, Woke};
include!("support/eval_ok.rs");

#[test]
fn the_next_prompt_can_write_candidates_while_the_previous_caller_waits() {
    let mut vm = gnu_lisp::gnu_lisp(&[]);
    eval(&mut vm, r#"(require 'romacs-complete)
        (setq panel (romacs-complete--candidates-buffer)
              preview (get-buffer-create romacs-complete--preview-buffer))
        (with-current-buffer panel (insert "previous candidates"))"#);
    let read = r#"(progn
        (let ((executing-kbd-macro t) (unread-command-events (list 13))
              (minibuffer-setup-hook (list (lambda ()
                  (with-current-buffer (romacs-complete--candidates-buffer) (erase-buffer))
                  (with-current-buffer preview (insert-image '(image :type svg :file "first.svg") " "))
                  (setq romacs-complete--preview-state t))))
              (minibuffer-exit-hook '(romacs-complete--minibuffer-exit)))
          (setq answer (read-from-minibuffer "Eval: " "1")))
        (condition-case nil (sleep-for 60) (quit nil)))"#;
    let step = vm.run_turn(TurnId(1), read).unwrap();
    assert!(matches!(step, Step::Waiting(Wait::Poll { .. })), "{step:?}");
    assert_eq!(eval(&mut vm, "(list answer (minibuffer-depth) (buffer-size panel) (buffer-size preview))"),
               r#"("1" 0 0 0)"#);
    let update = r#"(progn
        (with-current-buffer (romacs-complete--candidates-buffer) (insert "next"))
        (with-current-buffer preview (insert-image '(image :type svg :file "next.svg") " ")))"#;
    assert_eq!(vm.run_turn(TurnId(2), update).unwrap(), Step::Done);
    assert_eq!(eval(&mut vm, "(list (with-current-buffer panel (buffer-string))
                                   (buffer-size preview) (romacs-turn-claim-throughs))"),
               r#"("next" 1 nil)"#);
    assert_eq!(vm.resume_turn(TurnId(1), Woke::Quit).unwrap(), Step::Done);
}
