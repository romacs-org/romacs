//! editfns.c fields against pinned GNU: `find_field`'s stickiness through
//! get-pos-property, `boundary` fields, constrain-to-field's ESCAPE-FROM-EDGE,
//! ONLY-IN-LINE and INHIBIT-CAPTURE-PROPERTY, inhibit-field-text-motion, and
//! the motion that respects fields (line-beginning-position,
//! line-end-position, beginning-of-line, end-of-line, forward-word), with
//! textprop.c previous-single-char-property-change, `find_field`'s scan.
use romacs_vm::Vm;
include!("support/eval.rs");

/// A field's edge bounds a line's only where no newline lies between them
/// (ONLY-IN-LINE). Pinned GNU's answers at every position of a text with a
/// field that ends in its line and one that spans a newline.
#[test]
fn a_field_bounds_a_line_up_to_its_newline() {
    const WHOLE: &str = "((1 5 10 1 1 19) (1 5 10 1 1 19) (1 5 10 1 1 19) (1 5 10 1 1 19) \
         (1 5 10 1 1 19) (5 9 10 5 5 19) (5 9 10 5 5 19) (5 9 10 5 5 19) \
         (5 9 10 5 5 19) (10 10 14 9 5 19) (10 13 14 9 1 19) (10 13 14 9 1 19) \
         (10 13 14 9 1 19) (14 18 19 13 1 19) (14 18 19 13 1 19) (14 18 19 13 1 19) \
         (14 18 19 13 1 19) (14 18 19 13 1 19) (19 19 19 18 1 19))";
    const NARROWED: &str = "((5 9 13 5 5 18) (5 9 13 5 5 18) (5 9 13 5 5 18) (5 9 13 5 5 18) \
         (5 9 13 5 5 18) (9 12 13 9 9 18) (9 12 13 9 9 18) (9 12 13 9 9 18) \
         (13 14 17 12 9 18) (13 14 17 12 9 18) (14 16 17 12 5 17) (14 16 17 12 5 17) \
         (17 17 18 16 5 17) (17 18 18 16 5 18))";
    for (insert, expected) in [
        (r#"(insert "pé> é in\nmid\nlast\n")"#, WHOLE),
        (r#"(progn (insert "xx\npé> é in\nmid\nlast\nyy") (narrow-to-region 5 18))"#, NARROWED),
        (r#"(insert "p" (string-to-multibyte (unibyte-string 200)) "> " (string-to-multibyte (unibyte-string 255)) " in\nmid\nlast\n")"#, WHOLE),
        (r#"(progn (set-buffer-multibyte nil) (insert "p" 233 "> " 233 " in\nmid\nlast\n"))"#, WHOLE),
    ] {
        let mut vm = Vm::new();
        let source = format!(r"(progn {insert}
            (put-text-property (point-min) (+ (point-min) 4) 'field 'prompt)
            (put-text-property (+ (point-min) 9) (+ (point-min) 12) 'field 'crossing)
            (let ((p (point-min)) rows)
              (while (<= p (point-max))
                (goto-char p)
                (setq rows (cons (list (line-beginning-position) (line-end-position)
                                       (line-beginning-position 2) (line-end-position 0)
                                       (constrain-to-field (point-min) p nil t)
                                       (constrain-to-field (point-max) p nil t))
                                 rows)
                      p (1+ p)))
              (nreverse rows)))");
        let value = eval_display(&mut vm, &source);
        assert_eq!(value.as_deref(), Ok(expected), "{insert}");
    }
}
