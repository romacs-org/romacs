use romacs_vm::Vm;
use std::path::PathBuf;
#[path = "support/lisp_path.rs"]
mod lisp_path;
#[path = "support/load_steps.rs"]
mod load_steps;
use lisp_path::{library, load_path};
use load_steps::{assert_file_completed, assert_file_stopped_at};

/// loadup.el loads byte-run.el ahead of macroexp.el, over the prelude.
#[test]
fn macroexp_loads_over_byte_run_up_to_its_startup_hook() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let path = library(&root, "macroexp.el").canonicalize().unwrap();
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.set_load_path(&load_path(&root)).unwrap();
    vm.load_file(&library(&root, "byte-run.el")).unwrap();
    vm.record_load_steps(true);
    let failure = vm.load_file(&path).unwrap_err();
    // Every definition loads. The last form before the `provide` hands
    // `add-hook', which is subr.el's, to the file's own expander, live by then.
    assert_file_stopped_at(&vm.load_report(), &path.to_string_lossy(), "(eval-when-compile\n  (add-hook 'emacs-startup-hook", "(void-function add-hook)");
    assert!(failure.contains("(void-function add-hook)"), "{failure}");
    assert_eq!(vm.eval_source("(list (fboundp 'macroexpand-all) (fboundp 'internal-macroexpand-for-load) (featurep 'macroexp))").unwrap().display().unwrap(), "(t t nil)");
}

/// Every step of a load that ends early is `ok`: only the forms it left unread
/// tell it from a complete one.
#[test]
#[should_panic(expected = "/byte-run.el: stopped before its end")]
fn a_load_that_ends_a_form_early_is_not_complete() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut vm = Vm::new();
    vm.record_load_steps(true);
    vm.install_lisp_prelude().unwrap();
    vm.load_file(&library(&root, "byte-run.el")).unwrap();
    let mut report = vm.load_report();
    report["steps"].as_array_mut().unwrap().pop().unwrap();
    assert_file_completed(&report, "/byte-run.el");
}
