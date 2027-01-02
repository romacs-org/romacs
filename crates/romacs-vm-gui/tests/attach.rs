//! Attachments' Lisp (lisp/ui/romacs-attach.el, attachments.md stage A1) in a
//! `--loadup` session with a window system: items sniffed without decoding,
//! plans, the pure list operations, the tray's cached string and batch
//! insertion, edit mode, drafts reconciliation and preparation through the
//! helper (tests/romacs-attach-test.el).
#[path = "support/output.rs"]
mod output;
use output::printed;
#[path = "support/evaluator.rs"]
mod evaluator;
use evaluator::on_evaluator;
use crate::test_world::displayed;
#[path = "support/ert.rs"]
mod ert;

/// The helper, another package's binary, as the workspace built it beside this test.
fn helper() -> std::path::PathBuf {
    let test = std::env::current_exe().unwrap();
    let tool = test.ancestors().nth(2).unwrap().join("romacs-attach-tool");
    assert!(tool.is_file(), "no {}; fix: build it in this profile: cargo build -p romacs-attach --bins", tool.display());
    tool
}

#[test]
fn romacs_attach_lisp_tests_pass() {
    let tool = helper();
    let failures = on_evaluator(move || {
        let mut vm = displayed("attach");
        assert!(vm.open_display());
        printed(&mut vm, &format!("(setq romacs-attach-test-helper \"{}\")", tool.display()));
        ert::failures(&mut vm, "crates/romacs-vm-gui/tests/romacs-attach-test.el")
    });
    assert_eq!(failures, "nil");
}
