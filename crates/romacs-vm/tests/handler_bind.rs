use romacs_vm::Vm;
include!("support/eval.rs");

#[test]
fn uncaught_macro_errors_retain_their_native_diagnostic() {
    for (body, expected) in [
        ("(missing-handler-macro-function)", "(void-function missing-handler-macro-function)"),
        ("missing-handler-macro-variable", "(void-variable missing-handler-macro-variable)"),
    ] {
        let mut vm = Vm::new();
        vm.eval_source(&format!("(defmacro failing-handler-macro () {body})")).unwrap();
        let error = vm.eval_source("(failing-handler-macro)").map(drop).unwrap_err();
        assert_eq!(error, expected);
        assert_eq!(vm.eval_source("(+ 17 25)").unwrap().display().unwrap(), "42");
    }
}

#[test]
fn callback_collection_forwards_pending_error_and_suspended_frames() {
    let mut vm = Vm::new();
    vm.set_collection_floor(1);
    let source = "(let ((payload (list 17)) (collected nil) (same nil))
      (list (catch 'done
        (handler-bind-1 (lambda () (signal 'error (list payload))) 'error
          (lambda (error)
            (let ((i 0)) (while (< i 12000) (cons i i) (setq i (1+ i))))
            (setq collected (consp (garbage-collect)) same (eq (car (cdr error)) payload))
            (throw 'done (car (cdr error)))))) collected same payload))";
    assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), "((17) t t (17))");
    assert!(vm.heap_stats().collections > 0);
    assert!(vm.heap_stats().reclaimed > 0);
}

#[test]
fn callback_reserve_is_restored_after_nonlocal_exit() {
    let mut vm = Vm::new();
    let source = "(let ((max-lisp-eval-depth 100) (lisp-eval-depth-reserve 200) (seen nil))
      (vector (catch 'done
        (handler-bind-1 (lambda () (error \"stop\")) 'error
          (lambda (e)
            (setq seen (and (> max-lisp-eval-depth 100)
                            (= (+ max-lisp-eval-depth lisp-eval-depth-reserve) 300)))
            (setq max-lisp-eval-depth (+ max-lisp-eval-depth 5))
            (throw 'done 'escaped))))
        seen max-lisp-eval-depth lisp-eval-depth-reserve))";
    assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), "[escaped t 100 205]");
    assert_eq!(vm.eval_source("(handler-bind-1 (lambda () 42))").unwrap().display().unwrap(), "42");
}
