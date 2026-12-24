//! Keyboard macros and the command loop (prims/keyboard.rs, lisp/vm/keyboard.el)
//! against pinned GNU 32.0.50 in batch: the same cases, evaluated in order in
//! one GNU process and in one VM on GNU's loadup chain, must print the same.
//! Every case binds its keys in a private global map and empties *scratch*.
use romacs_vm::Vm;
use std::path::Path;
include!("support/keyboard_cases.rs");
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
use gnu_lisp::gnu_lisp;

/// Run BODY with a private global map over GNU's, then empty *scratch*.
const PRELUDE: &str = "(defmacro kt-case (&rest body)
  `(let ((kt-map (make-sparse-keymap)))
     (set-keymap-parent kt-map global-map)
     (use-global-map kt-map)
     (unwind-protect (progn ,@body)
       (use-global-map global-map)
       (with-current-buffer \"*scratch*\" (erase-buffer)))))
(defun kt-points (&rest keys)
  (mapcar (lambda (key) (execute-kbd-macro (kbd key)) (point)) keys))
(defvar kt-log nil)
(defun kt-method (key)
  (push (list key input-method-previous-message input-method-use-echo-area input-method-exit-on-first-char
              (this-command-keys-vector))
        kt-log)
  (list key))
(defun kt-log-of (form)
  (setq kt-log nil)
  (let ((value (eval form t))) (list value (reverse kt-log))))
(defun kt-typed (method keys)
  (with-current-buffer \"*scratch*\"
    (activate-input-method method)
    (unwind-protect
        (list current-input-method-title (condition-case e (execute-kbd-macro keys) (t e))
              (buffer-string) (this-command-keys-vector))
      (deactivate-input-method))))";

/// VM2-KBD1: where batch GNU would block for terminal input forever (no
/// unread event, no macro input left, no host keyboard, and nothing that
/// may queue input within `romacs-batch-read-horizon`), Romacs signals
/// `end-of-file`, from the innermost recursive edit when there is one.
#[test]
fn reading_past_the_input_signals_end_of_file() {
    let mut vm = gnu_lisp(&[]);
    vm.eval_source(PRELUDE).unwrap();
    for (source, expected) in [
        ("(condition-case e (read-event) (error e))", "(end-of-file \"Error reading from stdin\")"),
        // Where batch GNU would wait forever, end of input comes within
        // the horizon: a repeating timer that queues nothing, a process
        // that ends without queuing, undo's ten-second boundary timer after
        // an edit, a timer an hour away.  A stray entry in the timer list
        // is not a timer.
        ("(let* ((romacs-batch-read-horizon 0.2) (start (float-time))
                (timer (run-at-time 0 0.05 #'ignore)))
            (prog1 (list (condition-case e (read-event) (error (car e))) (< (- (float-time) start) 1))
              (cancel-timer timer)))",
         "(end-of-file t)"),
        ("(let ((start (float-time)))
            (make-process :name \"kt-quiet\" :command '(\"sh\" \"-c\" \"sleep 0.05\"))
            (list (condition-case e (read-event) (error (car e))) (< (- (float-time) start) 2)))",
         "(end-of-file t)"),
        ("(let ((start (float-time)))
            (with-current-buffer (get-buffer-create \"kt-undo\") (buffer-enable-undo) (insert \"a\"))
            (list (condition-case e (read-event) (error (car e))) (< (- (float-time) start) 0.9)))",
         "(end-of-file t)"),
        ("(let* ((start (float-time)) (timer (run-at-time 3600 nil #'ignore)))
            (prog1 (list (condition-case e (read-event) (error (car e))) (< (- (float-time) start) 0.9))
              (cancel-timer timer)))",
         "(end-of-file t)"),
        ("(let ((timer-list (cons 'not-a-timer timer-list)))
            (condition-case e (read-event) (error (car e))))",
         "end-of-file"),
        // A read idles only while it waits.
        ("(list (condition-case e (read-event) (error (car e))) (current-idle-time)
                (progn (run-at-time 0.05 nil (lambda () (setq unread-command-events (list ?k))))
                       (read-event))
                (current-idle-time))",
         "(end-of-file nil 107 nil)"),
        ("(list (read-event nil nil 0.01) (read-char nil nil 0) (read-char-exclusive nil nil 0))", "(nil nil nil)"),
        ("(let (got) (global-set-key \"r\" (lambda () (interactive) (setq got (list (read-event) (read-event)))))
            (list (condition-case e (execute-kbd-macro \"rx\") (error e)) got))",
         "((end-of-file \"Error reading from stdin\") nil)"),
        // A command's error at the prompt ends the macro; the prompt then has
        // no input left and leaves with end-of-file.
        ("(let (got) (global-set-key \"m\" (lambda () (interactive) (setq got (read-string \"P: \"))))
            (global-set-key \"e\" (lambda () (interactive) (error \"Boom\")))
            (let ((minibuffer-local-map (let ((m (make-sparse-keymap))) (set-keymap-parent m minibuffer-local-map) (define-key m \"e\" (key-binding \"e\")) m)))
              (list (condition-case e (execute-kbd-macro \"mxe\") (error e)) got)))",
         "((end-of-file \"Error reading from stdin\") nil)"),
    ] {
        let printed = vm.eval_source(&format!("(kt-case (prin1-to-string {source}))")).unwrap().display().unwrap();
        let actual: String = serde_json::from_str(&printed).unwrap();
        assert_eq!(actual, expected, "{source}");
    }
}

/// A bare VM runs macros through the command loop's stand-ins for
/// `command-execute` and `undefined` (VM2-KBD1), on its native commands.
/// GNU 32.0.50 -Q --batch, same form: ("aXaXbb" "yo" 0).
#[test]
fn bare_vm_runs_a_macro() {
    let mut vm = Vm::new();
    let printed = vm.eval_source("(list (with-temp-buffer (execute-kbd-macro \"ab\\C-bX\" 2) (buffer-string)) \
        (let ((executing-kbd-macro t) (unread-command-events (list ?y ?o ?\\r))) (read-string \"P: \")) \
        (recursion-depth))").unwrap().display().unwrap();
    assert_eq!(printed, "(\"aXaXbb\" \"yo\" 0)");
}
