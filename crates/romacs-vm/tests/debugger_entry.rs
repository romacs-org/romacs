//! When a signal enters the debugger, as eval.c's `maybe_call_debugger` and
//! `call_debugger` do.
use romacs_vm::Vm;
include!("support/eval.rs");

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
