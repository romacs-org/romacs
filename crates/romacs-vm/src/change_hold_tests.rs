//! An edit's holds as bindings (`change_hold.rs`): a position held moves
//! with the text and goes when released, and a reset fires only armed.
use crate::{Value, Vm};

#[test]
fn an_anchor_fits_a_fixnum_both_ways() {
    let anchor = romacs_store::AnchorId { origin: crate::change_hold::HOLD_ORIGIN, serial: u32::MAX };
    let v = Value::integer(anchor.serial).unwrap();
    let serial = u32::try_from(v.as_integer().unwrap()).unwrap();
    assert_eq!(romacs_store::AnchorId { origin: crate::change_hold::HOLD_ORIGIN, serial }, anchor);
}

#[test]
fn a_held_position_moves_with_the_text_and_goes_when_released() {
    let mut vm = Vm::new();
    vm.eval_source_raw(r#"(set-buffer (get-buffer-create "hold"))"#).unwrap();
    for multibyte in ["t", "nil"] {
        vm.eval_source_raw(&format!("(progn (erase-buffer) (set-buffer-multibyte {multibyte}) (insert \"abcdef\"))")).unwrap();
        let at = vm.hold_position(4).unwrap();
        assert_eq!(held(&mut vm), 1);
        vm.eval_source_raw(r#"(progn (goto-char 1) (insert "xy"))"#).unwrap();
        assert_eq!(vm.held_position(at).unwrap(), 6);
        vm.mutator.step_bound = 0;
        vm.unbind_one().unwrap();
        assert!(vm.mutator.dynamic.is_empty());
        assert_eq!(held(&mut vm), 0);
    }
}

/// The hold anchors in every buffer.
fn held(vm: &mut Vm) -> usize {
    let buffers: Vec<_> = vm.buffer_order.iter().collect();
    buffers.into_iter().map(|buffer| {
        let text = vm.text(buffer).unwrap();
        text.markers().between(0, text.len_bytes()).iter()
            .filter(|(id, ..)| id.origin == crate::change_hold::HOLD_ORIGIN).count()
    }).sum()
}

/// A swap by another turn, while the edit's hook waits, takes the held
/// positions along as one in the hook does.
#[test]
fn a_waiting_edits_holds_follow_a_swap_by_another_turn() {
    use romacs_core::{Step, TurnId, Woke};
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.set_collection_floor(1);
    vm.eval_source_raw(r#"(progn (set-buffer (get-buffer-create "other")) (insert "123456")
        (set-buffer (get-buffer-create "hold")) (insert "abcdef"))"#).unwrap();
    let id = TurnId(1);
    let step = vm.run_turn(id, r#"(with-current-buffer "hold"
        (let ((before-change-functions (list (lambda (&rest _) (condition-case nil (sleep-for 60) (quit nil))))))
          (delete-region 3 5)))"#).unwrap();
    assert!(matches!(step, Step::Waiting(_)), "{step:?}");
    assert_eq!(held(&mut vm), 3);
    vm.eval_source_raw(r#"(with-current-buffer "hold" (buffer-swap-text (get-buffer "other")))"#).unwrap();
    assert_eq!(vm.resume_turn(id, Woke::Quit).unwrap(), Step::Done);
    assert_eq!(held(&mut vm), 0);
    let texts = vm.eval_source_raw(r#"(list (with-current-buffer "hold" (buffer-string)) (with-current-buffer "other" (buffer-string)))"#).unwrap();
    assert_eq!(vm.display(texts).unwrap(), r#"("1256" "abcdef")"#);
}

/// Whether the hook returns, escapes, changes the buffer's kind, swaps
/// its text or kills it under the holds, an edit leaves none behind, collecting all the while.
#[test]
fn an_edit_leaves_no_hold_behind() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.set_collection_floor(1);
    vm.eval_source_raw("(set-buffer (get-buffer-create \"hold\"))").unwrap();
    for multibyte in ["t", "nil"] {
        for hook in ["(progn (goto-char 1) (insert \"XX\"))", "(delete-region 1 5)", "(error \"no\")",
                     "(set-buffer-multibyte (not enable-multibyte-characters))",
                     "(kill-buffer (current-buffer))", "(progn (buffer-swap-text other) (kill-buffer other))",
                     "(buffer-swap-text other)", "(progn (buffer-swap-text other) (error \"no\"))"] {
            for edit in ["(delete-region 3 5)", "(delete-and-extract-region 3 5)", "(progn (goto-char 3) (insert \"z\"))",
                         "(progn (goto-char 1) (search-forward \"cd\") (replace-match \"Q\" t t))"] {
                let source = format!("(let ((other (get-buffer-create \"other\")))
                    (set-buffer (get-buffer-create \"hold\"))
                    (with-current-buffer other (erase-buffer) (insert \"123456\"))
                    (erase-buffer) (set-buffer-multibyte {multibyte}) (insert \"abcdef\")
                    (let ((before-change-functions (list (lambda (&rest _) {hook})))) (condition-case nil {edit} (error nil))))");
                vm.eval_source_raw(&source).unwrap_or_else(|e| panic!("{source}: {e}"));
                assert_eq!(held(&mut vm), 0, "{source}");
            }
        }
    }
    assert!(vm.mutator.dynamic.is_empty());
}

#[test]
fn an_armed_reset_clears_its_hook_and_a_disarmed_one_does_not() {
    let mut vm = Vm::new();
    vm.eval_source_raw("(setq edit-hook '(a))").unwrap();
    let hook = vm.eval_source_raw("'edit-hook").unwrap();
    vm.hold_reset(hook);
    vm.unbind_one().unwrap();
    assert_eq!(vm.eval_source_raw("edit-hook").unwrap(), Value::NIL);
    vm.eval_source_raw("(setq edit-hook '(a))").unwrap();
    let at = vm.hold_reset(hook);
    vm.disarm_reset(at);
    vm.unbind_one().unwrap();
    assert_ne!(vm.eval_source_raw("edit-hook").unwrap(), Value::NIL);
    vm.mutator.step_bound = 0;
}

/// A hook's deletion over the positions its edit holds records them in the
/// undo list as GNU records its temporary markers, freed after: editfns-tests
/// `delete-region-undo-markers-2`. Pinned GNU, before a collection drops
/// entries of markers in no buffer: ("90" 5 (string string marker
/// marker marker) (-1 -1 -4) (nil nil nil)).
#[test]
fn a_hooks_deletion_records_the_held_positions_as_markers() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let got = vm.eval_source_raw("(with-temp-buffer (insert \"1234567890\") (setq buffer-undo-list nil) \
      (let ((before-change-functions (list (lambda (beg end) (delete-region (1- beg) (1+ end)))))) (delete-region 2 5)) \
      (list (buffer-string) (length buffer-undo-list) (mapcar (lambda (e) (type-of (car e))) buffer-undo-list) \
            (mapcar #'cdr (nthcdr 2 buffer-undo-list)) (mapcar (lambda (e) (marker-buffer (car e))) (nthcdr 2 buffer-undo-list))))").unwrap();
    assert_eq!(vm.display(got).unwrap(), "(\"90\" 5 (string string marker marker marker) (-1 -1 -4) (nil nil nil))");
}
