//! The timer primitives a session has, made afresh or restored from a world.
#[path = "../support/gnu_lisp.rs"]
mod gnu_lisp;
use romacs_vm::{Vm, world::arena};

const BOUND: &str = "(mapcar 'fboundp '(romacs--timer-check romacs--idle-round
    romacs--timer-check-idle romacs--timer-next romacs--set-idle))";

/// A world keeps no primitive the executable lost.
#[test]
fn fresh_and_restored_worlds_have_no_primitive_without_a_caller() {
    let mut restored = gnu_lisp::gnu_lisp(&[]);
    assert!(arena::mapped_image().is_some(), "restored from a world");
    let mut fresh = Vm::new();
    fresh.install_lisp_prelude().unwrap();
    for (name, vm) in [("fresh", &mut fresh), ("restored", &mut restored)] {
        assert_eq!(vm.eval_source(BOUND).unwrap().display().unwrap(), "(t t nil nil nil)", "{name}");
    }
}
