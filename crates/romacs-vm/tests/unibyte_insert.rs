//! Byte buffers accept octets and refuse implicit encoding of text.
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
          (let ((s (string ?a #x3fffe9 #x3fffb1 ?b ?z ?c)))
            (put-text-property 2 3 'p 'one s)
            (put-text-property 4 5 'p 'two s)
            (replace-region-contents 1 6 s))
          (list (append (buffer-string) nil)
                (mapcar (lambda (i) (get-text-property i 'p)) '(1 2 3 4 5 6))))"#;
    assert_eq!(eval_display(&mut vm, source).unwrap(), "((97 233 177 98 122 99) (old nil one old two old))");
}

#[test]
fn inherited_insertions_contract_byte8_property_ranges() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let form = r"
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (let ((s (string #x3fffe9 #x3fffb1)))
            (put-text-property 1 2 'p 'one s)
            (insert-and-inherit s)
            (goto-char 1)
            (let ((m (copy-marker 1)))
              (insert-before-markers-and-inherit s)
              (list (marker-position m) (append (buffer-string) nil)
                    (mapcar (lambda (i) (get-text-property i 'p)) '(1 2 3 4))))))";
    assert_eq!(eval_display(&mut vm, form).unwrap(), "(3 (233 177 233 177) (nil one nil one))");
}

#[test]
fn vector_replacement_checks_only_the_requested_span() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let form = r#"
        (with-temp-buffer
          (insert "α" (propertize (string #x3fffb1) 'p 'one) "aé")
          (let ((src (current-buffer)))
            (with-temp-buffer
              (set-buffer-multibyte nil)
              (insert "ab")
              (replace-region-contents 1 3 (vector src 2 4))
              (list (append (buffer-string) nil) (get-text-property 1 'p)))))"#;
    assert_eq!(eval_display(&mut vm, form).unwrap(), "((177 97) one)");
}

#[test]
fn refusal_precedes_hooks_undo_point_and_marker_movement() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    for edit in [
        r#"(insert "x" "é")"#,
        r#"(insert-and-inherit "x" ?α)"#,
        r#"(insert-before-markers "x" "🙂")"#,
        r#"(insert-before-markers-and-inherit 200 "α")"#,
        "(insert-char ?β 4001)",
        "(self-insert-command 1 ?α)",
        "(self-insert-command 2 ?α)",
        r#"(princ "é" (current-buffer))"#,
        "(write-char ?α (current-buffer))",
        r#"(replace-region-contents 1 4 (concat "aé" (propertize "α" 'p 'one) "bz"))"#,
        "(replace-region-contents 1 4 other)",
        "(replace-region-contents 1 4 (vector other 1 4) 0)",
        r#"(replace-region-contents 1 4 (lambda () "αbz") nil 0)"#,
        r#"(romacs--replace-range 1 4 "α" nil)"#,
        r#"(replace-match "é" t t)"#,
        r#"(replace-match "🙂\\&" t)"#,
    ] {
        let form = format!(r#"
            (with-temp-buffer
              (insert "αbz")
              (let ((other (current-buffer)) (calls 0))
                (with-temp-buffer
                  (set-buffer-multibyte nil)
                  (setq buffer-undo-list nil)
                  (insert "abc")
                  (goto-char 2)
                  (looking-at "b")
                  (set (make-local-variable 'before-change-functions)
                       (list (lambda (a b) (setq calls (1+ calls)))))
                  (let ((m (copy-marker 2)) (tick (buffer-modified-tick)) (undo buffer-undo-list))
                    (list (condition-case err {edit} (error (car (cdr err))))
                          calls (eq undo buffer-undo-list) (= tick (buffer-modified-tick))
                          (point) (marker-position m) (buffer-string))))))"#);
        let got = eval_display(&mut vm, &form).unwrap();
        assert!(got.contains("encode-coding-string") && got.ends_with(r#" 0 t t 2 2 "abc")"#), "{edit}: {got}");
    }
}

#[test]
fn a_hook_cannot_introduce_loss_even_in_the_last_run_applied() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    for edit in ["(insert s)", "(replace-region-contents 1 4 s)", "(romacs--replace-range 1 4 s nil)"] {
        let form = format!(r#"
            (with-temp-buffer
              (set-buffer-multibyte nil)
              (insert "abc")
              (let ((s (make-string 3 ?x t)) (tick (buffer-modified-tick)))
                (aset s 1 ?b)
                (set (make-local-variable 'before-change-functions)
                     (list (lambda (a b) (aset s 0 ?α))))
                (list (condition-case err {edit} (error (car err)))
                      (aref s 0) (= tick (buffer-modified-tick)) (buffer-string))))"#);
        assert_eq!(eval_display(&mut vm, &form).unwrap(), r#"(error 945 t "abc")"#, "{edit}");
    }
}

#[test]
fn explicit_bytes_keep_their_values_and_change_boundaries() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let form = r#"
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (write-char 200 (current-buffer))
          (let ((changes nil))
            (set (make-local-variable 'after-change-functions)
                 (list (lambda (a b n) (setq changes (cons (- b a) changes)))))
            (insert 0 255 "a" (unibyte-string 206 177) (string #x3fff80) #x3fffff)
            (write-char 200 (current-buffer))
            (self-insert-command 2 201)
            (goto-char 2)
            (let ((overwrite-mode 'overwrite-mode-binary)) (self-insert-command 2 202))
            (goto-char (point-max))
            (insert-char ?α 0)
            (insert-char 200 2001)
            (list (append (buffer-substring 1 11) nil) (char-before) changes)))"#;
    assert_eq!(eval_display(&mut vm, form).unwrap(),
               "((200 202 202 97 206 177 128 255 200 201) 200 (1 2000 2 2 1 1 1 2 1 1 1))");
}
