//! Which change hooks an edit runs, and with what: an overlay's own, its
//! category's or an alias's, at its ends, over empty overlays, in narrowed,
//! unibyte and shrunk buffers, as pinned GNU's `report_overlay_modification`.
#[path = "support/gnu_rows.rs"]
mod gnu_rows;

/// Edits made in a temporary buffer; `(rec TAG)` is a hook that logs its
/// call. One GNU session runs them all, so each category is a row's own.
const EDITS: &[&str] = &[
    // A category's hooks, given after the overlay had the category.
    r#"(insert "abcde")
       (let ((ov (make-overlay 2 5)))
         (overlay-put ov 'category 'ov-late)
         (put 'ov-late 'modification-hooks (rec 'mod))
         (put 'ov-late 'insert-in-front-hooks (rec 'front))
         (put 'ov-late 'insert-behind-hooks (rec 'behind))
         (goto-char 2) (insert "X") (goto-char 6) (insert "Y") (goto-char 4) (insert "Z") (delete-region 3 5))"#,
    // The overlay's own nil hides its category's hook.
    r#"(insert "abcde")
       (let ((ov (make-overlay 2 5)))
         (put 'ov-hidden 'modification-hooks (rec 'mod))
         (overlay-put ov 'category 'ov-hidden) (overlay-put ov 'modification-hooks nil)
         (goto-char 3) (insert "Z"))"#,
    // A nil category reads nil's own property list.
    r#"(insert "abcde")
       (overlay-put (make-overlay 2 5) 'category nil)
       (put nil 'modification-hooks (rec 'nil-mod))
       (unwind-protect (progn (goto-char 3) (insert "Z")) (put nil 'modification-hooks nil))"#,
    r#"(insert "abcde")
       (let ((char-property-alias-alist '((modification-hooks my-mod) (insert-in-front-hooks my-front) (insert-behind-hooks my-behind)))
             (ov (make-overlay 2 5)))
         (overlay-put ov 'my-mod (rec 'mod)) (overlay-put ov 'my-front (rec 'front)) (overlay-put ov 'my-behind (rec 'behind))
         (goto-char 2) (insert "A") (goto-char 6) (insert "B") (goto-char 4) (insert "C"))"#,
    // Empty overlays: in an empty buffer; at its beginning, inside and at its
    // end; and touched by, then inside, a deletion.
    r#"(let ((ov (make-overlay 1 1)))
         (overlay-put ov 'insert-in-front-hooks (rec 'front)) (overlay-put ov 'insert-behind-hooks (rec 'behind))
         (overlay-put ov 'modification-hooks (rec 'mod)) (insert "X"))"#,
    r#"(insert "abcde")
       (dolist (at '(1 3 6))
         (let ((ov (make-overlay at at)))
           (overlay-put ov 'insert-in-front-hooks (rec (list 'front at))) (overlay-put ov 'insert-behind-hooks (rec (list 'behind at)))
           (overlay-put ov 'modification-hooks (rec (list 'mod at)))))
       (goto-char 1) (insert "A") (goto-char 4) (insert "B") (goto-char 8) (insert "C")"#,
    r#"(insert "abcde")
       (dolist (at '(1 3 6)) (overlay-put (make-overlay at at) 'modification-hooks (rec at)))
       (delete-region 1 3) (delete-region 2 4) (delete-region 1 2) (erase-buffer)
       (insert "abcde") (overlay-put (make-overlay 3 3) 'modification-hooks (rec 'inside)) (delete-region 2 4)"#,
    // Overlays that end and start where the narrowing does.
    r#"(insert "0123456789")
       (overlay-put (make-overlay 1 3) 'insert-behind-hooks (rec 'behind)) (overlay-put (make-overlay 7 9) 'insert-in-front-hooks (rec 'front))
       (narrow-to-region 3 7) (goto-char (point-min)) (insert "L") (goto-char (point-max)) (insert "R")"#,
    r#"(insert "αβγδ")
       (let ((empty (make-overlay 3 3)))
         (overlay-put empty 'insert-in-front-hooks (rec 'front)) (overlay-put empty 'insert-behind-hooks (rec 'behind))
         (overlay-put (make-overlay 2 4) 'category 'ov-wide) (put 'ov-wide 'modification-hooks (rec 'mod))
         (goto-char 3) (insert "Ω"))"#,
    r"(set-buffer-multibyte nil) (insert (unibyte-string ?a #xff ?b #xfe ?c))
       (overlay-put (make-overlay 3 3) 'insert-in-front-hooks (rec 'front))
       (overlay-put (make-overlay 2 5) 'category 'ov-bytes) (put 'ov-bytes 'modification-hooks (rec 'mod))
       (goto-char 3) (insert (unibyte-string #xfd))",
    // An earlier hook shrinks the buffer below the change's own bounds.
    r#"(insert "0123456789")
       (overlay-put (make-overlay 3 6) 'category 'ov-shrunk) (put 'ov-shrunk 'modification-hooks (rec 'mod))
       (let ((before-change-functions (list (lambda (_b _e) (delete-region 7 (point-max)))))) (delete-region 5 10))"#,
    // One hooked overlay among many that only have a face.
    r#"(insert "0123456789abcdefghij")
       (dotimes (_ 2000) (overlay-put (make-overlay 1 15) 'face 'bold))
       (let ((hooked (make-overlay 5 10)))
         (overlay-put hooked 'category 'ov-one) (put 'ov-one 'modification-hooks (rec 'mod))
         (goto-char 7) (insert "X") (delete-region 7 8) (delete-overlay hooked) (insert "Y") (delete-region 7 8))"#,
];

#[test]
fn overlay_change_hooks_run_as_pinned_gnu_runs_them() {
    let rows: Vec<String> = EDITS.iter().map(|edit| format!("(let ((log nil))
        (defalias 'rec (lambda (tag) (list (lambda (_o after b e &optional len) (push (list tag after b e len) log)))))
        (with-temp-buffer {edit}) (nreverse log))")).collect();
    gnu_rows::agree(&rows, rows.len());
}
