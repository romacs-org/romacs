//! Direct GNU-source dependency proof, not a replacement loadup sequence.
//! Normal warm loadup still stops earlier in version.el on system-name.
use romacs_vm::Vm;
use std::path::PathBuf;
#[path = "support/source_only_bootstrap.rs"]
mod source_only_bootstrap;
use source_only_bootstrap::SourceOnlyEmacsLisp;
#[path = "support/load_steps.rs"]
mod load_steps;
use load_steps::{assert_file_completed, assert_file_stopped_at};
use source_only_bootstrap::lisp_path::{library, load_path};

fn prepared(source_only: Option<&SourceOnlyEmacsLisp>) -> (Vm, PathBuf) {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut vm = Vm::new();
    vm.record_load_steps(true);
    vm.install_lisp_prelude().unwrap();
    let path = source_only.map_or_else(|| load_path(&root), |f| f.load_path(&root));
    vm.set_load_path(&path).unwrap();
    for file in [
        "debug-early.el", "byte-run.el",
        "backquote.el", "subr.el", "keymap.el",
        "pcase.el",
    ] {
        vm.load_file(&library(&root, file)).unwrap();
    }
    (vm, root)
}

#[test]
fn real_pcase_allows_real_gv_to_load_completely() {
    let (mut vm, root) = prepared(None);
    let result = vm.load_file(&library(&root, "gv.el")).map(|_| ());
    assert!(result.is_ok(), "GNU gv.el must load after GNU pcase.el: {result:?}");
    assert_eq!(vm.eval_source("(list (featurep 'pcase) (featurep 'gv) (car (symbol-function 'gv-define-expander)) (car (symbol-function 'pcase-defmacro)))").unwrap().display().unwrap(), "(t t macro macro)");
    let report = vm.load_report();
    for file in ["/pcase.el", "/gv.el"] {
        assert_file_completed(&report, file);
    }
}

fn assert_identity_frontier(vm: &mut Vm) {
    assert_eq!(vm.eval_source("(list (fboundp 'cl--block-wrapper) (symbol-function 'cl--block-wrapper) (fboundp 'cl--block-throw) (symbol-function 'cl--block-throw) (fboundp 'identity) (cl--block-wrapper 42))").unwrap().display().unwrap(), "(t identity t throw t 42)");
    let report = vm.load_report();
    let blocker = "(void-function define-inline)";
    assert_file_stopped_at(&report, "/cl-lib.el", "(unless (load \"cl-loaddefs\"", blocker);
    let cause = assert_file_stopped_at(&report, "/cl-macs.el", "(define-inline cl-typep ", blocker);
    assert_eq!(cause["error"], blocker, "cl-macs is where the call fails, not a file that loads it");
}

#[test]
fn real_identity_moves_nested_cl_macs_to_define_inline() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let source_only = SourceOnlyEmacsLisp::new(&root);
    let (mut vm, root) = prepared(Some(&source_only));
    vm.load_file(&library(&root, "gv.el")).unwrap();
    let result = vm.load_file(&library(&root, "cl-lib.el")).map(|_| ());
    assert!(result.is_err(), "remeasure cl-lib if the frontier advances");
    assert_identity_frontier(&mut vm);
}

#[test]
fn real_ert_frontier_after_identity() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let source_only = SourceOnlyEmacsLisp::new(&root);
    let (mut vm, root) = prepared(Some(&source_only));
    vm.load_file(&library(&root, "gv.el")).unwrap();
    let result = vm.load_file(&library(&root, "ert.el")).map(|_| ());
    assert!(result.is_err(), "remeasure ert if the frontier advances");
    assert_identity_frontier(&mut vm);
    let report = vm.load_report();
    let failed = assert_file_stopped_at(&report, "/ert.el", "(require 'cl-lib)", "(void-function define-inline)");
    assert_eq!(failed["source"], "(require 'cl-lib)");
}

#[test]
fn real_pcase_and_gv_allow_real_rx_to_load_completely() {
    let (mut vm, root) = prepared(None);
    vm.load_file(&library(&root, "gv.el")).unwrap();
    vm.load_file(&library(&root, "rx.el")).unwrap();
    assert_eq!(vm.eval_source("(list (featurep 'rx) (fboundp 'rx-to-string))").unwrap().display().unwrap(), "(t t)");
    assert_file_completed(&vm.load_report(), "/rx.el");
}
