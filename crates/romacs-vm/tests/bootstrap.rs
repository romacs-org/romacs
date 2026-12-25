use romacs_vm::Vm;
use std::path::PathBuf;
#[path = "support/lisp_path.rs"]
mod lisp_path;
use lisp_path::{library, load_path};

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
    let report = vm.load_report();
    let steps: Vec<_> = report["steps"].as_array().unwrap().iter()
        .filter(|step| step["file"] == path.to_string_lossy().as_ref()).collect();
    // RATCHET: every definition loads. Form 49, the last before the
    // `provide`, is `(eval-when-compile (add-hook ...))`, which the file's
    // own expander, live since form 48, evaluates: add-hook is subr.el's.
    let (frontier, defined) = steps.split_last().unwrap();
    assert_eq!(defined.len(), 48, "{failure}");
    assert!(defined.iter().all(|step| step["status"] == "ok"), "{failure}");
    assert_eq!(frontier["ordinal"], 49, "{failure}");
    assert!(frontier["error"].as_str().is_some_and(|error| error.contains("(void-function add-hook)")), "{failure}");
}
