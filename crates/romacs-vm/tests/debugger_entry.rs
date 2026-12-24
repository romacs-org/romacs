//! When a signal enters the debugger, against pinned GNU's eval.c
//! `signal_or_quit`, `maybe_call_debugger` and `call_debugger`: only with
//! `debug-on-signal`, no catching handler, or a clause listing `debug`;
//! as `debug-on-error`, `debug-on-quit`, `debug-ignored-errors` and
//! `inhibit-debugger` say; once per input event; for errors raised by
//! primitives as by `signal`; and with the debugger's escape replacing the
//! error's. `debugger` is a recorder, so neither engine's debug.el runs.
use romacs_vm::Vm;
use std::fmt::Write as _;
include!("support/eval_printed.rs");

const SETUP: &str = r"(progn
  (defvar t-log nil)
  (defun t-record (&rest args)
    (push (list args inhibit-debugger debugger-may-continue debug-on-next-call) t-log)
    nil)
  (defun t-run (thunk)
    (setq t-log nil internal-when-entered-debugger -1)
    (let ((value (condition-case e (let ((debugger #'t-record) (debug-ignored-errors nil)) (funcall thunk))
                   (t (list 'escaped e)))))
      (list value (reverse t-log)))))";

fn wrap(case: &str) -> String {
    format!("(let ((print-escape-newlines t)) (prin1-to-string (t-run {case})))")
}

fn romacs(setup: &[&str], cases: &[&str]) -> Vec<String> {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    for form in setup {
        vm.eval_source(form).unwrap();
    }
    cases.iter().map(|case| {
        eval_printed(&mut vm, &wrap(case)).unwrap_or_else(|error| format!("VM error: {error}"))
    }).collect()
}

// The call boundary's hooks, against GNU byte-code (bytecode.c's call
// opcode and Ffuncall): `debug-on-next-call' stops the next Lisp call with
// `(lambda)' and flags it debug-on-exit; a flagged call that returns gives
// the debugger `(exit VALUE)' and returns its value; one that a throw or an
// error ends gives it nothing, and leaves no flag behind. GNU compiles the
// functions, as Romacs's evaluator always does.
const HOOK_SETUP: &str = r"(progn
  (defun h-target (n) (* n 2))
  (defun h-throw () (throw 'h-out 'thrown))
  (defun h-error () (car 1))
  (defun h-flagged () (backtrace-debug 0 t 'h-flagged) 5)
  (defun h-unflagged () (backtrace-debug 0 t 'h-unflagged) (backtrace-debug 0 nil 'h-unflagged) 6)
  (defun h-let () (let ((debug-on-next-call t)) (h-target 3)))
  (defun h-quoted () (setq debug-on-next-call t) (prog1 (funcall '(lambda () 42)) (setq debug-on-next-call nil)))
  (defun h-plain (n) (if (> n 0) (h-plain (1- n)) (h-target 1)))
  (defun h-armed (n) (if (> n 0) (h-armed (1- n)) (setq debug-on-next-call t) (prog1 (h-target 1) (setq debug-on-next-call nil))))
  (defun h-limit () (let ((max-lisp-eval-depth 200) (n 0))
    (while (condition-case nil (progn (h-plain n) t) (error nil)) (setq n (1+ n)))
    (h-armed (1- n))))
  (defun h-next (thunk) (setq debug-on-next-call t) (prog1 (funcall thunk) (setq debug-on-next-call nil)))
  (defun h-exit-recorder (&rest args)
    (push (list args inhibit-debugger debugger-may-continue debug-on-next-call) t-log)
    (if (eq (car args) 'exit) (list 'replaced (car (cdr args))) nil))
  (defun h-rearm-recorder (&rest args)
    (push (list args inhibit-debugger debugger-may-continue debug-on-next-call) t-log)
    (when (eq (car args) 'error) (setq debug-on-next-call t) (h-target 5) (setq debug-on-next-call nil))
    nil)
  (mapc #'byte-compile '(h-rearm-recorder h-target h-throw h-error h-flagged h-unflagged h-let h-quoted h-plain h-armed h-limit h-next h-exit-recorder)))";

// The helper that tests whether to call the debugger (`romacs--call-debugger-p')
// broken or missing: its failure enters no debugger, so it cannot call the
// helper again (romacs#440, where each failure re-entered it until the native
// stack overflowed and the process aborted). The failure replaces the error,
// once, and the handler takes it; a missing helper calls no debugger.
const BROKEN_HELPERS: &[(&str, &str)] = &[
    // A macro's load fails as its call compiles: the file-missing error
    // reaches the handler as an `error' whose message prints it.
    ("(autoload 'romacs--call-debugger-p \"t-missing-helper\" nil nil 'macro)", "(handled error nil)"),
    ("(autoload 'romacs--call-debugger-p \"t-missing-helper\")", "(handled file-missing nil)"),
    ("(fset 'romacs--call-debugger-p 42)", "(handled invalid-function nil)"),
    ("(fset 'romacs--call-debugger-p (lambda (&rest _) (error \"broken helper\")))", "(handled error nil)"),
    ("(fmakunbound 'romacs--call-debugger-p)", "(handled wrong-type-argument nil)"),
    // Restored, the helper calls the debugger again.
    ("(fset 'romacs--call-debugger-p t-helper)", "(handled wrong-type-argument t)"),
];

#[test]
fn a_broken_debugger_helper_fails_once_and_the_handler_runs() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source("(progn (defvar t-helper (symbol-function 'romacs--call-debugger-p)) (defvar t-debugged nil))").unwrap();
    for (breaking, expected) in BROKEN_HELPERS {
        let case = format!(
            "(progn (setq t-debugged nil internal-when-entered-debugger -1) (fmakunbound 'romacs--call-debugger-p) {breaking}
               (let ((debug-on-error t) (debug-ignored-errors nil) (debugger (lambda (&rest _) (setq t-debugged t) nil)))
                 (prog1 (list 'handled (condition-case e (car 1) ((debug error) (car e))) t-debugged)
                   (fset 'romacs--call-debugger-p t-helper))))");
        let got = eval_display(&mut vm, &case).unwrap_or_else(|error| format!("VM error: {error}"));
        assert_eq!(&got, expected, "{breaking}");
    }
}
