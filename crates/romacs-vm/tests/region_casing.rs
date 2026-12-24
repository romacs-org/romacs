use romacs_vm::Vm;
include!("support/eval.rs");

#[path = "support/gnu_batch.rs"]
mod gnu_batch;
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;

/// What the buffer cannot hold: a table casing 中 to a five-byte code. The
/// edit loop cases the characters before it, then refuses (pinned GNU stores
/// it; Romacs's text cannot yet).
#[test]
fn region_casing_to_an_unstorable_character_refuses_where_it_meets_it() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let got = vm.eval_source("(prin1-to-string (with-temp-buffer (let* ((up (char-table-extra-slot (current-case-table) 0)) (old (aref up 20013))) \
        (unwind-protect (progn (aset up 20013 #x200000) (insert (string ?a ?b 20013 ?c ?d)) \
          (list (condition-case e (upcase-region 1 (point-max)) (error (car e))) (append (buffer-string) nil))) \
        (aset up 20013 old)))))").unwrap().display().unwrap();
    assert_eq!(got, "\"(error (65 66 20013 99 100))\"");
}

/// A before-change hook that empties an undo-disabled buffer leaves an empty
/// range: the casing changes nothing and signals nothing.
#[test]
fn region_casing_of_a_range_a_hook_emptied_changes_nothing() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let got = vm.eval_source("(prin1-to-string (with-temp-buffer (setq buffer-undo-list t) (insert \"hello world\") \
        (let ((before-change-functions (list (lambda (b e) (delete-region 1 (point-max)))))) \
          (list (condition-case e (upcase-region 5 9) (error (car e))) (buffer-string)))))").unwrap().display().unwrap();
    assert_eq!(got, "\"(nil \\\"\\\")\"");
}
