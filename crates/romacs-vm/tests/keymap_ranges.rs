use romacs_vm::Vm;

/// A (FROM . TO) character range that is not the last event of a key is
/// refused: Romacs signals the message, where GNU signals an accidental
/// wrong-type-argument on the way to it.
#[test]
fn a_character_range_before_the_last_event_is_refused() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let prefix = "(condition-case e (define-key (make-sparse-keymap) [(?a . ?c) ?x] 'x) (error (car e)))";
    assert_eq!(vm.eval_source(prefix).unwrap().display().unwrap(), "error");
}
