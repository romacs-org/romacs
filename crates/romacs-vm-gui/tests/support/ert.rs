//! ERT tests that need a session `tools/test-ert` cannot give, a graphical one
//! or one with the whole startup chain, run in the session a Rust test made.
use super::output::printed;

/// Every test that did not pass, as "NAME: CONDITION".
const FAILURES: &str = r#"(let ((tests (ert--stats-tests (ert-run-tests-batch t))) (failures nil))
  (when (zerop (length tests)) (error "No ERT tests ran"))
  (dolist (test (append tests nil) (nreverse failures))
    (let ((result (ert-test-most-recent-result test)))
      (unless (ert-test-passed-p result)
        (push (format "%S: %S" (ert-test-name test)
                      (if (ert-test-result-with-condition-p result)
                          (ert-test-result-with-condition-condition result)
                        (type-of result)))
              failures)))))"#;

/// Load FILE, named from the repository's root, and run its ERT tests in VM:
/// "nil", or each test that did not pass and why. A skipped test did not.
pub fn failures(vm: &mut romacs_vm::Vm, file: &str) -> String {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..").join(file);
    vm.load_file(&path).unwrap_or_else(|e| panic!("{file}: {e}"));
    printed(vm, FAILURES)
}
