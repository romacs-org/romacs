//! R110: function-world publication and speculative-entry soundness.
use super::*;

fn text(vm: &mut Vm, source: &str) -> String {
    let value = vm.eval_source_raw(source).unwrap();
    vm.display(value).unwrap()
}

#[test]
fn mid_loop_redefinition_rechecks_at_next_entry() {
    let mut vm = Vm::new();
    let result = text(
        &mut vm,
        "
        (defun epoch-g () 1)
        (let ((i 0) (sum 0))
          (while (< i 4)
            (setq sum (+ sum (epoch-g)))
            (if (= i 1) (defun epoch-g () 10))
            (setq i (1+ i)))
          sum)",
    );
    assert_eq!(result, "22", "next iteration must enter the NEW body");
    assert!(
        vm.test_stats.speculative_hits > 0,
        "fixture never entered speculative code"
    );
    assert!(vm.test_stats.speculative_misses > 0, "fixture never deoptimised");
}

#[test]
fn intervening_call_redefinition_rechecks_without_a_backedge() {
    let mut vm = Vm::new();
    let result = text(
        &mut vm,
        "
        (defvar epoch-change nil)
        (defun epoch-g () 1)
        (defun epoch-f () (if epoch-change (defun epoch-g () 42)))
        (defun epoch-run () (epoch-f) (epoch-g))
        (epoch-run)
        (epoch-run)
        (setq epoch-change t)
        (epoch-run)",
    );
    assert_eq!(result, "42", "g must redispatch after f redefines it");
    assert!(
        vm.test_stats.speculative_hits > 0,
        "fixture never entered speculative code"
    );
    assert!(vm.test_stats.speculative_misses > 0, "fixture never deoptimised");
}

#[test]
fn writers_invalidate_live_entries() {
    for writer in [
        "(defun epoch-g (x) (+ x 40))",
        "(defalias 'epoch-g (lambda (x) (+ x 40)))",
        "(fset 'epoch-g (lambda (x) (+ x 40)))",
        "(defmacro epoch-g (x) x)",
    ] {
        let mut vm = Vm::new();
        text(
            &mut vm,
            "(defun epoch-g (x) x) (defun epoch-run () (epoch-g 2)) (epoch-run) (epoch-run)",
        );
        assert!(vm.test_stats.speculative_hits > 0);
        let before = vm.world_version;
        vm.eval_source_raw(writer).unwrap();
        assert!(
            vm.world_version > before,
            "writer missed publication: {writer}"
        );
        let result = vm.eval_source_raw("(epoch-run)").and_then(|v| vm.display(v));
        if writer.contains("defmacro") {
            assert_eq!(
                result,
                Err("(invalid-function epoch-g)".into()),
                "stale ordinary body entered after macro definition: {result:?}"
            );
            assert_eq!(text(&mut vm, "(epoch-g 42)"), "42");
            text(&mut vm, "(defmacro epoch-g (x) (list '+ x 1))");
            assert_eq!(text(&mut vm, "(epoch-g 42)"), "43");
        } else {
            assert_eq!(result, Ok("42".into()), "stale body after {writer}");
        }
        // A macro cell is rejected by the site's cache refresh before the old
        // ordinary call site can enter (or deoptimize). The exact error above
        // proves that no stale body ran; ordinary writers still must deopt.
        if !writer.contains("defmacro") {
            assert!(vm.test_stats.speculative_misses > 0, "no deopt after {writer}");
        }
    }
}

#[test]
fn deopt_preserves_heap_arguments_captures_and_arity() {
    let mut vm = Vm::new();
    vm.set_collection_floor(1);
    text(
        &mut vm,
        "
        (defun epoch-g (x) x)
        (defun epoch-run (x) (epoch-g x))
        (epoch-run '(7 8)) (epoch-run '(7 8))",
    );
    assert!(vm.test_stats.speculative_hits > 0);
    text(
        &mut vm,
        "(let ((captured (list 40)))
        (defalias 'epoch-g (lambda (x &optional y &rest rest)
           (list captured x y rest))))",
    );
    assert_eq!(text(&mut vm, "(epoch-run '(7 8))"), "((40) (7 8) nil nil)");
    assert!(vm.test_stats.speculative_misses > 0);
    text(&mut vm, "(defun epoch-g (x y) (+ x y))");
    assert_eq!(
        text(
            &mut vm,
            "(condition-case nil (epoch-run '(7 8))
         (wrong-number-of-arguments 'arity-caught))"
        ),
        "arity-caught"
    );
    text(&mut vm, "(defun epoch-g (x) x)");
    assert_eq!(text(&mut vm, "(epoch-run '(9 10))"), "(9 10)");
    let before = vm.heap_stats().collections;
    assert_eq!(
        text(
            &mut vm,
            "(let ((i 0) (v nil))
        (while (< i 20050) (setq v (epoch-run (list i))) (setq i (1+ i))) v)"
        ),
        "(20049)"
    );
    assert!(
        vm.heap_stats().collections > before,
        "moving collector was not exercised"
    );
    assert!(vm.mutator_rest.execution.at_rest());
    vm.collect(&mut []);
    assert!(vm.mutator_rest.execution.cleared());
}

#[test]
fn fset_publishes_and_returns_the_definition() {
    let mut vm = Vm::new();
    let result = vm
        .eval_source_raw("(let ((f (lambda (x) (+ x 7)))) (eq (fset 'epoch-g f) f))")
        .and_then(|v| vm.display(v));
    assert_eq!(
        result,
        Ok("t".into()),
        "fset must publish and return its definition"
    );
}

#[test]
fn every_definition_publishes_an_epoch() {
    let mut vm = Vm::new();
    for source in [
        "(defun epoch-g (x) x)",
        "(defalias 'epoch-g (lambda (x) (+ x 1)))",
        "(fset 'epoch-g (lambda (x) (+ x 2)))",
        "(defmacro epoch-m (x) x)",
        "(defmacro epoch-m (x) (list 'quote x))",
    ] {
        let before = vm.world_version;
        vm.eval_source_raw(source).unwrap();
        assert!(vm.world_version > before, "no publication: {source}");
    }
}

fn write_unrelated_cell(vm: &mut Vm) {
    text(vm, "(fset 'epoch-unrelated (lambda () nil))");
}

/// A site leaf, two legacy value primitives and a T2 one, the entry kinds a
/// direct primitive site has. A write of another cell costs each site one
/// miss, not one on every later call, and the renewed site still follows its
/// own cell: a wrapper (what advice installs), a macro, and the original again.
/// `funcall` runs it, whose site counts no miss of its own.
#[test]
fn a_stale_primitive_site_renews_once_and_follows_its_cell() {
    for (name, call, value) in [
        ("eql", "(eql x 5)", "t"),
        ("gethash", "(gethash 'k epoch-table)", "v"),
        ("puthash", "(puthash 'k 'v epoch-table)", "v"),
        ("eval", "(eval x t)", "5"),
    ] {
        let mut vm = Vm::new();
        text(
            &mut vm,
            &format!(
                "(defvar epoch-table (make-hash-table)) (puthash 'k 'v epoch-table)
                 (defun epoch-run (x) {call}) (epoch-run 5) (epoch-run 5)"
            ),
        );
        for write in 1..=2 {
            write_unrelated_cell(&mut vm);
            let before = vm.test_stats.speculative_misses;
            for pass in 1..=3 {
                assert_eq!(text(&mut vm, "(funcall 'epoch-run 5)"), value, "{name}");
                let misses = vm.test_stats.speculative_misses - before;
                assert_eq!(misses, 1, "{name}: pass {pass} after write {write}");
            }
        }
        for (definition, expected) in [
            ("(lambda (&rest args) (list 'wrapped (apply old args)))", format!("(wrapped {value})")),
            ("(cons 'macro old)", format!("(invalid-function {name})")),
        ] {
            let source = format!(
                "(let ((old (symbol-function '{name})))
                   (fset '{name} {definition})
                   (prog1 (condition-case e (epoch-run 5) (invalid-function e)) (fset '{name} old)))"
            );
            assert_eq!(text(&mut vm, &source), expected, "{name} as {definition}");
            assert_eq!(text(&mut vm, "(epoch-run 5)"), value, "{name} restored after {definition}");
        }
    }
}

/// A site calling through an alias is never stamped, so it never misses, and
/// it follows a write of the cell its alias leads to.
#[test]
fn an_alias_of_a_primitive_stays_unstamped_and_follows_its_target() {
    let mut vm = Vm::new();
    text(
        &mut vm,
        "(fset 'epoch-cell (symbol-function 'eql)) (fset 'epoch-alias 'epoch-cell)
         (defun epoch-run (x) (epoch-alias x 5)) (epoch-run 5) (epoch-run 5)",
    );
    let before = vm.test_stats.speculative_misses;
    write_unrelated_cell(&mut vm);
    assert_eq!(text(&mut vm, "(epoch-run 5)"), "t");
    assert_eq!(text(&mut vm, "(epoch-run 5)"), "t");
    assert_eq!(vm.test_stats.speculative_misses, before, "an alias site was stamped");
    text(&mut vm, "(fset 'epoch-cell (lambda (x y) (list 'new x y)))");
    assert_eq!(text(&mut vm, "(epoch-run 5)"), "(new 5 5)");
}

/// Arming `debug-on-next-call` lets a renewed primitive site run, as no
/// primitive is a stop, then stops in the Lisp call after it, once, though a
/// warm site runs that call's body inline, with no frame to stop in.
#[test]
fn debug_on_next_call_passes_a_renewed_primitive_and_stops_an_inline_call() {
    let mut vm = Vm::new();
    text(
        &mut vm,
        "(defvar epoch-stops nil)
         (setq debugger (lambda (&rest args) (setq epoch-stops (cons (car args) epoch-stops)) (car (cdr args))))
         (defun epoch-callee () 7)
         (defun epoch-run (arm) (if arm (setq debug-on-next-call t)) (list (eql 5 5) (epoch-callee)))
         (epoch-run nil) (epoch-run nil)",
    );
    write_unrelated_cell(&mut vm);
    let before = vm.test_stats.inline_hits;
    text(&mut vm, "(progn (epoch-run nil) (epoch-run nil))");
    assert!(vm.test_stats.inline_hits > before, "the renewed callee never ran inline");
    assert_eq!(
        text(&mut vm, "(list (epoch-run t) epoch-stops debug-on-next-call (epoch-run nil) epoch-stops)"),
        "((t 7) (exit lambda) nil (t 7) (exit lambda))"
    );
}

/// A primitive site resolved while `debug-on-next-call` is armed gets no
/// stamp, so its next call misses nothing. That call, disarmed, stamps it.
#[test]
fn a_primitive_site_resolved_while_armed_is_stamped_on_its_next_call() {
    let mut vm = Vm::new();
    text(
        &mut vm,
        "(defun epoch-run (arm)
           (if arm (setq debug-on-next-call t))
           (prog1 (eql 5 5) (setq debug-on-next-call nil)))
         (epoch-run nil) (epoch-run nil)",
    );
    assert_eq!(text(&mut vm, "(funcall 'epoch-run t)"), "t");
    for (misses, what) in [(0, "stamped while armed"), (1, "not stamped once disarmed")] {
        write_unrelated_cell(&mut vm);
        let before = vm.test_stats.speculative_misses;
        assert_eq!(text(&mut vm, "(funcall 'epoch-run nil)"), "t");
        assert_eq!(vm.test_stats.speculative_misses - before, misses, "{what}");
    }
}
