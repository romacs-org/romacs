use romacs_vm::Vm;
#[path = "support/own_test.rs"]
mod own_test;
#[test]
fn quote_nesting_is_bounded_in_child_process() {
 for shape in ["cycle", "deep"] {
  let status=std::process::Command::new(std::env::current_exe().unwrap())
   .args(["--exact", &own_test::name(module_path!(), "quote_nesting_child"), "--nocapture"])
   .env("ROMACS_PRINT_DEPTH_CHILD",shape).status().unwrap();
  assert!(status.success(), "quote nesting must signal instead of aborting: {shape}: {status}");
 }
}
#[test]
fn quote_nesting_child() {
 let Ok(shape)=std::env::var("ROMACS_PRINT_DEPTH_CHILD") else { return; };
 let mut vm=Vm::new();
 let source=if shape=="cycle" { "(let ((x (list 'quote nil))) (setcar (cdr x) x) (prin1-to-string x))" }
 else { "(let ((x 'a) (i 0)) (while (< i 5000) (setq x (list 'quote x) i (1+ i))) (prin1-to-string x))" };
 assert!(vm.eval_source(source).is_err(), "unsupported quote depth must refuse");
}
#[test]
fn printing_inventory() {
 let mut vm=Vm::new();
 for name in ["prin1", "princ", "prin1-to-string", "terpri", "print", "write-char", "flush-standard-output", "print--preprocess"] {
  let source=format!("(list (fboundp '{name}) (functionp '{name}))");
  println!("{name}: {}",vm.eval_source(&source).unwrap().display().unwrap());
 }
}
fn check(source: &str, expected: &str) {
 let mut vm=Vm::new();
 assert_eq!(vm.eval_source(source).map(|v|v.display().unwrap()),Ok(expected.into()),"{source}");
}
#[test]
fn princ_unquoted_character_stream() {
 check("(let ((out nil)) (list (princ \"λ\\n\" (lambda (c) (setq out (cons c out)))) (nreverse out)))", "(\"λ\\n\" (955 10))");
}
#[test]
fn terpri_newline_return_and_ensure_error() {
 check("(let ((out nil)) (list (terpri (lambda (c) (setq out (cons c out)))) out))", "(t (10))");
 check("(condition-case e (terpri (lambda (c) nil) t) (error (car e)))", "error");
}
#[test]
fn print_delimits_quoted_object() {
 check("(let ((out nil)) (list (print \"x\" (lambda (c) (setq out (cons c out)))) (nreverse out)))", "(\"x\" (10 34 120 34 10))");
}
#[test]
fn write_char_emits_one_character_and_returns_it() {
 check("(let ((out nil)) (list (write-char 955 (lambda (c) (setq out (cons c out)))) out))", "(955 (955))");
 check("(condition-case e (write-char 'bad (lambda (c) nil)) (error e))", "(wrong-type-argument fixnump bad)");
}
#[test]
fn flush_standard_output_returns_nil() { check("(flush-standard-output)", "nil"); }
#[test]
fn printer_controls() {
 check("(let ((print-length 1)) (prin1-to-string '(1 2 3)))", "\"(1 ...)\"");
 check("(let ((print-level 1)) (prin1-to-string '(1 (2 (3)))))", "\"(1 ...)\"");
 check("(let ((print-quoted t)) (prin1-to-string '(quote x)))", "\"'x\"");
 check("(let ((print-escape-nonascii t)) (prin1-to-string (unibyte-string 255)))", "\"\\\"\\\\377\\\"\"");
}
#[test]
fn printer_circle_shared_and_self() {
 check("(let ((print-circle t) (x (list 'a))) (prin1-to-string (list x x)))", "\"(#1=(a) #1#)\"");
 check("(let ((print-circle t) (x (list 'a))) (setcdr x x) (prin1-to-string x))", "\"#1=(a . #1#)\"");
}

#[test]
fn cyclic_tail_offsets_respect_print_length() {
    check(
        "(let ((x (list 1 2)))
           (setcdr (cdr x) x)
           (list (prin1-to-string x)
                 (let ((print-length 4)) (prin1-to-string x))
                 (let ((print-length 2) (print-circle t)) (prin1-to-string x))))",
        r##"("(1 2 1 2 . #2)" "(1 2 1 2 ...)" "#1=(1 2 . #1#)")"##,
    );
    check(
        "(let ((x (list 0 1 2 3 4)))
           (setcdr (nthcdr 4 x) (cdr x))
           (prin1-to-string x))",
        r#""(0 1 2 3 4 1 2 3 4 1 . #6)""#,
    );
}

#[test]
fn cyclic_backtrace_arguments_distinguish_tail_offset_from_depth() {
    check(
        r#"(progn
             (defun show-args (x y)
               (backtrace-frame--internal
                (lambda (_evald _fun args _flags) (format "%s|%S" args args))
                0 'show-args))
             (let ((x (list "a")) (y (list nil)))
               (setcdr x x)
               (setcar y y)
               (show-args x y)))"#,
        r#""((a . #0) (#1))|((\"a\" . #0) (#1))""#,
    );
}

#[test]
fn output_functions_are_indirectly_callable() {
 check("(let* ((out nil) (sink (lambda (c) (setq out (cons c out))))) (list (funcall #'prin1 7 sink) (funcall #'princ 8 sink) (funcall #'print 9 sink) (funcall #'terpri sink) (funcall #'write-char 955 sink) (nreverse out)))", "(7 8 9 t 955 (55 56 10 57 10 10 955))");
}
#[test]
fn prin1_quotes_and_returns_input() {
 let mut vm=Vm::new();
 let got=vm.eval_source("(let ((out nil)) (let ((x (list \"λ\\n\"))) (list (eq x (prin1 x (lambda (c) (setq out (cons c out))))) (nreverse out))))").map(|v|v.display().unwrap());
 assert_eq!(got,Ok("(t (40 34 955 10 34 41))".into()),"prin1 quotes strings, emits characters, and returns original object");
}

#[test]
fn an_octal_escape_sees_the_digit_after_a_poll_boundary() {
    check(r#"(let* ((print-escape-control-characters t)
                    (prefix (make-string 16383 ?x))
                    (text (concat prefix (string 1 ?7 1 ?8 1))))
               (equal (prin1-to-string text)
                      (concat "\"" prefix "\\0017\\18\\1\"")))"#, "t");
}
/// Text marked `romacs-secret` prints as `print-secrets` says, wherever in
/// the value it is; what is not marked prints as ever.
#[test]
fn print_secrets_hides_marked_text_wherever_it_is() {
 let bound = "(let* ((s (propertize \"λ\\\"x\" 'romacs-secret t)) (mixed (concat \"ab\" s \"c\")) (print-secrets 'star)) ";
 check(&format!("{bound}(list (prin1-to-string s) (prin1-to-string s t) (prin1-to-string mixed) (format \"%S\" mixed)))"),
       "(\"\\\"***\\\"\" \"***\" \"\\\"ab***c\\\"\" \"\\\"ab***c\\\"\")");
 // No property of a string holding one is printed, of its other text neither:
 // a checksum of the secret beside its stars tells of it.
 check(&format!("{bound}(put-text-property 0 1 'sum \"c0ffee\" s) (list (prin1-to-string s) (prin1-to-string (concat (propertize \"a\" 'face 'bold) s)) \
        (prin1-to-string (propertize \"a\" 'k s 'face 'bold))))"),
       "(\"\\\"***\\\"\" \"\\\"a***\\\"\" \"#(\\\"a\\\" 0 1 (k \\\"***\\\" face bold))\")");
 // Every container the printer enters, a char-table and shared structure too;
 // a closure prints as `#<interpreted-function>`, without what it captured.
 let held = "(let* ((s (propertize \"hunter2\" 'romacs-secret t)) (h (make-hash-table)) (c (make-char-table 'x)) (l (list s))) \
             (puthash 1 s h) (aset c ?a s) (setcdr l l) ";
 let each = "(let ((print-circle t) (seen nil) \
                       (todo (list s (concat \"a\" s) (cons 1 s) (vector s) h c l (record 'r s) (propertize \"a\" 'k s) \
                                   (make-interpreted-closure nil '(k) (list (cons 'k s))) '(1 \"a\")))) \
                   (while todo \
                     (setq seen (cons (condition-case e (string-search \"hunter2\" (prin1-to-string (car todo))) (print-secret (if (cdr e) e 'refused)) (error e)) seen) \
                           todo (cdr todo))) \
                   (nreverse seen)))";
 check(&format!("{held}(let ((print-secrets nil)) {each})"), "(refused refused refused refused refused refused refused refused refused nil nil)");
 check(&format!("{held}(let ((print-secrets 'star)) {each})"), "(nil nil nil nil nil nil nil nil nil nil nil)");
 // `princ` to a buffer, whose plain strings are inserted as they are.
 check(&format!("{held}(let ((print-secrets nil)) (with-temp-buffer (list (condition-case nil (princ s (current-buffer)) (print-secret 'refused)) (buffer-size)))))"),
       "(refused 0)");
 check(&format!("{held}(let ((print-secrets nil)) (list (condition-case e (format \"%S\" s) (print-secret e)) (condition-case e (format-message \"%S\" s) (print-secret e)))))"),
       "((print-secret) (print-secret))");
 // Unbound: printed with its mark, as any property.
 check("(prin1-to-string (propertize \"a\" 'romacs-secret t))", "\"#(\\\"a\\\" 0 1 (romacs-secret t))\"");
}
/// A star next to characters that are printed escaped: read back, the text is
/// as long as it was, and the rest of it the same.
#[test]
fn a_starred_text_reads_back_with_its_length() {
 check("(let* ((secret (propertize \"\\\"\\\\\\n\\0é\" 'romacs-secret t)) (text (concat \"\\\"\\\\\" secret \"7\\\\\\\"\\n\" secret \"\\0\")) \
        (print-escape-newlines t) (print-escape-control-characters t) (print-secrets 'star)) \
        (equal (read (prin1-to-string text)) \"\\\"\\\\*****7\\\\\\\"\\n*****\\0\"))", "t");
}
/// The mark is read as `get-text-property` reads it, through a `category`,
/// an alias and the defaults, and `romacs-secret-string-p`'s
/// `text-property-not-all` finds it in the same strings.
#[test]
fn print_secrets_reads_the_mark_as_get_text_property_does() {
 let each = "(progn (put 'sealed 'romacs-secret t) (put 'open 'romacs-secret nil) \
   (let ((seen nil) (loop (list 'a 1)) (char-property-alias-alist '((romacs-secret hidden)))) \
     (setcdr (cdr loop) loop) (setplist 'looped loop) \
     (dolist (s (list (propertize \"ab\" 'category 'sealed) (propertize \"ab\" 'hidden t) (concat \"a\" (propertize \"b\" 'category 'sealed)) \
                      (propertize \"ab\" 'category 'sealed 'romacs-secret nil) (propertize \"ab\" 'category 'open) (propertize \"ab\" 'category 5) \
                      (propertize \"ab\" 'category 'looped) (propertize \"ab\" 'face 'bold) \"ab\") (nreverse seen)) \
       (setq seen (cons (list (let ((print-secrets 'star)) (substring-no-properties (car (read-from-string (prin1-to-string s))))) \
                              (let ((print-secrets nil)) (condition-case nil (progn (prin1-to-string s) 'printed) (print-secret 'refused))) \
                              (and (text-property-not-all 0 2 'romacs-secret nil s) t)) seen)))))";
 check(each, "((\"**\" refused t) (\"**\" refused t) (\"a*\" refused t) (\"ab\" printed nil) (\"ab\" printed nil) (\"ab\" printed nil) \
   (\"ab\" printed nil) (\"ab\" printed nil) (\"ab\" printed nil))");
 check("(let ((default-text-properties '(romacs-secret t)) (print-secrets 'star) (s (concat \"a\" (propertize \"b\" 'face 'bold) (propertize \"c\" 'romacs-secret nil)))) \
         (list (prin1-to-string s) (text-property-not-all 0 3 'romacs-secret nil s) (prin1-to-string \"plain\")))",
       "(\"\\\"**c\\\"\" 0 \"\\\"plain\\\"\")");
}
/// What only the properties of a starred string share is no shared structure
/// of the print: nothing prints it, and no label tells of it.
#[test]
fn a_starred_text_s_properties_take_no_label() {
 check("(let* ((shared (list 1)) (s (propertize \"ab\" 'romacs-secret t 'k shared)) (print-circle t) (print-secrets 'star)) \
         (prin1-to-string (list s shared (copy-sequence s))))", "\"(\\\"**\\\" (1) \\\"**\\\")\"");
}
/// `print-secrets` t is GNU's print, the mark a property as any: what the
/// pinned GNU prints for each.
#[test]
fn print_secrets_t_prints_as_gnu() {
 for bind in ["", "(print-secrets t)"] {
  let marked = r#"#("a\"b" 0 3 (romacs-secret t))"#;
  for (value, printed) in [
   ("(list s)", format!("({marked})")),
   ("(vector (concat \"x\" s))", r#"[#("xa\"b" 1 4 (romacs-secret t))]"#.into()),
   ("(record 'r s)", format!("#s(r {marked})")),
   ("(let ((h (make-hash-table))) (puthash 1 s h) h)", format!("#s(hash-table data (1 {marked}))")),
   ("(propertize \"k\" 'p s)", format!("#(\"k\" 0 1 (p {marked}))")),
   ("(propertize \"k\" 'category 'print-secrets-sealed)", r#"#("k" 0 1 (category print-secrets-sealed))"#.into()),
  ] {
   check(&format!("(let ((s (propertize \"a\\\"b\" 'romacs-secret t)) {bind}) (put 'print-secrets-sealed 'romacs-secret t) (string= (prin1-to-string {value}) {printed:?}))"), "t");
  }
 }
}
/// A print that failed gives its labels back.
#[test]
fn a_refused_print_leaves_no_labels() {
 check("(let* ((s (propertize \"hunter2\" 'romacs-secret t)) (print-circle t) (print-continuous-numbering t) (print-number-table nil) (print-secrets nil) (shared (list 1))) \
        (list (condition-case nil (prin1-to-string (list shared shared s)) (print-secret 'refused)) (prin1-to-string (list shared shared))))", "(refused \"(#1=(1) #1#)\")");
}
