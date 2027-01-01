use romacs_vm::Vm;

#[test]
fn mixed_raw_octets_and_unicode_follow_d002_without_silent_decoding() {
    // Pinned GNU: "λ\200\303\251\377", multibyte: a unibyte argument's
    // bytes above 127 become raw-byte characters even when they spell UTF-8.
    let mut vm = Vm::new();
    let value = vm.eval_source(r#"(prin1-to-string (list (format "λ%s" (unibyte-string 128 195 169 255)) (multibyte-string-p (format "λ%s" (unibyte-string 128 195 169 255)))))"#).unwrap();
    let printed: String = serde_json::from_str(&value.display().unwrap()).unwrap();
    assert_eq!(printed, r#"("λ\200\303\251\377" t)"#);
    let value = vm
        .eval_source(r#"(format "λ%s" (string-as-multibyte (unibyte-string 195 169)))"#)
        .unwrap();
    assert_eq!(value.display().unwrap(), r#""λé""#);
}

#[test]
fn format_counts_only_emitted_octets_but_keeps_truncated_text() {
    let mut vm = Vm::new();
    for (field, expected) in [
        (r#"(format "%1S" (string #x3fffe9))"#, "(t [34 92 51 53 49 34])"),
        (r#"(format (string-to-multibyte "a%.1s") (string ?b #x3fffe9))"#, "(t [97 98])"),
        (r#"(format (string-to-multibyte "a%.0c") #x3fffff)"#, "(t [97])"),
        (r#"(format (string-to-multibyte "a%.1s") (intern (string ?b #x3fffe9)))"#, "(t [97 98])"),
        (r#"(format "%.0s" "é")"#, "(t [])"),
        (r#"(format "%s%.0c" (unibyte-string 233) ?é)"#, "(t [4194281])"),
        (r#"(format (string-to-multibyte "%c") 4194303)"#, "(nil [255])"),
    ] {
        let form = format!("(let ((s {field})) (list (multibyte-string-p s) (vconcat s)))");
        let result = vm.eval_source(&form).unwrap().display().unwrap();
        assert_eq!(result, expected, "{field}");
    }
}

#[test]
fn raw_template_bytes_stay_separate_when_a_field_requires_unicode() {
    let mut vm = Vm::new();
    for (source, expected) in [
        (r#"(format (unibyte-string 255 37 115) "λ")"#, "[4194303 955]"),
        ("(format (unibyte-string 195 169 37 99) 945)", "[4194243 4194217 945]"),
        ("(format (unibyte-string 195 169 37 99) 111)", "[195 169 111]"),
    ] {
        let value = vm.eval_source(&format!("(vconcat {source})")).unwrap();
        assert_eq!(value.display().unwrap(), expected, "{source}");
    }
}

#[test]
fn percent_s_accepts_both_unibyte_constructors() {
    let mut vm = Vm::new();
    for source in [
        r#"(format "%s" (unibyte-string 104 105))"#,
        r#"(format "%s" (string-to-unibyte "hi"))"#,
    ] {
        let result = vm.eval_source(source);
        assert!(result.is_ok(), "{source}: {result:?}");
        assert_eq!(result.unwrap().display().unwrap(), r#""hi""#);
    }
}

#[test]
fn direct_unibyte_format_preserves_octets_not_utf8() {
    let mut vm = Vm::new();
    for source in [
        r#"(format "%s" (unibyte-string 128 195 169 255))"#,
        r"(format (unibyte-string 37 115) (unibyte-string 128 195 169 255))",
        r#"(format "%s" (unibyte-string 195 169))"#,
    ] {
        let value = vm.eval_source(source).unwrap();
        let expected: &[u8] = if source.contains("128") {
            &[128, 195, 169, 255]
        } else {
            &[195, 169]
        };
        assert_eq!(value.bytes().unwrap(), expected, "{source}");
    }
}

#[test]
fn quoted_and_nested_unibyte_format_uses_gnu_octal_escapes() {
    let mut vm = Vm::new();
    for (source, expected) in [
        (r#"(format "%S" (unibyte-string 104 105))"#, "\"hi\""),
        (r#"(format "%s" (list (unibyte-string 104 105)))"#, "(hi)"),
        (
            r#"(format "%S" (unibyte-string 128 195 169 255))"#,
            "\"\\200\\303\\251\\377\"",
        ),
        (
            r#"(format "%s" (list (unibyte-string 128 195 169 255)))"#,
            "(\\200\\303\\251\\377)",
        ),
        (
            r#"(format "%S" (list (unibyte-string 104 105)))"#,
            "(\"hi\")",
        ),
    ] {
        let value = vm.eval_source(source).unwrap();
        let printed = value.display().unwrap();
        let text: String = serde_json::from_str(&printed).unwrap();
        assert_eq!(text, expected, "{source}");
    }
}

/// `styled_format` prints a %S argument with prin1 and a non-string %s one
/// with princ (editfns.c:3693), so the printer and its variables decide:
/// a newline, TAB or other control character prints raw unless
/// `print-escape-newlines`, and `print-length` holds. The expected list
/// is what pinned GNU's `equal` accepted for the same forms.
#[test]
fn percent_s_prints_as_prin1_and_princ_do() {
    let mut vm = Vm::new();
    let value = vm.eval_source(r#"(equal (list (format "%S" "a\nb")
             (format "%S" "t\te\eu\177")
             (format "%S" "é\"\\")
             (format "%S" '("a\nb" sym 1.5 [v "w\n"]))
             (format "%s" '("a\nb" "c"))
             (let ((print-escape-newlines t)) (format "%S" "a\nb\fc"))
             (let ((print-length 2)) (format "%S" '(1 2 3 4)))
             (format "%-8S|" "a")
             (format "%S" (unibyte-string 97 200))
             (let ((print-gensym t)) (format "%s %S" (make-symbol "g") (make-symbol "g"))))
        '("\"a\nb\"" "\"t\te\eu\177\"" "\"é\\\"\\\\\"" "(\"a\nb\" sym 1.5 [v \"w\n\"])" "(a\nb c)"
          "\"a\\nb\\fc\"" "(1 2 ...)" "\"a\"     |" "\"a\\310\"" "g #:g"))"#).unwrap();
    assert_eq!(value.display().unwrap(), "t");
}

/// A precision past what Rust formats is an error Lisp can catch: it
/// panicked, which ended the session.
#[test]
fn a_float_precision_past_the_limit_is_an_error() {
    let mut vm = Vm::new();
    for conversion in ["e", "f", "g"] {
        let source = format!(r#"(list (stringp (format "%.65535{conversion}" 1.5)) (condition-case nil (format "%.70000{conversion}" 1.5) (error 'refused)))"#);
        assert_eq!(vm.eval_source(&source).unwrap().display().unwrap(), "(t refused)", "{conversion}");
    }
}
