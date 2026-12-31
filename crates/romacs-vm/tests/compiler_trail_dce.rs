//! End-to-end tests for compiler environment undo trails (M6-2) and
//! dead-const / single-pass reverse DCE (M6-6).
use romacs_vm::Vm;

fn load_file_with(vm: &mut Vm, filename: &str, source: &str, eager: bool) -> romacs_vm::Result<String> {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join(filename);
    std::fs::write(&path, source).unwrap();
    if eager {
        vm.eval_source("(defun internal-macroexpand-for-load (form &rest ignored) form)")?;
    }
    let shown = vm.load_file(&path)?.display()?;
    dir.close().unwrap();
    Ok(shown)
}

#[test]
fn defer_errors_rollback_unwinds_inner_env_and_local_specials_only_on_failure() {
    // Test both lazy (Form::List under defer_errors=true) and eager (Node::V)
    // loading regimes:
    // 1. In `(let* ((x 99) (a (progn (defvar s) 1)) (nil 2)) a)`:
    //    `malformed_let` rewrites the invalid `(nil 2)` binding into a valid
    //    inner `let*` whose body signals `setting-constant`. `(progn (defvar s) 1)`
    //    persists across the inner bindings and `expr_let`'s `restore_scope`
    //    restores outer `x = 10` and removes `s` from `local_specials`.
    // 2. A succeeding `(progn (defvar k))` inside a `let` persists across
    //    sibling forms in that `let` and unwinds when the `let` exits.
    // (Direct `expr_inner` Err(_) rollback at `compile.rs` is tested in `compile::tests`.)
    let source = ";;; -*- lexical-binding: t -*-\n\
        (defun read-s () (if (boundp 's) (symbol-value 's) 'unbound))\n\
        (defun read-k () (if (boundp 'k) (symbol-value 'k) 'unbound))\n\
        (defun test-rollback ()\n\
          (let ((x 10))\n\
            (if nil\n\
                (let* ((x 99) (a (progn (defvar s) 1)) (nil 2)) a))\n\
            (list x\n\
                  (let ((s 1)) (read-s))\n\
                  (let ((a 2))\n\
                    (progn (defvar k))\n\
                    (let ((k 3)) (list a (read-k))))\n\
                  (let ((k 4)) (read-k)))))\n";
    for eager in [false, true] {
        let mut vm = Vm::new();
        load_file_with(&mut vm, "rollback.el", source, eager).unwrap();
        let shown = vm.eval_source("(test-rollback)").unwrap().display().unwrap();
        assert_eq!(shown, "(10 unbound (2 3) unbound)", "eager={eager}");
    }
}

#[test]
fn nested_let_let_star_and_condition_case_restore_bindings_and_shadows() {
    let mut vm = Vm::new();
    let shown = vm
        .eval_source(
            "(let ((a 1) (b 2))\n\
               (let* ((a (+ a 10)) (b (+ a b)))\n\
                 (let ((from-cc\n\
                        (condition-case a\n\
                            (let ((a 100)) (signal 'error (list a b)))\n\
                          (error (let ((b 200)) (list a b))))))\n\
                   (list a b from-cc))))",
        )
        .unwrap()
        .display()
        .unwrap();
    assert_eq!(shown, "(11 13 ((error 100 13) 200))");

    // Late-binding shadow chain restored cleanly after nested let.
    vm.eval_source(
        "(setq late-fn\n\
           (eval '(let ((late-v 5))\n\
                    (lambda ()\n\
                      (list\n\
                       (let ((late-v 10))\n\
                         (let ((late-v 20))\n\
                           (setq late-v (+ late-v 1))\n\
                           (list late-v (symbol-value 'late-v))))\n\
                       late-v\n\
                       (symbol-value 'late-v))))\n\
                 t))",
    )
    .unwrap();
    vm.eval_source("(defvar late-v 99)").unwrap();
    let shown = vm.eval_source("(funcall late-fn)").unwrap().display().unwrap();
    assert_eq!(shown, "((6 20) 6 99)");
}

#[test]
fn deep_let_nesting_compiles_and_evaluates_with_accurate_scope_restores() {
    let result = std::thread::Builder::new()
        .stack_size(32 << 20)
        .spawn(|| {
            let depth = 120usize;
            let mut body = String::from("(+ v0 v60 v119)");
            for i in (0..depth).rev() {
                body = format!("(let ((v{i} {i})) (let ((tmp (+ v{i} 1))) {body}))");
            }
            let source = format!(
                ";;; -*- lexical-binding: t -*-\n(defun deep-let () {body})\n"
            );
            let mut answers = Vec::new();
            for eager in [false, true] {
                let mut vm = Vm::new();
                load_file_with(&mut vm, "deep.el", &source, eager).unwrap();
                answers.push(vm.eval_source("(deep-let)").unwrap().as_integer().unwrap());
            }
            answers
        })
        .unwrap()
        .join()
        .unwrap();
    assert_eq!(result, vec![179, 179]);
}

#[test]
fn empty_and_non_empty_sequences_preserve_semantics_without_dead_const_nil() {
    let mut vm = Vm::new();
    let shown = vm
        .eval_source(
            "(list (progn) (progn 1) (progn 1 2 3)\n\
                   (let ((x 1))) (let ((x 1)) x) (let ((x 1)) 10 (+ x 20))\n\
                   (if t 1) (if nil 1) (if nil 1 2 3)\n\
                   (cond) (cond (t)) (cond (t 4 5))\n\
                   (catch 'k) (catch 'k 6 7)\n\
                   (unwind-protect 8) (unwind-protect 8 9)\n\
                   (prog1 10) (prog1 10 11 12)\n\
                   (while nil) (while nil 13)\n\
                   (setq) (let ((z 0)) (list (setq z 14) z)))",
        )
        .unwrap()
        .display()
        .unwrap();
    assert_eq!(
        shown,
        "(nil 1 3 nil 1 21 1 nil 3 nil t 5 nil 7 8 8 10 10 nil nil nil (14 14))"
    );

    // A non-empty function body must not emit a dead `const nil` or waste r0.
    let mut clean = Vm::new();
    let entry = clean.compile_source("(progn 42)").unwrap();
    let ir = clean.dump_ir(entry).unwrap();
    assert!(!ir.contains("const nil"), "unexpected dead const nil in IR:\n{ir}");
    assert!(ir.contains("registers=1"), "expected single register for (progn 42):\n{ir}");
}

#[test]
fn many_local_defvars_unwind_linearly_and_restore_lexical_binding() {
    use std::fmt::Write;
    let mut defs = String::new();
    for i in 0..1600 {
        let _ = write!(defs, "(defvar m62-v{i}) ");
    }
    let source = format!(
        ";;; -*- lexical-binding: t -*-\n\
         (defun read-v0 () (if (boundp 'm62-v0) (symbol-value 'm62-v0) 'unbound))\n\
         (defun read-v1599 () (if (boundp 'm62-v1599) (symbol-value 'm62-v1599) 'unbound))\n\
         (defun test-many-defvars ()\n\
           (let ((inside (let ((anchor 1)) {defs}(let ((m62-v0 11) (m62-v1599 22)) (list anchor (read-v0) (read-v1599))))))\n\
             (let ((m62-v0 33) (m62-v1599 44))\n\
               (list inside (read-v0) (read-v1599)))))\n"
    );
    let mut vm = Vm::new();
    load_file_with(&mut vm, "many_defvars.el", &source, false).unwrap();
    let shown = vm.eval_source("(test-many-defvars)").unwrap().display().unwrap();
    assert_eq!(shown, "((1 11 22) unbound unbound)");
}
