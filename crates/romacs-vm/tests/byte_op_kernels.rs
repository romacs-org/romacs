//! The byte-op kernels, run as compiled code.
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
use gnu_lisp::gnu_lisp;
include!("support/eval.rs");

/// The float and list kernels allocate between collections that move: every
/// value they leave in a register or a cell survives, with a moving collector
/// running throughout.
#[test]
fn kernels_keep_their_results_across_moving_collections() {
    let answer = std::thread::Builder::new().stack_size(256 << 20).spawn(move || {
        let mut vm = gnu_lisp(&[]);
        vm.set_gc_moving(true);
        eval_display(&mut vm, "(let ((sum 0.0) (kept nil) (i 0))
                           (while (< i 200000)
                             (setq sum (+ sum (/ (* 3.0 i) 3.0)))
                             (when (= (% i 1000) 0)
                               (setq kept (cons (list i (- sum 0.5)) kept))
                               (garbage-collect))
                             (setq i (1+ i)))
                           (list sum (length kept) (equal (car (last kept)) (list 0 -0.5))
                                 (max 3 4) (min 3 4) (nthcdr 1 (list 1 2)) (member (list 1) (list 0 (list 1)))))").unwrap()
    }).unwrap().join().unwrap();
    assert_eq!(answer, "(19999900000.0 200 t 4 3 (2) ((1)))");
}
