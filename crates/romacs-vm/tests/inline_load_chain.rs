//! GNU source-only dependency frontier for define-inline.
use romacs_vm::Vm;
use std::path::PathBuf;
#[path = "support/source_only_bootstrap.rs"]
mod source_only_bootstrap;
use source_only_bootstrap::SourceOnlyEmacsLisp;
use source_only_bootstrap::lisp_path::library;
#[path = "support/load_steps.rs"]
mod load_steps;
use load_steps::{assert_file_completed, assert_file_stopped_at};

#[test]
fn inline_dependency_frontier() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let source_only = SourceOnlyEmacsLisp::new(&root);
    let mut vm = Vm::new();
    vm.record_load_steps(true);
    vm.install_lisp_prelude().unwrap();
    vm.set_load_path(&source_only.load_path(&root)).unwrap();
    for file in ["debug-early.el", "byte-run.el", "backquote.el", "subr.el", "keymap.el", "pcase.el", "gv.el", "inline.el"] {
        let result = vm.load_file(&library(&root, file)).map(|_| ());
        println!("{file}: {result:?}");
        assert!(result.is_ok(), "GNU dependency must load: {file}: {result:?}");
    }
    let result = vm.load_file(&library(&root, "ert.el")).map(|_| ());
    println!("ERT: {result:?}");
    let report = vm.load_report();
    for file in ["/inline.el", "/macroexp.el", "/cl-macs.el"] {
        assert_file_completed(&report, file);
    }
    // cl-macs ran to its end, then the failed require around it took its `provide' back.
    assert_eq!(vm.eval_source("(list (fboundp 'cl-typep) (featurep 'cl-macs))").unwrap().display().unwrap(), "(t nil)");
    assert_file_stopped_at(&report, "/cl-lib.el", "(define-minor-mode cl-old-struct-compat-mode", "(void-function define-minor-mode)");
    let failed = assert_file_stopped_at(&report, "/ert.el", "(require 'cl-lib)", "(void-function define-minor-mode)");
    assert_eq!(failed["source"], "(require 'cl-lib)");
    assert_eq!(vm.eval_source("(list (featurep 'inline) (featurep 'macroexp) (car (symbol-function 'define-inline)))").unwrap().display().unwrap(), "(t t macro)");
}
