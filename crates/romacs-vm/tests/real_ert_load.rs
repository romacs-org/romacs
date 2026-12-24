use std::path::Path;
include!("support/eval_printed.rs");
#[path = "real_ert_load/cases.rs"]
mod cases;
#[path = "real_ert_load/files.rs"]
mod files;
#[path = "support/gnu_ert_vm.rs"]
mod gnu_ert_vm;
use gnu_ert_vm::bootstrapped;

fn text(codes: &str) -> String {
    codes.trim_matches(['(', ')']).split_whitespace()
        .filter_map(|n| n.parse::<u32>().ok().and_then(char::from_u32)).collect()
}

#[test]
fn shortdoc_doc_source_loads_builtin_groups_once() {
    let mut vm = bootstrapped();
    assert!(vm.eval_source("(autoloadp (symbol-function 'define-short-documentation-group))").unwrap().is_t());
    let source = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../lisp/help/shortdoc-doc.el")
        .canonicalize().unwrap();
    let from = vm.load_steps().len();
    vm.load_file(&source).unwrap();
    let entries = vm.load_steps()[from..].iter()
        .filter(|step| step.ordinal == 1 && vm.load_step_file(step) == source)
        .count();
    assert_eq!(entries, 1, "shortdoc-doc started loading {entries} times");
    assert!(vm.eval_source("(and (featurep 'shortdoc) (featurep 'shortdoc-doc)
                                 (consp (assq 'alist shortdoc--groups)))").unwrap().is_t());
}

#[test]
fn complete_gnu_ert_dependency_closure() {
    let mut vm = bootstrapped();
    assert!(vm.load_report()["steps"].as_array().unwrap().iter().all(|step| step["status"] == "ok"), "strict ERT bootstrap retained a failed load form");
    assert_eq!(vm.eval_source("(list (featurep 'ert) (fboundp 'ert-run-tests-batch))").unwrap().display().unwrap(), "(t t)");
    assert_eq!(vm.eval_source("(list (featurep 'mule) (fboundp 'sgml-html-meta-auto-coding-function))").unwrap().display().unwrap(), "(t t)");
    assert_eq!(vm.eval_source("(list (function-documentation (lambda () \"Private doc\" nil)) (length (lambda () \"Private doc\" nil)))").unwrap().display().unwrap(), "(\"Private doc\" 5)");
    assert_eq!(vm.eval_source("(let ((function (lambda () \"Private source\" nil))) (mapcar (lambda (circle) (let ((print-circle circle)) (list (equal (prin1-to-string function) (with-output-to-string (cl-prin1 function))) (condition-case nil (progn (copy-sequence function) nil) (wrong-type-argument t))))) '(nil t)))").unwrap().display().unwrap(), "((t t) (t t))", "OPAQUE-GNU-CL-PRINT");
    vm.eval_source("(require 'hfy-cmap)").unwrap();
    assert_eq!(vm.eval_source("(list emacs-major-version emacs-minor-version (with-temp-buffer (insert \"255 250 250\\t\\tsnow\\n248 248 255\\t\\tghost white\\n248 248 255\\t\\tGhostWhite\\n\") (hfy-cmap--parse-buffer (current-buffer))))").unwrap().display().unwrap(), "(32 0 ((\"GhostWhite\" 248 248 255) (\"ghost white\" 248 248 255) (\"snow\" 255 250 250)))");
}

// Cookie-less files decode as pinned GNU decodes them: detection, then the
// ISO-2022 codec or raw bytes as eight-bit characters.
#[test]
fn insert_file_contents_decodes_as_gnu() {
    let mut vm = bootstrapped();
    let dir = std::env::temp_dir().join(format!("rt-insert-refuse-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    // A cookie-less Latin-1 file reads as in pinned GNU: GNU's walk rejects
    // the ISO-2022 categories and finds iso-latin-1 (VM2-FILEIO1).
    let latin = dir.join("latin.txt");
    std::fs::write(&latin, b"caf\xe9\n").unwrap();
    let probe = format!("(with-temp-buffer (insert \"keep\") (goto-char 3) (list (cadr (insert-file-contents {:?})) (buffer-substring-no-properties 1 (point-max)) (point) last-coding-system-used (get-text-property 3 'charset)))", latin.to_str().unwrap());
    assert_eq!(vm.eval_source(&probe).unwrap().display().unwrap(), "(5 \"kecafé\\nep\" 3 iso-latin-1-unix iso-8859-1)");
    // GNU's walk finds iso-2022-7bit, decoded by the ISO-2022 codec; raw
    // bytes GNU keeps as eight-bit characters land in the buffer the same
    // way (VM2-RAWTEXT1). Pinned GNU's answers, the file name aside; the
    // text without properties, as the codec marks the invalid JIS pair
    // "b\n" with a charset property GNU does not (VM2-CODING-ISO2022-CHARSET).
    let cases: [(&[u8], &str, &str); 3] = [
        (b"a\x1b$Bb\n", "3) \"keab\nep\" 3 nil nil t", "3) 3 t t"),
        (b"\xe9\0\xff\0", "4) \"ke\\351\u{0}\\377\u{0}ep\" 3 nil nil t", "4) 4 t t"),
        (b"\xc3", "1) \"ke\\303ep\" 3 nil nil t", "1) 1 t t"),
    ];
    for (index, (bytes, inserted, empty_result)) in cases.into_iter().enumerate() {
        let file = dir.join(format!("case-{index}.txt"));
        std::fs::write(&file, bytes).unwrap();
        let name = format!("{:?}", file.to_str().unwrap());
        let probe = format!("(prin1-to-string (with-temp-buffer (insert \"keep\") (goto-char 3) (buffer-enable-undo) (let ((before buffer-undo-list) (lcsu last-coding-system-used)) (list (condition-case e (insert-file-contents {name}) (error (cadr e))) (buffer-substring-no-properties (point-min) (point-max)) (point) (eq buffer-undo-list before) (eq last-coding-system-used lcsu) enable-multibyte-characters))))");
        let actual: String = serde_json::from_str(&vm.eval_source(&probe).unwrap().display().unwrap()).unwrap();
        assert_eq!(actual, format!("(({name} {inserted})"), "{bytes:?}");
        let empty = format!("(with-temp-buffer (list (condition-case e (insert-file-contents {name}) (error (cadr e))) (buffer-size) enable-multibyte-characters buffer-undo-list))");
        let actual = vm.eval_source(&empty).unwrap().display().unwrap();
        assert_eq!(actual, format!("(({name} {empty_result})"), "empty {bytes:?}");
    }
    // VM2-IFC-HELD1: the decision phase holds the empty buffer's markers, so
    // set-auto-coding-function may not make it multibyte; the markers survive.
    let file = dir.join("held.txt");
    std::fs::write(&file, b"hi\n").unwrap();
    let probe = format!("(with-temp-buffer (let ((m (point-marker)) (set-auto-coding-function (lambda (&rest _) (set-buffer-multibyte t)))) (list (condition-case e (save-excursion (insert-file-contents {:?})) (error (cadr e))) (point) (marker-position m) (buffer-size) enable-multibyte-characters)))", file.to_str().unwrap());
    assert_eq!(vm.eval_source(&probe).unwrap().display().unwrap(), "(\"cannot decode buffer while insert-file-contents decides its coding\" 1 1 0 t)");
    let _ = std::fs::remove_dir_all(&dir);
}

// Where GNU would build a composition glyph string, a static or an
// automatic one in a displayed buffer, find-composition-internal refuses
// (VM2-COMPOSE1) instead of answering nil.
#[test]
fn find_composition_refuses_compositions_it_cannot_build() {
    let mut vm = bootstrapped();
    for (form, kind) in [
        ("(find-composition-internal 0 1 \"e\\u0301x\" nil)", "with automatic composition"),
        ("(progn (set-window-buffer nil (get-buffer-create \"rt-c\")) (set-buffer \"rt-c\") (insert \"e\\u0301x\") (find-composition-internal 1 nil nil nil))", "with automatic composition"),
        ("(let ((s (copy-sequence \"abc\"))) (put-text-property 0 2 'composition '(2 . ?X) s) (with-temp-buffer (find-composition-internal 0 nil s nil)))", "on a static composition"),
        ("(let ((s (copy-sequence \"abc\"))) (put-text-property 1 2 'composition '(1 . ?X) s) (with-temp-buffer (insert \"xxxx\") (find-composition-internal 0 3 s nil)))", "on a static composition"),
        // The property is found below a narrowing, searching back to LIMIT.
        ("(with-temp-buffer (insert \"abc\") (put-text-property 1 2 'composition '(1 . ?X)) (narrow-to-region 2 4) (find-composition-internal 2 1 nil nil))", "on a static composition"),
        ("(with-temp-buffer (insert \"abc\") (put-text-property 1 2 'composition '(1 . ?X)) (narrow-to-region 2 4) (find-composition-internal 3 1 nil nil))", "on a static composition"),
    ] {
        let actual = vm.eval_source(&format!("(condition-case e {form} (error (cadr e)))")).unwrap().display().unwrap();
        assert_eq!(actual, format!("\"Romacs VM find-composition-internal {kind} is unsupported\""), "{form}");
    }
}

#[test]
fn write_region_refuses_unsupported_conversion_before_opening() {
    let mut vm = bootstrapped();
    let dir = std::env::temp_dir().join(format!("rt-write-refuse-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let setup = r#"(defvar rt-pre-called nil) (defalias 'rt-pre-write (lambda (_from _to) (setq rt-pre-called t) (goto-char (point-min)) (insert "PRE"))) (define-coding-system 'rt-pre-utf-8 "Pre." :coding-type 'utf-8 :mnemonic ?U :charset-list '(unicode) :pre-write-conversion 'rt-pre-write) (define-coding-system 'rt-tbl-utf-8 "Tbl." :coding-type 'utf-8 :mnemonic ?U :charset-list '(unicode) :encode-translation-table (make-translation-table '((?a . ?b))))"#;
    // An own table, and a standard one that is a list of char-tables.
    let cases = [
        ("(coding-system-for-write 'rt-pre-utf-8)", "PREabc", "pre-write-conversion"),
        ("(coding-system-for-write 'rt-tbl-utf-8)", "bbc", "translation table"),
        ("(coding-system-for-write 'utf-8) (standard-translation-table-for-encode (list (make-translation-table '((?a . ?b)))))", "bbc", "translation table"),
    ];
    let binary = std::env::var("ROMACS_GNU_ORACLE").expect("pinned GNU oracle");
    for (index, (coding, gnu_bytes, refusal)) in cases.into_iter().enumerate() {
        let file = dir.join(format!("case-{index}.txt"));
        let write = format!(r#"(let ({coding}) (write-region "abc" nil {:?}))"#, file.to_str().unwrap());
        std::fs::write(&file, b"old\n").unwrap();
        let output = std::process::Command::new(&binary)
            .args(["-Q", "--batch", "--eval", &format!("(progn {setup} {write})")]).output().unwrap();
        assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
        assert_eq!(std::fs::read(&file).unwrap(), gnu_bytes.as_bytes(), "pinned GNU converts {coding}");
        std::fs::write(&file, b"old\n").unwrap();
        let probe = format!("(progn {setup} (list (condition-case e {write} (error (cadr e))) rt-pre-called))");
        let actual = vm.eval_source(&probe).unwrap().display().unwrap();
        assert!(actual.contains(refusal) && actual.ends_with(" nil)"), "{coding}: {actual}");
        assert_eq!(std::fs::read(&file).unwrap(), b"old\n", "{coding} left the destination intact");
    }
    let _ = std::fs::remove_dir_all(&dir);
}

// save-restriction in a narrowed unibyte buffer: the saved bounds move as
// GNU's BEGV and ZV markers do across insertions and deletions, and are
// restored on return, error and throw unless the buffer was killed.
#[test]
fn save_restriction_unibyte_matches_gnu() {
    let mut vm = bootstrapped();
    let setup = r#"(defmacro rt-ub (&rest body)
  `(with-temp-buffer (set-buffer-multibyte nil) (insert "abcdef") (narrow-to-region 3 5) (goto-char 4)
     (list (condition-case e (progn ,@body) (error (list 'E e))) (point-min) (point-max) (point) (save-restriction (widen) (buffer-string)))))"#;
    let source = r#"(prin1-to-string
  (list
   (rt-ub (save-restriction (widen) (goto-char 1) (insert "B") (goto-char 4) (insert "S") (goto-char 7) (insert "E") (goto-char 9) (insert "A") (list (point-min) (point-max))))
   (rt-ub (save-restriction (narrow-to-region 4 4) (insert "in") (buffer-string)))
   (rt-ub (save-restriction (widen) (delete-region 2 4)))
   (rt-ub (save-restriction (widen) (delete-region 4 6)))
   (rt-ub (save-restriction (widen) (delete-region 1 7)))
   (rt-ub (save-restriction (widen) (narrow-to-region 1 2) (error "boom")))
   (rt-ub (catch 'out (save-restriction (widen) (goto-char 6) (insert "x") (throw 'out 'thrown))))
   (rt-ub (save-restriction (narrow-to-region 4 5) (save-restriction (widen) (goto-char 1) (insert "N")) (list (point-min) (point-max))))
   (rt-ub (save-restriction (widen) (goto-char 7) (point)))
   (rt-ub (let ((b (current-buffer))) (prog1 (save-restriction (widen) (set-buffer (get-buffer-create " rt-other")) (list 'other (point-min))) (set-buffer b))))
   (let ((b (generate-new-buffer " rt-ukill"))) (with-current-buffer b (set-buffer-multibyte nil) (insert "abc") (narrow-to-region 2 3)) (list (with-current-buffer b (save-restriction (kill-buffer b) 'done)) (buffer-live-p b)))))"#;
    let binary = std::env::var("ROMACS_GNU_ORACLE").expect("pinned GNU oracle");
    let output = std::process::Command::new(binary).args(["-Q", "--batch", "--eval", setup, "--eval", &format!("(princ {source})")]).output().unwrap();
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    let expected = String::from_utf8(output.stdout).unwrap();
    vm.eval_source(setup).unwrap();
    let actual = eval_printed(&mut vm, source).unwrap();
    assert_eq!(actual, expected);
    // Converting the buffer inside the form carries the saved bounds, as
    // GNU's markers do.
    let converted = r#"(prin1-to-string (with-temp-buffer (set-buffer-multibyte nil) (insert "abc") (narrow-to-region 2 3) (list (condition-case e (save-restriction (widen) (set-buffer-multibyte t)) (error (cadr e))) (point-min) (point-max) enable-multibyte-characters)))"#;
    let output = std::process::Command::new(std::env::var("ROMACS_GNU_ORACLE").unwrap())
        .args(["-Q", "--batch", "--eval", &format!("(princ {converted})")]).output().unwrap();
    let expected = String::from_utf8(output.stdout).unwrap();
    assert_eq!(expected, "(t 2 3 t)");
    let actual = eval_printed(&mut vm, converted).unwrap();
    assert_eq!(actual, expected);
}

#[test]
fn dos_cookie_visit_and_partial_reads_keep_trailing_carriage_returns() {
    let mut vm = bootstrapped();
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("cookie.txt");
    let mut bytes = "-*- coding: utf-8-dos -*-\r\nλ".as_bytes().to_vec();
    bytes.resize((1 << 14) - 1, b'a');
    bytes.extend_from_slice(b"\r\r");
    std::fs::write(&file, &bytes).unwrap();
    let source = format!(r"(let ((file {file:?}) (make-backup-files nil))
      (list (with-current-buffer (find-file-noselect file)
              (set-buffer-modified-p t)
              (let ((require-final-newline nil)) (save-buffer))
              buffer-file-coding-system)
            (let ((coding-system-for-read 'utf-8-dos))
              (mapcar (lambda (end)
                        (with-temp-buffer
                          (insert-file-contents file nil 16383 end)
                          (vconcat (buffer-string))))
                      '(16384 16385)))))");
    let result = eval_printed(&mut vm, &source).unwrap();
    let saved = std::fs::read(&file).unwrap();
    assert_eq!(result, "(utf-8-dos ([13] [13 13]))");
    assert_eq!(saved.len(), bytes.len(), "last bytes {:?}", &saved[saved.len().saturating_sub(8)..]);
    assert_eq!(saved.iter().zip(bytes).position(|(a, b)| *a != b), None);
}
