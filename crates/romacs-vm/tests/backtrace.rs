use romacs_vm::Vm;
include!("support/eval.rs");

fn compare(name: &str, source: &str) {
    let binary = std::env::var("ROMACS_GNU_ORACLE").expect("pinned GNU oracle");
    let oracle = format!(
        "(progn (setq lexical-binding t) (defalias 'bt-compile #'byte-compile) (prin1 {source}))"
    );
    let output = std::process::Command::new(binary)
        .args(["-Q", "--batch", "--eval", &oracle])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{name}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let expected = String::from_utf8(output.stdout).unwrap();
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source("(defun bt-compile (function) function)")
        .unwrap();
    let actual = eval_display(&mut vm, source);
    assert_eq!(actual.as_deref(), Ok(expected.as_str()), "{name}: {source}");
}

#[test]
fn handler_callback_base_retains_failing_body_and_native_error() {
    let mut vm = Vm::new();
    vm.set_collection_floor(1);
    let source = r#"(let ((debugfun nil) (frames nil))
      (fset 'bt-failure (lambda (payload) (apply 'apply '(error ("failure")))))
      (setq debugfun (lambda (condition)
        (garbage-collect)
        (mapbacktrace (lambda (e f a flags)
          (garbage-collect) (setq frames (cons (list f a) frames))) debugfun)))
      (condition-case e
        (handler-bind-1 (lambda () (bt-failure 42)) 'error debugfun)
        (error nil))
      (setq frames (nreverse frames))
      (list (eq (car (car frames)) debugfun)
            (car (cdr (assq 'bt-failure frames)))
            (car (cdr (assq 'error frames)))))"#;
    assert_eq!(
        vm.eval_source(source).unwrap().display().unwrap(),
        "(t (42) (\"failure\"))"
    );
}

#[test]
fn collection_roots_original_arguments_and_nested_iteration() {
    let mut vm = Vm::new();
    vm.set_collection_floor(1);
    let source = r"(progn
      (fset 'bt-hold (lambda (argument)
        (setq argument nil)
        (garbage-collect)
        (let ((seen nil) (nested nil))
          (mapbacktrace (lambda (e f a flags)
            (garbage-collect)
            (if (eq f 'bt-hold)
              (progn
                (setq seen a)
                (mapbacktrace (lambda (e2 f2 a2 flags2)
                  (garbage-collect)
                  (if (eq f2 'bt-hold) (setq nested a2))) 'bt-hold)))) 'bt-hold)
          (list seen nested))))
      (bt-hold (list 42)))";
    assert_eq!(
        vm.eval_source(source).unwrap().display().unwrap(),
        "(((42)) ((42)))"
    );
    assert!(vm.heap_stats().collections > 0);
    assert!(vm.heap_stats().reclaimed > 0);
}

#[test]
fn dynamic_apply_preserves_real_operation_and_final_callee_identity() {
    compare(
        "dynamic_apply",
        r"(progn
      (fset 'bt-hold (bt-compile (lambda (x)
        (let ((out nil))
          (mapbacktrace (lambda (e f a flags)
            (if (memq f '(bt-hold apply bt-run)) (setq out (cons f out)))))
          (nreverse out)))))
      (fset 'bt-run (bt-compile (lambda (f args) (apply f args))))
      (bt-run 'bt-hold '(42)))",
    );
    let mut vm = Vm::new();
    // GNU can compile constant apply away. Romacs retains the operations it
    // executes and snapshots their original evaluated arguments.
    let source = r"(progn
      (fset 'bt-hold (lambda (x)
        (let ((out nil))
          (mapbacktrace (lambda (e f a flags)
            (if (memq f '(bt-hold apply bt-run)) (setq out (cons (list f a) out)))))
          (nreverse out))))
      (fset 'bt-run (lambda () (apply 'apply '(bt-hold (42)))))
      (bt-run))";
    assert_eq!(
        vm.eval_source(source).unwrap().display().unwrap(),
        "((bt-hold (42)) (apply (bt-hold (42))) (apply (apply (bt-hold (42)))) (bt-run nil))"
    );
    compare(
        "nested_apply_base",
        r"(progn
      (fset 'bt-hold (bt-compile (lambda (x)
        (catch 'bt-done
          (mapbacktrace (lambda (e f a flags) (throw 'bt-done (list f a))) 'bt-hold)))))
      (apply 'apply '(bt-hold (42))))",
    );
}

// `backtrace--frames-and-locals' is `mapbacktrace' plus `backtrace--locals'
// for every frame but the first, from one walk; `backtrace-get-frames'
// (lisp/elisp/debug/romacs-backtrace.el) is built on it.
#[test]
fn frames_and_locals_equal_the_per_frame_primitives() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let source = r"(progn
  (defvar bt-v1 nil) (defvar bt-v2 nil)
  (fset 'bt-leaf (lambda ()
    (let ((bulk (backtrace--frames-and-locals 'bt-leaf)) (each nil) (i 0))
      (mapbacktrace (lambda (e f a flags)
                      (setq each (cons (list e f a flags (if (= i 0) nil (backtrace--locals i 'bt-leaf))) each)
                            i (1+ i)))
                    'bt-leaf)
      (list (equal bulk (nreverse each)) (nth 4 (nth 1 bulk)) (length bulk)))))
  (fset 'bt-binder (lambda (n) (let ((bt-v1 n) (bt-v2 (* n 2))) (if (> n 0) (bt-binder (1- n)) (bt-leaf)))))
  (bt-binder 3))";
    let value = eval_display(&mut vm, source);
    let value = value.unwrap();
    assert!(value.starts_with("(t ((bt-v1 . 0) (bt-v2 . 0)) "), "{value}");
}
