//! Multibyte text inserted into a unibyte buffer becomes bytes, each
//! character its low byte (insdel.c `copy_text`, `CHAR_TO_BYTE8`): ASCII as
//! itself, a raw byte's character as that byte, Latin-1 and other
//! characters as their code's low byte.  Against pinned GNU in batch;
//! process output into a unibyte buffer is in tests/process.rs.
use romacs_vm::Vm;
include!("support/eval.rs");

#[test]
fn after_change_sees_unibyte_replacement_properties() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let source = r#"
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert "a")
          (let (seen)
            (set (make-local-variable 'after-change-functions)
                 (list (lambda (beg end old)
                         (setq seen (list beg end old (get-text-property beg 'face))))))
            (replace-region-contents 1 2 (propertize "b" 'face 'bold) 0)
            (list seen (get-text-property 1 'face))))"#;
    assert_eq!(eval_display(&mut vm, source).unwrap(), "((1 2 1 bold) bold)");
}

#[test]
fn unibyte_replacement_maps_property_runs_to_the_converted_bytes() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let source = r#"
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert (propertize "aXbYc" 'p 'old))
          (replace-region-contents 1 6 (concat "aé" (propertize "α" 'p 'one)
                                               "b" (propertize "z" 'p 'two) "c"))
          (list (append (buffer-string) nil)
                (mapcar (lambda (i) (get-text-property i 'p)) '(1 2 3 4 5 6))))"#;
    assert_eq!(eval_display(&mut vm, source).unwrap(), "((97 233 177 98 122 99) (old nil one old two old))");
}
