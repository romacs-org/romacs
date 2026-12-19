//! Markers in unibyte buffers against pinned GNU in batch: GNU's markers
//! live in every buffer (insdel.c `adjust_markers_for_*`), and url-http.el's
//! connection buffers, which are unibyte, carry the process mark and its
//! header markers.
#[path = "support/gnu_batch.rs"]
mod gnu_batch;
use romacs_vm::Vm;
include!("support/eval_printed.rs");

const SETUP: &str = r#"(progn (set-buffer (get-buffer-create "u")) (set-buffer-multibyte nil) (erase-buffer) (insert "abcdef"))"#;

// set-marker returns m itself. Save each position before the next mutation.
const CLAMPS: &str = r#"(let ((m (copy-marker 7)))
  (goto-char (point-max))
  (insert "\377\200")
  (list (marker-position m)
        (and (eq (set-marker m 100) m) (marker-position m))
        (and (eq (set-marker m 0) m) (marker-position m))))"#;

const CASES: &[&str] = &[
    "(let ((m (set-marker (make-marker) 3))) (list (marker-position m) (eq (marker-buffer m) (current-buffer)) (copy-marker m)))",
    "(let ((m (copy-marker 3)) (r (copy-marker 3 t))) (goto-char 3) (insert \"XY\") (list m r (point)))",
    "(let ((m (copy-marker 3)) (r (copy-marker 3 t))) (goto-char 3) (insert-before-markers \"XY\") (list m r (point)))",
    "(let ((a (copy-marker 2)) (b (copy-marker 4)) (c (copy-marker 6))) (delete-region 3 5) (list a b c))",
    "(let ((a (copy-marker 2)) (b (copy-marker 3)) (c (copy-marker 4)) (d (copy-marker 5 t))) (goto-char 4) (list (save-excursion (replace-region-contents 2 4 \"MNO\" 0) (point)) a b c d (point)))",
    CLAMPS,
    "(let ((m (copy-marker 4))) (set-marker-insertion-type m t) (goto-char 4) (insert \"z\") (list m (marker-insertion-type m)))",
    "(let ((m (copy-marker 4))) (set-buffer-multibyte t) (list enable-multibyte-characters (marker-position m) (progn (set-buffer-multibyte nil) m)))",
    "(let ((m (copy-marker 4))) (set-buffer-multibyte t) (goto-char 1) (insert \"λ\") (set-buffer-multibyte nil) (list m (buffer-size)))",
    "(let ((m (copy-marker 3)) (other (get-buffer-create \"o\"))) (with-current-buffer other (set-buffer-multibyte nil) (insert \"12345\")) (set-marker m 2 other) (prog1 (list (marker-position m) (equal (buffer-name (marker-buffer m)) \"o\")) (kill-buffer other)))",
    "(let ((m (copy-marker 3)) (other (get-buffer-create \"k\"))) (with-current-buffer other (set-buffer-multibyte nil) (insert \"12345\")) (set-marker m 2 other) (kill-buffer other) (list (marker-position m) (marker-buffer m)))",
    "(list (save-excursion (goto-char 2) (insert \"q\") (point)) (point) (save-restriction (narrow-to-region 2 4) (goto-char 1) (insert \"N\") (list (point-min) (point-max))) (point-min) (point-max))",
    "(list (char-after (copy-marker 2)) (progn (goto-char (copy-marker 5)) (point)) (buffer-substring (copy-marker 2) (copy-marker 4)))",
    "(let ((m (copy-marker 4)) (r (copy-marker 4 t))) (setq buffer-undo-list nil) (delete-region 2 6) (list (mapcar (lambda (e) (if (markerp (car-safe e)) (list (if (eq (car e) m) 'm 'r) (cdr e)) e)) buffer-undo-list) m r))",
    "(progn (insert \"\\377\\200\") (let ((m (copy-marker 7)) (k (copy-marker 5))) (setq buffer-undo-list nil) (erase-buffer) (list (mapcar (lambda (e) (if (markerp (car-safe e)) (list (if (eq (car e) m) 'm 'k) (cdr e)) e)) buffer-undo-list) m k)))",
];

fn source(expression: &str) -> String {
    format!(
        "(progn {SETUP} (prin1-to-string (condition-case e {expression} (error (list 'signal e)))))"
    )
}

#[test]
fn unibyte_markers_match_pinned_gnu() {
    let programs: Vec<_> = CASES
        .iter()
        .map(|case| source(case))
        .map(|form| format!(r#"(save-current-buffer (princ {form}) (kill-buffer "u"))"#))
        .collect();
    let mut failures = Vec::new();
    for (&expression, expected) in CASES.iter().zip(gnu_batch::outputs(&programs)) {
        if expression == CLAMPS {
            assert_eq!(expected, "(7 9 1)");
        }
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.set_collection_floor(1);
        let actual =
            eval_printed(&mut vm, &source(expression)).unwrap_or_else(|e| format!("ERR {e}"));
        if actual != expected {
            failures.push(format!(
                "{expression}\n  GNU    {expected}\n  Romacs {actual}"
            ));
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}
