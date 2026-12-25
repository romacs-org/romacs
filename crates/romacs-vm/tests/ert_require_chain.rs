use romacs_vm::Vm;
use std::path::{Path, PathBuf};
#[path = "support/lisp_path.rs"]
mod lisp_path;
#[path = "support/load_steps.rs"]
mod load_steps;
use lisp_path::{library, load_path};
use load_steps::{assert_file_completed, assert_file_stopped_at};

#[test]
fn ordered_real_ert_dependency_frontier() {
    // VM2-BCALL1: the source call in easy-mmode.el names the missing
    // macro before evaluating its emacs-lisp-docstring-fill-column argument.
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut vm = Vm::new();
    vm.record_load_steps(true);
    vm.set_load_path(&load_path(&root))
        .unwrap();
    vm.install_lisp_prelude().unwrap();
    load_dependencies(&mut vm, &root);
    assert_eq!(vm.eval_source("(list (featurep 'pcase) (featurep 'gv) (featurep 'easy-mmode) (car (symbol-function 'define-minor-mode)))").unwrap().display().unwrap(), "(t t t macro)");
    let error = vm
        .load_file(&library(&root, "cl-lib.el"))
        .unwrap_err();
    let report = vm.load_report();
    let failed = assert_file_stopped_at(&report, "/cl-lib.el", "(define-minor-mode cl-old-struct-compat-mode", "(void-function bound-and-true-p)");
    assert!(
        error.contains(&format!(" form {}: ", failed["ordinal"])) && error.ends_with("(void-function bound-and-true-p)"),
        "ORDERED_CL_LIB_FRONTIER: {error}"
    );
    // A separate dependency diagnosis, not permission to resume this failed chain.
    let bindings = vm.load_file(&library(&root, "bindings.el"));
    assert!(bindings.is_ok(), "ORDERED_BINDINGS_COMPLETE: {bindings:?}");
    assert_eq!(vm.eval_source("(fboundp 'bound-and-true-p)").unwrap().display().unwrap(), "t");
}

fn load_dependencies(vm: &mut Vm, root: &Path) {
    for name in [
        "debug-early", "byte-run", "backquote", "subr", "keymap",
        "pcase", "gv", "inline", "custom", "easy-mmode",
    ] {
        let file = library(root, &format!("{name}.el"));
        vm.load_file(&file)
            .unwrap_or_else(|e| panic!("ORDERED_LOAD {name}: {e}"));
        assert_file_completed(&vm.load_report(), &format!("/{name}.el"));
    }
}
