//! The three-tier primitive GC boundary (PRIMITIVE-DOCTRINE section 3).
//!
//! T1: a leaf body cannot reach the running VM (compile-fail probe below).
//! T2: a callback primitive's saved Values live in a traced continuation frame
//!     and are forwarded by collections that run inside the callback.
//! T3: a loop that calls Lisp is Lisp (`../../lisp/vm/prelude.el`), so its state
//!     is registers of ordinary traced frames.
use romacs_vm::Vm;
use std::path::Path;
use std::process::Command;
include!("support/eval.rs");
use self::eval_display as eval;

fn collecting_vm() -> Vm {
    let mut vm = Vm::new();
    vm.set_collection_floor(1);
    vm
}

// Each callback runs past the 10,000-step budget, so the engine reaches a wait
// point inside it and, at collection floor 1, collects and compacts. The
// leading garbage puts every list built afterwards in a region that moves.
const CHURN: &str = "(let ((i 0)) (while (< i 12000) (setq i (1+ i)) (cons i i)))";
const GARBAGE: &str = "(let ((i 0)) (while (< i 3000) (setq i (1+ i)) (cons i i)))";

#[test]
fn t3_prelude_loops_call_lisp_and_survive_collections() {
    let mut vm = collecting_vm();
    // Read at run time, so a missing prelude is a failed assertion below.
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../lisp/vm/prelude.el");
    let prelude = std::fs::read_to_string(path).unwrap_or_default();
    assert!(prelude.contains("(defun mapcar "), "../../lisp/vm/prelude.el must define mapcar");
    vm.eval_source(&prelude).expect("prelude evaluates");
    let before = vm.heap_stats().collections;
    let source = format!("{GARBAGE} (mapcar (lambda (x) {CHURN} (cons x (list x))) (list 1 2 3))");
    assert_eq!(eval(&mut vm, &source), Ok("((1 1) (2 2) (3 3))".into()));
    let collections = vm.heap_stats().collections - before;
    assert!(collections >= 3, "each callback must collect; saw {collections}");
    for (source, expected) in [
        ("(mapcar #'1+ [1 2 3])", "(2 3 4)"),
        ("(mapcar (lambda (c) c) \"ab\")", "(97 98)"),
        ("(mapcar #'1+ nil)", "nil"),
        // GNU mapcar1: a list the callback shortens ends the walk.
        ("(let ((l (list 1 2 3))) (mapcar (lambda (x) (setcdr l nil) x) l))", "(1)"),
        ("(condition-case e (mapcar #'1+ 5) (error e))", "(wrong-type-argument sequencep 5)"),
    ] {
        assert_eq!(eval(&mut vm, source), Ok(expected.into()), "{source}");
    }
}

/// The fixture whose bodies must not compile, mounted inside `src/prims`,
/// exactly where a declared primitive lives.
const PROBE: &str = "tests/fixtures/gc_boundary/probe.rs";

/// Check this crate with the PROBES of the fixture mounted: whether it
/// compiled, and what the compiler said.
fn check_with_probes(probes: &[&str]) -> (bool, String) {
    let manifest = env!("CARGO_MANIFEST_DIR");
    let target = Path::new(env!("CARGO_TARGET_TMPDIR")).join("gc-boundary-probe");
    let output = Command::new(std::env::var("CARGO").unwrap_or_else(|_| "cargo".into()))
        .current_dir(manifest)
        .env("CARGO_TARGET_DIR", &target)
        .env_remove("RUSTFLAGS")
        .env_remove("CARGO_ENCODED_RUSTFLAGS")
        .args(["rustc", "--offline", "--lib", "--profile", "check", "--message-format", "short", "--"])
        .args(probes.iter().flat_map(|probe| ["--cfg".to_owned(), format!("vm2_gc_probe=\"{probe}\"")]))
        .output().expect("run cargo");
    (output.status.success(), String::from_utf8_lossy(&output.stderr).into_owned())
}

/// The errors in STDERR that name a place, each `FILE:LINE:COLUMN: error...`.
fn placed_errors(stderr: &str) -> Vec<&str> {
    stderr.lines().filter(|line| line.contains(": error")).collect()
}

#[test]
fn t1_leaf_bodies_cannot_reach_the_vm_or_use_unsafe() {
    // Control: the same command builds the crate without a probe mounted.
    let (ok, stderr) = check_with_probes(&[]);
    assert!(ok, "unprobed check must succeed:\n{stderr}");
    // Each compile checks the whole crate, so one carries both probes: each
    // must be refused by its own error, and nothing else may be.
    let (ok, stderr) = check_with_probes(&["leaf_field", "unsafe_body"]);
    assert!(!ok, "the leaf bodies compiled");
    let errors = placed_errors(&stderr);
    let refused = |parts: &[&str]| errors.iter().filter(|line| line.contains(PROBE) && parts.iter().all(|part| line.contains(part))).count();
    assert_eq!(refused(&["error[E0616]: field `vm` of struct `", "Leaf` is private"]), 1,
               "a leaf body reached Leaf's private VM field; expected E0616 at the probe:\n{stderr}");
    assert_eq!(refused(&["usage of an `unsafe` block"]), 1,
               "a leaf body used unsafe code; expected forbid(unsafe_code) at the probe:\n{stderr}");
    assert_eq!(errors.len(), 2, "an error that is neither probe's:\n{stderr}");
}
