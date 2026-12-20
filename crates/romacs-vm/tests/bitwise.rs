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
