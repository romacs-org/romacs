use romacs_vm::Vm;
use std::path::PathBuf;
include!("support/eval.rs");
#[path = "support/source_only_bootstrap.rs"]
mod source_only_bootstrap;
use source_only_bootstrap::SourceOnlyEmacsLisp;
use source_only_bootstrap::lisp_path::library;
#[path = "support/load_steps.rs"]
mod load_steps;
use load_steps::{assert_file_completed, assert_file_stopped_at};

#[test]
fn subrp_distinguishes_subrs_from_other_objects() {
    let mut vm = Vm::new();
    for (form, expected) in [
        ("(subrp (symbol-function 'car))", "t"),
        ("(subrp nil)", "nil"),
        ("(subrp t)", "nil"),
        ("(subrp 'car)", "nil"),
        ("(subrp (lambda (x) x))", "nil"),
        ("(subrp '(lambda (x) x))", "nil"),
        ("(subrp 42)", "nil"),
        ("(subrp 1.5)", "nil"),
        ("(subrp '(a . b))", "nil"),
        ("(subrp [a 1])", "nil"),
        ("(subrp \"text\")", "nil"),
        ("(subrp (unibyte-string 255))", "nil"),
        ("(subrp (make-hash-table))", "nil"),
        ("(subrp (standard-syntax-table))", "nil"),
        ("(subrp (make-marker))", "nil"),
        ("(subrp (current-buffer))", "nil"),
        ("(subrp (selected-window))", "nil"),
        ("(subrp (make-overlay 1 1))", "nil"),
        (
            "(subrp (car (read-from-string \"#x10000000000000000000000000000\")))",
            "nil",
        ),
        ("(funcall 'subrp (symbol-function 'car))", "t"),
        ("(list (fboundp 'subrp) (functionp 'subrp))", "(t t)"),
    ] {
        let actual = eval_display(&mut vm, form);
        assert_eq!(actual, Ok(expected.into()), "subrp kind assertion: {form}");
    }
}

#[test]
fn measure_subrp_chain_frontier() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let source_only = SourceOnlyEmacsLisp::new(&root);
    let mut vm = Vm::new();
    vm.record_load_steps(true);
    vm.install_lisp_prelude().unwrap();
    vm.set_load_path(&source_only.load_path(&root))
        .unwrap();
    for file in [
        "debug-early.el",
        "byte-run.el",
        "backquote.el",
        "subr.el",
        "keymap.el",
        "pcase.el",
        "gv.el",
        "inline.el",
    ] {
        vm.load_file(&library(&root, file)).unwrap();
    }
    let result = vm
        .load_file(&library(&root, "ert.el"))
        .map(|_| ());
    assert!(result.is_err(), "remeasure if ERT loads");
    let report = vm.load_report();
    assert_file_completed(&report, "/cl-macs.el");
    // cl-macs ran to its end, then the failed require around it took its `provide' back.
    assert_eq!(vm.eval_source("(list (fboundp 'cl-typep) (featurep 'cl-macs))").unwrap().display().unwrap(), "(t nil)");
    assert_file_stopped_at(&report, "/cl-lib.el", "(define-minor-mode cl-old-struct-compat-mode", "(void-function define-minor-mode)");
    let failed = assert_file_stopped_at(&report, "/ert.el", "(require 'cl-lib)", "(void-function define-minor-mode)");
    assert_eq!(failed["source"], "(require 'cl-lib)");
}
