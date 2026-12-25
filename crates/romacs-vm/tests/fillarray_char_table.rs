use romacs_vm::Vm;

/// `fillarray` on a char-table drops the ASCII characters it had set too,
/// where GNU keeps a stale ASCII cache (VM2-FILLARRAY1).
#[test]
fn fillarray_drops_a_char_tables_ascii_values() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let ascii = "(let ((ct (make-char-table 'foo))) (aset ct ?a 1) (fillarray ct 2) (list (aref ct ?a) (aref ct ?b)))";
    assert_eq!(vm.eval_source(ascii).unwrap().display().unwrap(), "(2 2)");
}
