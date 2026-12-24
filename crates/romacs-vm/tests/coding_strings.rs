#[path = "support/gnu_batch.rs"]
mod gnu_batch;
use romacs_vm::Vm;
include!("support/eval.rs");

const SETUP: &str = r"
(define-coding-system-internal 'coding-string-utf8 85 'utf-8 nil t nil nil nil nil 0 nil nil nil nil)
(define-coding-system-internal 'coding-string-raw 82 'raw-text nil t nil nil nil nil 0 t nil nil)
(define-coding-system-internal 'coding-string-multi 77 'raw-text nil t nil nil nil nil 0 nil nil 'unix)
(define-coding-system-internal 'coding-string-bom 66 'utf-8 nil nil nil nil nil nil 0 nil nil 'unix t)
(define-coding-system-alias 'coding-string-alias 'coding-string-utf8)
";

// VM2-CODING-DOS-LOOKAHEAD: keep the byte GNU reads past on retry or EOF.
const DOS_LOOKAHEAD: &[(&str, &str)] = &[
    ("(unibyte-string 13 195)", "[13 4194243]"),
    ("(unibyte-string 13 244)", "[13 4194292]"),
    ("(unibyte-string 13 244 128)", "[13 4194292 4194176]"),
    ("(unibyte-string 13 195 65)", "[13 4194243 65]"),
    ("(unibyte-string 13 255 65)", "[13 4194303 65]"),
    ("(unibyte-string 13 13)", "[13 13]"),
    ("(unibyte-string 13 195 13 10)", "[13 4194243 10]"),
    ("(string 13 4194243 233)", "[13 4194243 233]"),
    ("(string 13 4194243 4194303)", "[13 4194243 4194303]"),
    ("(string 13 4194243 4194175 65 66)", "[13 4194243 4194175 65 66]"),
    ("(unibyte-string 97 13 255 98 13 10)", "[97 13 4194303 98 10]"),
];

#[test]
fn nil_coding_and_utf8_roundtrip_are_real_conversions() {
    let mut vm = Vm::new();
    vm.eval_source(SETUP).unwrap();
    let source = r#"(let* ((s "λé\0x") (encoded (encode-coding-string s 'coding-string-utf8)) (decoded (decode-coding-string encoded 'coding-string-utf8))) (list (multibyte-string-p encoded) (vconcat encoded) (equal decoded s) last-coding-system-used))"#;
    assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), "(nil [206 187 195 169 0 120] t coding-string-utf8)");
    let source = r#"(let ((s (propertize "ascii" 'p t))) (list (eq s (encode-coding-string s nil t)) (eq s (decode-coding-string s nil t)) (get-text-property 0 'p (decode-coding-string s nil)) last-coding-system-used))"#;
    assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), "(t t t no-conversion)");
}

#[test]
fn lazy_coding_definitions_keep_arguments_and_bindings_across_collection() {
    let mut vm = Vm::new();
    vm.set_collection_floor(1);
    let source = r#"(progn
      (setq coding-observed nil inhibit-redisplay nil)
      (defun coding-observe () (setq coding-observed inhibit-redisplay))
      (put 'coding-string-lazy 'coding-system-define-form
        '(progn (garbage-collect) (coding-observe)
          (define-coding-system-internal 'coding-string-lazy 85 'utf-8 nil t nil nil nil nil 0 nil nil 'unix nil)))
      (fset 'check-coding-system (lambda (&rest args) (error "mutable cell must not run")))
      (list (vconcat (encode-coding-string (concat "λ" "é") 'coding-string-lazy))
            coding-observed inhibit-redisplay
            (get 'coding-string-lazy 'coding-system-define-form)))"#;
    assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), "([206 187 195 169] t nil nil)");
    let source = r#"(let ((last-coding-system-used 'keep) (inhibit-redisplay nil))
      (put 'coding-string-bad 'coding-system-define-form '(progn (garbage-collect) (error "failed definition")))
      (list (condition-case e (encode-coding-string "λ" 'coding-string-bad) (error (car e)))
            inhibit-redisplay last-coding-system-used))"#;
    assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), "(coding-system-error nil keep)");
}

#[test]
fn utf8_dos_round_trips_bytes_after_cr() {
    let mut vm = Vm::new();
    vm.eval_source(SETUP).unwrap();
    for tail in ["13", "13 13", "13 10", "13 255", "13 195 65", "13 244 128"] {
        let source = format!("(let ((bytes (unibyte-string 97 {tail})) (coding 'coding-string-utf8-dos))
            (equal bytes (encode-coding-string (decode-coding-string bytes coding) coding)))");
        assert!(vm.eval_source(&source).unwrap().is_t(), "{tail}");
    }
}

#[test]
fn utf8_dos_lookahead_and_unibyte_internal_escapes() {
    let mut vm = Vm::new();
    vm.eval_source(SETUP).unwrap();
    for (source, expected) in DOS_LOOKAHEAD {
        let expression = format!("(list (vconcat (decode-coding-string {source} 'coding-string-utf8-dos)) last-coding-system-used)");
        let result = eval_display(&mut vm, &expression).unwrap();
        assert_eq!(result, format!("({expected} coding-string-utf8-dos)"), "{source}");
    }
    for (source, expected) in [
        ("(decode-coding-string (string 13 233) 'coding-string-utf8-dos)", "[13]"),
        ("(decode-coding-string (unibyte-string 13 195 169) 'coding-string-utf8-dos)", "[13 233]"),
        ("(encode-coding-string (unibyte-string 192 160) 'coding-string-utf8-unix)", "[160]"),
        ("(encode-coding-string (unibyte-string 193 191) 'coding-string-utf8-unix)", "[255]"),
    ] {
        let expression = format!("(vconcat {source})");
        assert_eq!(vm.eval_source(&expression).unwrap().display().unwrap(), expected, "{expression}");
    }
}

#[test]
fn external_utf8_accepts_five_byte_forms_of_byte8_characters() {
    let mut vm = Vm::new();
    vm.eval_source(SETUP).unwrap();
    for (bytes, expected) in [
        ("248 143 191 189 191", "[4194175]"),
        ("248 143 191 190 128", "[4194176]"),
        ("248 143 191 191 191", "[4194303]"),
    ] {
        let source = format!("(vconcat (decode-coding-string (unibyte-string {bytes}) 'coding-string-utf8-unix))");
        assert_eq!(vm.eval_source(&source).unwrap().display().unwrap(), expected, "{source}");
    }
}
