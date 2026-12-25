use romacs_vm::Vm;
use std::path::PathBuf;
#[path = "support/source_only_bootstrap.rs"]
mod source_only_bootstrap;
use source_only_bootstrap::SourceOnlyEmacsLisp;
use source_only_bootstrap::lisp_path::library;
#[path = "support/load_steps.rs"]
#[expect(dead_code, reason = "no file it asks about completes")]
mod load_steps;
use load_steps::assert_file_stopped_at;

#[test]
fn mapc_bootstrap_frontiers() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let source_only = SourceOnlyEmacsLisp::new(&root);
    for (target, head) in [("cl-lib.el", "(unless (load \"cl-loaddefs\""), ("ert.el", "(require 'cl-lib)")] {
        let mut vm = Vm::new();
        vm.record_load_steps(true);
        vm.install_lisp_prelude().unwrap();
        vm.set_load_path(&source_only.load_path(&root)).unwrap();
        for file in ["debug-early.el", "byte-run.el", "backquote.el", "subr.el", "keymap.el", "pcase.el", "gv.el"] {
            vm.load_file(&library(&root, file)).unwrap();
        }
        let result = vm.load_file(&library(&root, target)).map(|_| ());
        eprintln!("{target}: {result:?}");
        let report = vm.load_report();
        assert!(result.is_err(), "remeasure if the target completes");
        let blocker = "(void-function define-inline)";
        assert_file_stopped_at(&report, &format!("/{target}"), head, blocker);
        let cause = assert_file_stopped_at(&report, "/cl-macs.el", "(define-inline cl-typep ", blocker);
        assert_eq!(cause["error"], blocker, "cl-macs is where the call fails, not a file that loads it");
    }
}
