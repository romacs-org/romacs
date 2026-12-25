use romacs_vm::Vm;
#[path = "support/lisp_path.rs"]
mod lisp_path;
#[path = "support/load_steps.rs"]
mod load_steps;
use lisp_path::{library, load_path};
use load_steps::{assert_file_completed, assert_file_stopped_at};

#[test]
fn custom_loads_and_files_frontier_is_pinned() {
    // VM2-BCALL1: the source call in easy-mmode.el names the missing
    // macro before evaluating its emacs-lisp-docstring-fill-column argument.
    let root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut vm = Vm::new();
    vm.record_load_steps(true);
    vm.install_lisp_prelude().unwrap();
    vm.set_load_path(&load_path(&root)).unwrap();
    let canonical = |name: &str| library(&root, name).canonicalize().unwrap().to_string_lossy().into_owned();
    for name in ["byte-run.el", "subr.el", "macroexp.el", "pcase.el", "custom.el"] {
        vm.load_file(&library(&root, name)).unwrap_or_else(|error| panic!("CUSTOM_BOOTSTRAP_LOAD_FAILED {name}: {error}"));
        assert_file_completed(&vm.load_report(), &canonical(name));
    }
    assert_eq!(vm.eval_source("(featurep 'custom)").unwrap().display().unwrap(), "t");
    let error = vm.load_file(&library(&root, "files.el")).map(drop).unwrap_err();
    let report = vm.load_report();
    let failed = assert_file_stopped_at(&report, &canonical("files.el"), "(define-minor-mode auto-save-visited-mode", "(void-function bound-and-true-p)");
    assert!(error.contains(&format!(" form {}: ", failed["ordinal"])) && error.ends_with("(void-function bound-and-true-p)"), "CUSTOM_FILES_FRONTIER_MOVED: {error}");
    // A completion pin for custom; an attribution pin, NOT a usability claim,
    // for files. The missing functions are GNU Lisp defined after the form it stops at.
    let result = vm.eval_source("(list (fboundp 'defgroup) (fboundp 'find-file) (fboundp 'find-file-noselect) (fboundp 'read-file-name) (fboundp 'locate-file))").unwrap().display().unwrap();
    eprintln!("CUSTOM_BOOTSTRAP_FUNCTIONS {result}");
    assert_eq!(result, "(t nil nil nil nil)", "CUSTOM_BOOTSTRAP_FRONTIER_FUNCTIONS_MOVED");
}
