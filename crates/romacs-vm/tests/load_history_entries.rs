//! What a load records about its definitions (`LOADHIST_ATTACH`), against
//! pinned GNU, so `symbol-file`, `feature-file` and `unload-feature` read the
//! same `load-history`.
use romacs_vm::Vm;
include!("support/eval.rs");

/// Outside a load: an uninvolved `require` records nothing, the rest attach.
const OUTSIDE: &str = "(let ((current-load-list nil))
  (provide 'lhe-out)
  (require 'lhe-out)
  (let ((after-provide (copy-sequence current-load-list)))
    (setq current-load-list (list \"file\"))
    (require 'lhe-out)
    (list after-provide current-load-list)))";

/// Romacs loads source where GNU loads `.elc`: a `require` an expansion runs
/// is not the file's (loadhist-tests-file-requires), and one `eval-and-compile`
/// keeps is.
#[test]
fn a_compile_time_require_is_not_a_dependency() {
    let dir = std::env::temp_dir().join(format!("romacs-load-history-compile-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = std::fs::canonicalize(&dir).unwrap().join("rt-lhe-compile.el");
    std::fs::write(&path, ";;; -*- lexical-binding: t -*-
(defmacro lhe-now (&rest body) (eval (cons 'progn body) t) nil)
(lhe-now (require 'lhe-dep-a))
(require 'lhe-dep-b)
").unwrap();
    let file = path.to_str().unwrap();
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source("(progn (provide 'lhe-dep-a) (provide 'lhe-dep-b))").unwrap();
    vm.load_file(&path).unwrap();
    let requires = eval_display(&mut vm, &format!(
        "(let ((out nil)) (dolist (x (cdr (assoc {file:?} load-history)) (nreverse out)) (if (eq (car-safe x) 'require) (setq out (cons (cdr x) out)))))")).unwrap();
    std::fs::remove_dir_all(&dir).unwrap();
    assert_eq!(requires, "(lhe-dep-b)");
}
