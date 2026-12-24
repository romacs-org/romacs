use romacs_vm::Vm;
include!("support/eval.rs");

#[test]
fn property_boundaries_drive_pristine_printer_loops() {
    let mut vm = Vm::new();
    let source = r#"(let ((s (copy-sequence "αβγ"))) (add-text-properties 0 1 '(p x) s) (add-text-properties 1 2 '(p x) s) (list (next-property-change 0 s) (next-property-change 2 s) (next-single-char-property-change 0 'p s) (next-single-char-property-change 0 'q s) (next-property-change 3 s 99)))"#;
    assert_eq!(
        vm.eval_source(source).unwrap().display().unwrap(),
        "(2 nil 2 3 99)"
    );
}
