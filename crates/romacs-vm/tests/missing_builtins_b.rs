//! GNU DEFUNs Romacs lacked, against pinned GNU: memory and load, groups,
//! bytes and characters, hashing, terminals, defconst-1, signal names,
//! coding-system reading and zlib decompression (alloc.c, editfns.c,
//! character.c, fns.c, term.c, terminal.c, dispnew.c, eval.c, process.c,
//! coding.c, decompress.c). Machine-dependent values are compared by shape.
//! Known difference: a failed zlib-decompress-region leaves no undo entry
//! where GNU's unwind records a zero-length insertion and deletion at END.
use romacs_vm::Vm;
include!("support/eval.rs");

/// A build without threads: every process's thread is nil, the only one
/// `set-process-thread` takes, where GNU's is the main thread.
#[test]
fn a_process_has_no_thread() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let value = vm.eval_source("(let ((p (make-pipe-process :name \"t1\"))) (unwind-protect (list (process-thread p) (set-process-thread p nil) (process-thread p) (condition-case e (set-process-thread p 3) (error e))) (delete-process p)))").unwrap();
    assert_eq!(value.display().unwrap(), "(nil nil nil (wrong-type-argument threadp 3))");
}
