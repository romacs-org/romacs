use romacs_vm::Vm;
include!("support/eval.rs");

#[test]
fn bulk_merge_retains_presence_order_and_changed_result() {
    let mut vm = Vm::new();
    let source = r#"(let ((s (copy-sequence "λ🙂z"))) (list (add-text-properties 0 2 '(p nil q 2) s) (add-text-properties 0 2 '(p nil q 2) s) (add-text-properties 1 3 '(p 1 p 2) s) (add-text-properties 1 3 '(p 1 p 2) s) (text-properties-at 0 s) (text-properties-at 1 s) (text-properties-at 2 s)))"#;
    assert_eq!(
        vm.eval_source(source).unwrap().display().unwrap(),
        "(t nil t t (q 2 p nil) (q 2 p 2) (p 2))"
    );
}

#[test]
fn property_values_survive_collection_and_invalid_plists_are_atomic() {
    let mut vm = Vm::new();
    vm.set_collection_floor(1);
    let source = r#"(let* ((value (vector (lambda () 7))) (s (copy-sequence "λ🙂z")))
      (add-text-properties 0 2 (list 'p value 'q nil) s)
      (garbage-collect)
      (list (eq value (get-text-property 1 'p s))
        (funcall (aref (get-text-property 0 'p s) 0))
        (condition-case e (add-text-properties 0 3 '(new 1 bad) s) (error (car e)))
        (get-text-property 0 'new s) (get-text-property 2 'p s)))"#;
    assert_eq!(
        vm.eval_source(source).unwrap().display().unwrap(),
        "(t 7 error nil nil)"
    );
}

#[test]
fn change_hooks_run_and_unsupported_keys_refuse_without_mutation() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    // GNU (lexical): the hook runs once; inhibited, it does not run again.
    let source = r#"(with-temp-buffer (insert "abc")
      (let* ((calls 0) (before-change-functions (list (lambda (&rest args) (setq calls (1+ calls))))))
        (list (condition-case e (add-text-properties 1 4 '(p 7)) (error e))
          (get-text-property 1 'p) calls
          (let ((inhibit-modification-hooks t)) (add-text-properties 1 4 '(p 8)))
          calls (get-text-property 1 'p)
          (condition-case e (add-text-properties 1 4 (list 'p 9 7 9)) (error e))
          (get-text-property 1 'p) (point))))"#;
    assert_eq!(
        vm.eval_source(source).unwrap().display().unwrap(),
        "(t 7 1 t 1 8 (error \"text property keys other than symbols are not implemented\") 8 4)"
    );
}

#[test]
fn bignum_positions_use_native_sign_clamping_before_empty_range() {
    let mut vm = Vm::new();
    let source = r#"(list
      (add-text-properties #x8000000000000000 #x8000000000000001 '(p 1) "abc")
      (add-text-properties (- #x8000000000000000) (- #x8000000000000001) '(p 1) "abc")
      (condition-case e (add-text-properties 0 #x8000000000000000 '(p 1) "abc") (error e)))"#;
    assert_eq!(
        vm.eval_source(source).unwrap().display().unwrap(),
        "(nil nil (args-out-of-range 0 9223372036854775808))"
    );
}
