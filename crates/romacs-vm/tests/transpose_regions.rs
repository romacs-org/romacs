//! transpose-regions (editfns.c) against pinned GNU in batch: the text,
//! point, markers (`transpose_markers`, or kept with LEAVE-MARKERS), text
//! properties, overlays, undo, change hooks and its errors.
use romacs_vm::Vm;
include!("support/eval.rs");

/// After a multibyte transposition, with and without LEAVE-MARKERS, every
/// position's byte is its character's: position-bytes agrees with
/// string-bytes of the text before it.
#[test]
fn multibyte_positions_stay_coherent() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    for leave in ["nil", "t"] {
        let check = format!("(with-temp-buffer (insert \"αβ-xyzw\")
            (let ((ms (mapcar #'copy-marker '(1 2 3 4 5 6 7 8))) (o (make-overlay 2 6)))
              (goto-char 2) (transpose-regions 1 3 4 8 {leave})
              (let ((ok t))
                (dolist (p (append (list (point) (overlay-start o) (overlay-end o)) (mapcar #'marker-position ms)) ok)
                  (unless (= (position-bytes p) (1+ (string-bytes (buffer-substring 1 p)))) (setq ok (list 'bad p)))))))");
        assert_eq!(eval_display(&mut vm, &check).as_deref(), Ok("t"), "LEAVE-MARKERS {leave}");
    }
}

/// A position held inside a region of three characters goes with its
/// character. The same edit of "axybcd" is compared with GNU above, whose
/// stale bytes take the wrong character out of this text.
#[test]
fn a_held_position_inside_a_moved_multibyte_region_keeps_its_character() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.set_collection_floor(1);
    let source = "(with-temp-buffer (insert \"aéλbcd\")
        (let ((before-change-functions (list (lambda (&rest _) (transpose-regions 1 4 5 7))))) (delete-region 2 3))
        (string= (buffer-string) \"cdbaλ\"))";
    assert_eq!(eval_display(&mut vm, source).as_deref(), Ok("t"));
}
