//! insert-file-contents runs GNU's change bracket for a read that is not
//! a visit (fileio.c:4889 `prepare_to_modify_buffer`, 5132
//! `signal_after_change`): the before-change hooks at point, the
//! after-change hooks over the inserted text with point before it, the
//! text's insertion hooks and first-change-hook.
use romacs_vm::Vm;
use std::path::{Path, PathBuf};
include!("support/eval.rs");
#[path = "support/gnu_ert_vm.rs"]
mod gnu_ert_vm;
#[path = "support/template.rs"]
mod template;

const SETUP: &str = r#"(set-buffer (get-buffer-create "*ifc-hooks*")) (kill-all-local-variables) (erase-buffer) (set-buffer-modified-p nil) (setq log nil) (defun ifc-log (&rest args) (setq log (cons (append args (list (point) (buffer-string))) log)))"#;

fn romacs(vm: &mut Vm, expression: &str) -> String {
    let source = format!("(progn (defvar log nil) {SETUP} (prin1-to-string {expression}))");
    match eval_display(vm, &source) {
        Ok(text) => text,
        Err(error) => format!("VM error: {error}"),
    }
}

fn lisp(path: &Path) -> String {
    serde_json::to_string(path.to_str().unwrap()).unwrap()
}

// A REPLACE whose new middle holds a raw-byte character puts it in the
// buffer as GNU does (VM2-RAWTEXT1). Pinned GNU: (("…/f" 2) "abcλ\377def" 9 nil).
#[test]
fn a_raw_byte_replace_matches_gnu() {
    let dir: PathBuf = std::env::temp_dir().join(format!("romacs-ifc-raw-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("f"), b"abc\xce\xbb\xffdef").unwrap();
    let mut vm = gnu_ert_vm::bootstrapped();
    let expression = format!("(progn (set-buffer (generate-new-buffer \"ifc-raw\")) (buffer-enable-undo) (insert \"abcXYZdef\") (undo-boundary)
      (let ((before (copy-tree buffer-undo-list)) (coding-system-for-read 'utf-8))
        (list (condition-case e (insert-file-contents {} nil nil nil t) (error e)) (buffer-string) (point) (equal buffer-undo-list before))))",
        lisp(&dir.join("f")));
    let got = romacs(&mut vm, &expression);
    let _ = std::fs::remove_dir_all(&dir);
    assert_eq!(got, format!("\"(({} 2) \\\"abcλ\\\\377def\\\" 9 nil)\"", lisp(&dir.join("f")).replace('"', "\\\"")));
}

#[test]
fn insert_file_contents_refuses_to_toggle_a_buffer_sharing_its_text() {
    let dir: PathBuf = std::env::temp_dir().join(format!("romacs-ifc-hooktext-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("file"), b"file").unwrap();
    let file = lisp(&dir.join("file"));
    let mut vm = gnu_ert_vm::bootstrapped();
    // A buffer sharing its text is refused (VM2-INDIRECT1) before the
    // decision changes its text or undo list.
    let shared = template::fill(r#"(progn (set-buffer-multibyte t) (buffer-enable-undo) (make-indirect-buffer (current-buffer) "ifc-clone") (let ((first-change-hook (list (lambda () (insert "hook"))))) (list (condition-case e (insert-file-contents FILE) (error (cadr e))) (buffer-string) (eq buffer-undo-list t))))"#,
        &[("FILE", &file)]);
    let refused = romacs(&mut vm, &shared);
    let _ = std::fs::remove_dir_all(&dir);
    let expected = r#"("Romacs VM insert-file-contents unibyte toggle of a buffer sharing its text is unsupported" "hook" nil)"#;
    assert_eq!(refused, serde_json::to_string(expected).unwrap());
}
