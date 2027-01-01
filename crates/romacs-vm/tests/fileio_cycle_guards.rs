use romacs_vm::Vm;

fn lisp_path(path: &std::path::Path) -> String {
    format!("{:?}", path.to_string_lossy())
}

#[test]
fn cyclic_alias_alist_lasso_and_alternatives_bound_insertion() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("input");
    std::fs::write(&file, b"X").unwrap();
    let f = lisp_path(&file);

    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    // Outer lasso cycle, inner alternatives lasso cycle, and deep non-cyclic hit.
    let ok = vm.eval_source(&format!(r#"
        (and
          (with-temp-buffer
            (insert "ab")
            (goto-char 2)
            (let* ((loop (list 'a 'b))
                   (alist (cons 'head loop)))
              (setcdr (cdr loop) loop)
              (let ((char-property-alias-alist alist))
                (insert-file-contents {f})
                (string= (buffer-string) "aXb"))))
          (with-temp-buffer
            (insert "ab")
            (goto-char 2)
            (let* ((loop (list 'alt1 'alt2))
                   (alts (cons 'alt0 loop)))
              (setcdr (cdr loop) loop)
              (let ((char-property-alias-alist (list (cons 'read-only alts))))
                (insert-file-contents {f})
                (string= (buffer-string) "aXb"))))
          (with-temp-buffer
            (insert "ab")
            (put-text-property 1 3 'fio-hit t)
            (goto-char 2)
            (let ((alts (list 'fio-hit)))
              (dotimes (i 200) (push (intern (format "miss-%d" i)) alts))
              (let ((char-property-alias-alist (list (cons 'read-only alts))))
                (eq (condition-case e (progn (insert-file-contents {f}) 'ok) (error (car e)))
                    'text-read-only)))))"#)).unwrap();
    assert!(ok.is_t());
}

#[test]
fn inhibit_read_only_direct_walk_preserves_hits_and_malformed_errors() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("input");
    std::fs::write(&file, b"X").unwrap();
    let f = lisp_path(&file);

    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let ok = vm.eval_source(&format!(r#"
        (and
          ;; Match at tail of a long inhibit-read-only list succeeds
          (with-temp-buffer
            (insert "ab")
            (let ((inhibit-read-only t)) (put-text-property 1 3 'read-only 'locked))
            (goto-char 2)
            (let ((lst (list 'locked)))
              (dotimes (i 200) (push (intern (format "other-%d" i)) lst))
              (let ((inhibit-read-only lst))
                (insert-file-contents {f})
                (string= (buffer-string) "aXb"))))
          ;; Dotted list with hit before dot succeeds (matches Fmemq)
          (with-temp-buffer
            (insert "ab")
            (let ((inhibit-read-only t)) (put-text-property 1 3 'read-only 'locked))
            (goto-char 2)
            (let ((inhibit-read-only '(locked . tail)))
              (insert-file-contents {f})
              (string= (buffer-string) "aXb")))
          ;; Dotted list without hit signals error
          (with-temp-buffer
            (insert "ab")
            (let ((inhibit-read-only t)) (put-text-property 1 3 'read-only 'locked))
            (goto-char 2)
            (let ((inhibit-read-only '(other . tail)))
              (eq (condition-case nil (progn (insert-file-contents {f}) 'ok) (error 'err)) 'err)))
          ;; Circular list with hit succeeds; without hit signals error
          (with-temp-buffer
            (insert "ab")
            (let ((inhibit-read-only t)) (put-text-property 1 3 'read-only 'locked))
            (goto-char 2)
            (let ((hit-ring (list 'other 'locked)))
              (setcdr (cdr hit-ring) hit-ring)
              (let ((inhibit-read-only hit-ring))
                (insert-file-contents {f})
                (string= (buffer-string) "aXb"))))
          (with-temp-buffer
            (insert "ab")
            (let ((inhibit-read-only t)) (put-text-property 1 3 'read-only 'locked))
            (goto-char 2)
            (let ((miss-ring (list 'other1 'other2)))
              (setcdr (cdr miss-ring) miss-ring)
              (let ((inhibit-read-only miss-ring))
                (eq (condition-case nil (progn (insert-file-contents {f}) 'ok) (error 'err)) 'err)))))"#)).unwrap();
    assert!(ok.is_t());
}
