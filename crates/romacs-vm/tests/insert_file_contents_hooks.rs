//! insert-file-contents runs GNU's change bracket for a read that is not
//! a visit (fileio.c:4889 `prepare_to_modify_buffer`, 5132
//! `signal_after_change`): the before-change hooks at point, the
//! after-change hooks over the inserted text with point before it, the
//! text's insertion hooks and first-change-hook. Compared against pinned GNU.
use romacs_vm::Vm;
use std::path::{Path, PathBuf};
include!("support/eval.rs");
#[path = "support/gnu_ert_vm.rs"]
mod gnu_ert_vm;
#[path = "support/template.rs"]
mod template;

const SETUP: &str = r#"(set-buffer (get-buffer-create "*ifc-hooks*")) (kill-all-local-variables) (erase-buffer) (set-buffer-modified-p nil) (setq log nil) (defun ifc-log (&rest args) (setq log (cons (append args (list (point) (buffer-string))) log)))"#;

fn oracle(expression: &str) -> String {
    let binary = std::env::var("ROMACS_GNU_ORACLE").expect("pinned GNU oracle");
    let source = format!("(progn {SETUP} (prin1 (prin1-to-string {expression})))");
    let output = std::process::Command::new(&binary).args(["-Q", "--batch", "--eval", &source])
        .env("LANG", "C.UTF-8").output().unwrap();
    assert!(output.status.success(), "{expression}: {}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8(output.stdout).unwrap()
}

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

// A change hook that inserts text before `insert-file-contents' decides the
// coding of an empty buffer: GNU decides over the hook's text with the
// file's bytes read at point (`set-auto-coding-function' sees both), then
// decodes them all as the file's, returning the length of both with point
// at the beginning (fileio.c:5044, decide_coding_unwind). A decision made
// first (`coding-system-for-read') leaves the hook's text alone. Text
// properties are not compared: pinned GNU crashes on a propertized hook text.
// Nor is what the decision sees of non-ASCII text a hook left in a multibyte
// buffer: GNU flips the buffer to unibyte without counting its characters
// again, so it shows a point and a length in characters over bytes.
const HOOKTEXT_CASES: &str = r"
(progn (defvar ms nil) (setq ms nil) (set-buffer-multibyte MB) (buffer-enable-undo) (setq buffer-undo-list nil) (let ((HOOKS (list (lambda (&rest _) HOOK))) (coding-system-for-read CSR) (set-auto-coding-function (lambda (n s) (setq log (and SEEN (list (point) (buffer-string) (mapcar #'marker-position ms)))) (set-auto-coding n s)))) (list (insert-file-contents READ) (buffer-string) (point) log buffer-undo-list enable-multibyte-characters (mapcar #'marker-position ms))))
";

#[test]
fn insert_file_contents_keeps_the_text_a_change_hook_inserted_as_gnu() {
    let dir: PathBuf = std::env::temp_dir().join(format!("romacs-ifc-hooktext-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("file"), b"file").unwrap();
    std::fs::write(dir.join("latin"), b"caf\xe9").unwrap();
    let (file, latin) = (lisp(&dir.join("file")), lisp(&dir.join("latin")));
    let hooks = [
        ("first-change-hook", r#"(insert "hook")"#, "nil", &file),
        ("first-change-hook", r#"(insert "hook") (goto-char 3)"#, "nil", &file),
        ("before-change-functions", r#"(insert "hook")"#, "nil", &file),
        ("first-change-hook", r#"(insert "h\u03bbk")"#, "nil", &latin),
        ("first-change-hook", r#"(insert "hook")"#, "'utf-8", &file),
        // Markers stay where the hook left them while the coding is
        // decided, then go to the beginning, but one advancing on insertion.
        ("first-change-hook", r#"(insert "hook") (setq ms (list (copy-marker 2) (copy-marker 4) (copy-marker 5 t))) (goto-char 3)"#, "nil", &file),
    ];
    let mut vm = gnu_ert_vm::bootstrapped();
    let failures: Vec<String> = ["nil", "t"].iter()
        .flat_map(|mb| hooks.iter().map(move |hook| (mb, hook)))
        .map(|(mb, (var, hook, csr, read))| template::fill(HOOKTEXT_CASES.trim(),
            &[("MB", mb), ("HOOKS", var), ("HOOK", hook), ("CSR", csr), ("READ", read),
              ("SEEN", if *mb == "t" && hook.contains("\\u") { "nil" } else { "t" })]))
        .filter_map(|expression| {
            let (gnu, ours) = (oracle(&expression), romacs(&mut vm, &expression));
            (gnu != ours).then(|| format!("{expression}\n  gnu:    {gnu}\n  romacs: {ours}"))
        })
        .collect();
    // A buffer sharing its text is refused (VM2-INDIRECT1) before the
    // decision changes its text or undo list.
    let shared = template::fill(r#"(progn (set-buffer-multibyte t) (buffer-enable-undo) (make-indirect-buffer (current-buffer) "ifc-clone") (let ((first-change-hook (list (lambda () (insert "hook"))))) (list (condition-case e (insert-file-contents FILE) (error (cadr e))) (buffer-string) (eq buffer-undo-list t))))"#,
        &[("FILE", &file)]);
    let refused = romacs(&mut vm, &shared);
    let _ = std::fs::remove_dir_all(&dir);
    assert!(failures.is_empty(), "{}", failures.join("\n"));
    let expected = r#"("Romacs VM insert-file-contents unibyte toggle of a buffer sharing its text is unsupported" "hook" nil)"#;
    assert_eq!(refused, serde_json::to_string(expected).unwrap());
}
