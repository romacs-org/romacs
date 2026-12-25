//! Interpreted closure environments on the loadup chain.
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
use gnu_lisp::gnu_lisp;
include!("support/eval_printed.rs");

// VM2-CLOSEQ1: neither mutation nor pair identity reaches an unboxed capture.
const UNBOXED_CAPTURE: &str = r"(let ((y 5))
  (let* ((f (lambda () (1+ y))) (p (assq 'y (aref f 2))))
    (setcdr p 40)
    (list (funcall f) y (eq p (assq 'y (aref f 2))))))";

#[test]
fn an_unboxed_capture_keeps_its_own_binding() {
    let source = format!("(prin1-to-string {UNBOXED_CAPTURE})");
    assert_eq!(eval_printed(&mut gnu_lisp(&[]), &source).as_deref(), Ok("(6 5 nil)"), "VM2-CLOSEQ1");
}
