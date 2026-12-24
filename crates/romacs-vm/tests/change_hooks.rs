//! Text-property primitives' change hooks and undo entries against pinned
//! GNU (insdel.c, textprop.c, undo.c): hook order, arguments and bindings,
//! character modification hooks, no-op edits, inhibited and failing hooks,
//! other buffers, strings, read-only text, the undo switches and boundaries.
use romacs_vm::Vm;
include!("support/eval.rs");

/// The calls a form enters when run COUNT times, less the loop's own.
fn calls(vm: &mut Vm, form: &str, count: usize) -> usize {
    let mut run = |body: &str| {
        let before = vm.calls_entered();
        vm.eval_source(&format!("(let ((n {count})) (while (> n 0) {body} (setq n (1- n))))")).unwrap();
        vm.calls_entered() - before
    };
    let empty = run("nil");
    run(form) - empty
}

/// Every keystroke that inserts runs the before- and after-change hooks.
/// With one function on each hook an insertion enters 4 calls: the
/// primitive, the two hooks, and the native activation that binds
/// `inhibit-modification-hooks` around the before hook (prims/change.rs);
/// the after hook runs in the primitive's own. Its Lisp wrapper entered 25.
#[test]
fn an_insertion_with_change_hooks_enters_few_calls() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source("(progn (set-buffer (get-buffer-create \"change-calls\")) (setq buffer-undo-list t)
      (defun change-calls-before (_b _e) nil) (defun change-calls-after (_b _e _l) nil)
      (set (make-local-variable 'before-change-functions) (list 'change-calls-before))
      (set (make-local-variable 'after-change-functions) (list 'change-calls-after))
      (insert \"warm\"))").unwrap();
    assert_eq!(calls(&mut vm, "(insert \"a\")", 100), 400);
}
