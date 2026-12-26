//! data.c `notify_variable_watchers` with Lisp watch functions against pinned
//! GNU: OPERATION set, let, unlet, makunbound and defvaralias, the WHERE
//! buffer, watchers running before the write, a signalling or throwing
//! watcher, watchers that run arbitrary Lisp, and aliases. Then specbind's
//! order (the binding is recorded before its watchers run), an unlet
//! watcher's signal aborting the restore, eval.c's dispatch of plain,
//! localized and forwarded bindings (`set` for a default binding, two
//! notifications for a global forwarded one), one handler-bind call per
//! watcher signal on every write path, a watcher removed by the one before
//! it, and defvar, defconst and the toplevel-value setters. Last, the
//! variables `load` binds, and an unlet watcher's signal after a load.
use romacs_vm::Vm;
include!("support/eval.rs");

fn prelude() -> Vm {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm
}

/// The legacy primitives' Lisp (a watcher of `set` or `makunbound`, a
/// `defalias-fset-function`) runs at its engine's drain, where it may collect,
/// not inside the primitive with collection held.
#[test]
fn a_legacy_primitives_watchers_and_hook_may_collect() {
    let mut vm = prelude();
    vm.eval_source("(progn (defvar wv-lc nil) (add-variable-watcher 'wv-lc (lambda (&rest _) (garbage-collect))) \
        (put 'wv-lh 'defalias-fset-function (lambda (s d) (garbage-collect) (fset s d))))").unwrap();
    for form in ["(set 'wv-lc 1)", "(makunbound 'wv-lc)", "(defalias 'wv-lh 'car)"] {
        let before = vm.heap_stats().collections;
        vm.eval_source(form).unwrap();
        assert!(vm.heap_stats().collections > before, "{form} collected nothing: its Lisp ran with collection held");
    }
}

/// The bootstrap's `emacs-lisp-mode` and `menu-bar-mode` write their variables
/// as `set` does: a watcher runs at the engine's drain, where it may collect.
#[test]
fn bootstrap_mode_writes_watchers_may_collect() {
    let mut vm = Vm::new();
    vm.eval_source("(progn (add-variable-watcher 'major-mode (lambda (&rest _) (garbage-collect))) \
        (add-variable-watcher 'menu-bar-mode (lambda (&rest _) (garbage-collect))))").unwrap();
    for (form, expected) in [("(progn (emacs-lisp-mode) major-mode)", "emacs-lisp-mode"), ("(menu-bar-mode -1)", "nil")] {
        let before = vm.heap_stats().collections;
        assert_eq!(vm.eval_source(form).unwrap().display().unwrap(), expected, "{form}");
        assert!(vm.heap_stats().collections > before, "{form} collected nothing: its watcher ran with collection held");
    }
}

/// A primitive's queued write (`watchers.rs`) differs from GNU's in place in
/// one way Lisp can see: the rest of the primitive has run when its watcher
/// does, so what it did stands if the watcher signals. ledger/divergences VM2-WATCH1.
#[test]
fn a_queued_write_runs_after_the_rest_of_its_primitive() {
    let mut vm = prelude();
    vm.set_collection_floor(1);
    let cases = [
        // The text GNU has not inserted yet when `deactivate-mark' is set.
        (r#"(with-temp-buffer (add-variable-watcher 'deactivate-mark (lambda (_s _n _o _w) (error "No"))) (list (condition-case e (insert "x") (error (car (cdr e)))) (buffer-string)))"#,
         r#"("No" "x")"#),
        // The docstring, set after the alias GNU's watcher would have stopped.
        (r#"(progn (defvar wv-d1 1) (defvar wv-d2 2) (add-variable-watcher 'wv-d1 (lambda (_s _n _o _w) (error "No"))) (list (condition-case e (defvaralias 'wv-d1 'wv-d2 "Doc") (error (car (cdr e)))) (indirect-variable 'wv-d1) (get 'wv-d1 'variable-documentation)))"#,
         r#"("No" wv-d1 "Doc")"#),
    ];
    for (source, expected) in cases {
        assert_eq!(eval_display(&mut vm, source).as_deref(), Ok(expected), "{source}");
    }
}

/// What a watcher's caught signal had done of its handler search went with it:
/// `signal-hook-function` hears the next error a primitive leaves pending too.
#[test]
fn a_caught_watcher_signal_leaves_the_next_error_to_the_signal_hook() {
    let mut vm = prelude();
    let source = r#"(progn
        (defvar wv-hooked 0) (defvar wv-heard nil)
        (add-variable-watcher 'wv-hooked (lambda (&rest _) (error "No")))
        (let ((signal-hook-function (lambda (condition _) (setq wv-heard (cons condition wv-heard)))))
          (condition-case nil (setq wv-hooked 1) (error nil))
          (condition-case nil (require 'wv-no-such-feature) (error nil)))
        wv-heard)"#;
    assert_eq!(eval_display(&mut vm, source).as_deref(), Ok("(file-missing error)"));
}
