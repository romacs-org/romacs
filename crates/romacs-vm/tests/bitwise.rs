use romacs_vm::Vm;

#[test]
fn logior_result_survives_moving_collection() {
    // GNU's answer.
    let expected = "1267650600228229401496703205377";
    let mut vm = Vm::new();
    vm.set_gc_moving(true);
    vm.set_collection_floor(1_000_000);
    vm.eval_source("(vector (make-string 1000 65))").unwrap();
    let local = vm.eval_source("(logior #x10000000000000000000000000 1)").unwrap();
    let old = format!("{local:?}");
    let root = local.root();
    let before = vm.heap_stats().collections;
    vm.collect_garbage();
    assert!(
        vm.heap_stats().collections > before,
        "LOGIOR_GC_NOT_EXERCISED"
    );
    let local = root.get(&vm).unwrap();
    assert_ne!(format!("{local:?}"), old, "LOGIOR_GC_NOT_MOVED");
    assert_eq!(
        local.display().unwrap(),
        expected,
        "LOGIOR_GC_RESULT_MISMATCH"
    );
}

/// Only binary fixnum calls can bypass the leaf. The same compiled site
/// must follow its function cell and send other arguments to the primitive.
#[test]
fn direct_bitwise_calls_recheck_arguments_and_function_cells() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let value = vm.eval_source(r#"
      (defun bits (x y) (list (logand x y) (logior x y) (logxor x y) (ash x y)))
      (defun mask (x) (logand x 255))
      (let ((old (symbol-function 'logand)))
        (list (bits -7 2) (bits -5 -1) (bits 1 61) (bits -1 -64)
              (bits most-negative-fixnum 1)
              (with-temp-buffer (insert "x") (mask (point-marker)))
              (condition-case e (mask 'wrong) (error e))
              (condition-case e (ash 1 'wrong) (error e))
              (mask 259)
              (unwind-protect (progn (fset 'logand (lambda (_x _y) 99)) (mask 259))
                (fset 'logand old))
              (mask 259)))"#).unwrap();
    // Pinned GNU, byte-compiled.
    assert_eq!(value.display().unwrap(),
        "((0 -5 -5 -28) (-5 -1 4 -3) (1 61 60 2305843009213693952) (-64 -1 63 -1) \
        (0 -2305843009213693951 -2305843009213693951 -4611686018427387904) 2 \
        (wrong-type-argument integer-or-marker-p wrong) (wrong-type-argument integerp wrong) 3 99 3)");
}

#[test]
fn bitwise_fixnum_edges_and_extreme_shifts_match_compiled_gnu() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let result = vm.eval_source(r#"
      (let ((lo most-negative-fixnum) (hi most-positive-fixnum))
        (list (logand lo hi) (logior lo hi) (logxor lo -1) (logxor hi -1)
              (ash lo 0) (ash hi 0) (ash -1 61) (ash hi 1)
              (ash 1 63) (ash 1 64) (ash lo lo) (ash hi lo)
              (condition-case e (ash 0 hi) (error e)) (ash 0 (1+ hi)) (ash lo (1- lo))
              (condition-case e (ash 1 hi) (error e))
              (condition-case e (ash 1 (1+ hi)) (error e))))"#).unwrap();
    assert_eq!(result.display().unwrap(),
        "(0 -1 2305843009213693951 -2305843009213693952 -2305843009213693952 2305843009213693951 \
        -2305843009213693952 4611686018427387902 9223372036854775808 18446744073709551616 \
        -1 0 (overflow-error) 0 -1 (overflow-error) (overflow-error))");
}

#[test]
fn ash_checks_result_width_and_zero_shift_limb_limit() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let result = vm.eval_source(r#"
      (let ((width 65536) (lim (* 64 (1- (ash 1 31))))
            (zero (lambda (k) (condition-case e (ash 0 k) (error e))))
            (one (lambda (k) (condition-case e (logcount (ash 1 k)) (error e)))))
        (list (funcall zero (1- width)) (funcall zero width) (funcall zero (1+ width))
              (funcall one (1- width)) (funcall one width) (funcall one (1+ width))
              (funcall zero (1- lim)) (funcall zero lim)))"#).unwrap();
    assert_eq!(result.display().unwrap(), "(0 0 0 1 (overflow-error) (overflow-error) 0 (overflow-error))");
}

#[test]
fn warm_bitwise_call_rejects_redefinition_as_a_macro() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let result = vm.eval_source(r#"
      (defun mask (x) (logand x 255))
      (let ((old (symbol-function 'logand)))
        (list (mask 259) (mask 260)
              (unwind-protect
                  (progn (fset 'logand (cons 'macro old))
                         (condition-case e (mask 261) (invalid-function e)))
                (fset 'logand old))
              (mask 262)))"#).unwrap();
    assert_eq!(result.display().unwrap(), "(3 4 (invalid-function logand) 6)");
}
