//! Advice on what a hash table's test calls (`define-hash-table-test`): it
//! holds from the next lookup, as does taking it off. nadvice.el needs the
//! whole of Lisp, so this is not in `hash_user_tests`.
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
include!("support/eval.rs");

#[test]
fn an_advised_callee_is_used_from_the_next_lookup() {
    let mut vm = gnu_lisp::gnu_lisp(&[]);
    let mut eval = |source: &str| eval_display(&mut vm, source).unwrap();
    eval("(progn (require 'nadvice)
        (defun hua-inner (x) (cdr x)) (defun hua-outer (x) (hua-inner x))
        (define-hash-table-test 'hua-test (lambda (a b) (equal (hua-outer a) (hua-outer b))) (lambda (_) 1))
        (defvar hua-table (make-hash-table :test 'hua-test)) (puthash '(1 . 2) 'found hua-table)
        (defun hua-finds () (list (gethash '(9 . 2) hua-table) (gethash '(1 . 9) hua-table))))");
    let mut wrong = vec![];
    for callee in ["hua-outer", "hua-inner"] {
        for (change, expected) in [
            (format!("(advice-add '{callee} :override #'car)"), "(nil found)"),
            (format!("(advice-remove '{callee} #'car)"), "(found nil)"),
        ] {
            let found = eval(&format!("(progn (hua-finds) (hua-finds) {change} (hua-finds))"));
            if found != expected { wrong.push(format!("{change}: {found}")); }
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}
