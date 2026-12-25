use romacs_vm::Vm;
use std::path::{Path, PathBuf};
#[path = "support/lisp_path.rs"]
mod lisp_path;
#[path = "support/load_steps.rs"]
mod load_steps;
use lisp_path::{library, load_path};
use load_steps::{assert_file_completed, assert_file_stopped_at, assert_first_forms};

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

/// The report of a load of PATH alone, over the prelude.
fn loaded(path: &Path) -> serde_json::Value {
    let mut vm = Vm::new();
    vm.record_load_steps(true);
    vm.install_lisp_prelude().unwrap();
    vm.load_file(path).unwrap();
    vm.load_report()
}

/// The report of a load of byte-run.el.
fn byte_run_loaded() -> serde_json::Value {
    loaded(&library(&PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.."), "byte-run.el"))
}

/// A file `forms.el` of TEXT, in the directory that goes with the answer.
fn forms_file(text: &str) -> (tempfile::TempDir, PathBuf) {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("forms.el");
    std::fs::write(&path, text).unwrap();
    (directory, path)
}

/// Every step of a load that ends early is `ok`: only the forms it left unread
/// tell it from a complete one.
#[test]
#[should_panic(expected = "/byte-run.el: stopped before its end")]
fn a_load_that_ends_a_form_early_is_not_complete() {
    let mut report = byte_run_loaded();
    report["steps"].as_array_mut().unwrap().pop().unwrap();
    assert_file_completed(&report, "/byte-run.el");
}

/// The loader numbers the forms it read, so a form it skips leaves no gap.
#[test]
#[should_panic(expected = "/byte-run.el: skipped a form")]
fn a_load_that_skips_a_form_is_not_complete() {
    let mut report = byte_run_loaded();
    let steps = report["steps"].as_array_mut().unwrap();
    steps.remove(steps.len() / 2);
    for (index, step) in steps.iter_mut().enumerate() {
        step["ordinal"] = (index + 1).into();
    }
    assert_file_completed(&report, "/byte-run.el");
}

/// A form opens wherever the reader finds one, not only at a line's start.
#[test]
#[should_panic(expected = "/forms.el: stopped before its end")]
fn an_indented_last_form_left_unread_is_not_complete() {
    let (_directory, path) = forms_file("(defvar forms-a 1)\n  (defvar forms-b 2)\n");
    let mut report = loaded(&path);
    report["steps"].as_array_mut().unwrap().pop().unwrap();
    assert_file_completed(&report, "/forms.el");
}

/// A line of a string that opens with a parenthesis is no form.
#[test]
fn a_last_form_whose_string_looks_like_a_form_is_complete() {
    let (_directory, path) = forms_file("(defvar forms-a 1) ; (one)\n(defvar forms-b \"two\n(three)\")\n;; (four)\n");
    assert_eq!(assert_file_completed(&loaded(&path), "/forms.el").len(), 2);
}

/// The loader and this check share a reader. One that skips `(b)` for both of
/// them still leaves its text between two forms, or after the last.
fn check_with_a_reader_that_skips_b(text: &str, bytes: &[usize]) {
    let steps: Vec<_> = bytes.iter().enumerate().map(|(index, byte)| serde_json::json!({"ordinal": index + 1, "byte": byte})).collect();
    let skipping = |rest: &str| {
        let from = rest.find("(b)").map_or(0, |at| at + 3);
        rest[from..].find(')').map(|at| from + at + 1)
    };
    assert_first_forms(&steps.iter().collect::<Vec<_>>(), text, "/forms.el", |rest| {
        if rest.starts_with("(a)") { Some(3) } else { skipping(rest) }
    });
}

#[test]
#[should_panic(expected = "/forms.el: skipped a form")]
fn a_form_the_reader_itself_skips_is_found_between_two() {
    check_with_a_reader_that_skips_b("(a) ; one\n  (b)\n(c)\n", &[0, 16]);
}

#[test]
#[should_panic(expected = "/forms.el: a form after the last one read")]
fn a_form_the_reader_itself_skips_is_found_at_the_end() {
    check_with_a_reader_that_skips_b("(a) ; one\n  (b)\n", &[0]);
}
