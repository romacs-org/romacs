//! What a macro's body signals, throws or quits while it expands meets the
//! handlers GNU's would, against pinned GNU batch. `eval' interprets, so a
//! macro call expands when evaluation reaches it, inside the handlers
//! around it there; `load' expands each top-level form first
//! (macroexp.el `internal-macroexpand-for-load'), so an error there is
//! "Eager macro-expansion failure" and a quit passes as it is. Romacs
//! expands `eval''s macro calls as it compiles and defers only an
//! expansion that fails to its reach (ledger/divergences VM2-EVAL-EXPAND1).
#[path = "support/gnu_ert_vm.rs"]
mod gnu_ert_vm;
include!("support/eval_printed.rs");

const MACROS: &str = r#"(progn
  (defvar rt-log nil)
  (defmacro rt-m () (error "boom"))
  (defmacro rt-t () (throw 'rt-tag 7))
  (defmacro rt-u () (unwind-protect (error "uw") (push 'cleanup rt-log)))
  (defmacro rt-s () (signal 'quit nil))
  (defmacro rt-a () (/ 1 0))
  (defmacro rt-hb () (catch 'done (handler-bind-1 (lambda () (error "boom")) 'error (lambda (_) (throw 'done 7))))))"#;

/// A macro whose expansion fails runs once while `eval` compiles the form,
/// then again at its reach, inside the handler (VM2-EVAL-EXPAND1): its
/// cleanup is pushed twice, the first before the form's own body runs,
/// where pinned GNU gives (handled (body cleanup (caught (error "uw")))).
#[test]
fn a_failing_expansion_runs_again_at_its_reach() {
    let mut vm = gnu_ert_vm::bootstrapped();
    vm.eval_source(MACROS).unwrap();
    let form = "(progn (setq rt-log nil) (eval '(list (condition-case e (progn (push 'body rt-log) (rt-u)) (error (push (list 'caught e) rt-log) 'handled)) (reverse rt-log)) t))";
    let actual = eval_printed(&mut vm, &format!("(prin1-to-string {form})")).unwrap();
    assert_eq!(actual, r#"(handled (cleanup body cleanup (caught (error "uw"))))"#);
}

/// A fresh quit leaving the cleanup is the wait's next key, even though
/// the saved exit also came from C-g.
#[test]
fn a_fresh_quit_in_cleanup_remains_a_quit() {
    let mut vm = gnu_ert_vm::bootstrapped();
    vm.enter_busy();
    vm.eval_source("(defmacro rt-fresh ()
        (unwind-protect (progn (setq quit-flag t) (while t))
          (catch 'cleanup (throw 'cleanup nil))
          (setq quit-flag t) (while t)))").unwrap();
    assert!(vm.eval_as_wait("(eval '(list (rt-fresh)) t)").unwrap().is_none());
    assert!(vm.take_quit_key());
    assert!(!vm.take_quit_key());
}

/// Catching the replacement ends the interrupted exit. A later error
/// still retries the expansion at its reach (VM2-EVAL-EXPAND1).
#[test]
fn a_caught_cleanup_error_leaves_a_later_failure_retryable() {
    let mut vm = gnu_ert_vm::bootstrapped();
    vm.enter_busy();
    vm.eval_source(r#"(defvar rt-runs 0)
      (defmacro rt-retry ()
        (setq rt-runs (1+ rt-runs))
        (condition-case nil
            (unwind-protect (progn (setq quit-flag t) (while t))
              (catch 'cleanup (throw 'cleanup nil))
              (error "cleanup failed"))
          (error nil))
        (error "ordinary"))"#).unwrap();
    let form = "(list (condition-case e (eval '(list (rt-retry)) t) (error e)) rt-runs)";
    assert_eq!(eval_display(&mut vm, form).as_deref(), Ok(r#"((error "ordinary") 2)"#));
    assert!(!vm.take_quit_key());
}

/// A function `eval` defines compiles at its first call, expanding each
/// macro call in its body then and keeping the expansion: 1000 calls
/// expand it once (VM2-EVAL-EXPAND1; GNU's interpreter expands it at every
/// call), so a call costs what a loaded function's does.
#[test]
fn an_eval_defined_function_expands_each_call_site_once() {
    let mut vm = gnu_ert_vm::bootstrapped();
    let source = "(progn (defvar rt-count 0)
      (defmacro rt-counted (x) (setq rt-count (1+ rt-count)) `(+ ,x 1))
      (eval '(defun rt-h (x) (when x (rt-counted x))) t)
      (let ((defined rt-count))
        (dotimes (i 1000) (rt-h i))
        (list defined rt-count (rt-h 41))))";
    assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), "(0 1 42)");
}
