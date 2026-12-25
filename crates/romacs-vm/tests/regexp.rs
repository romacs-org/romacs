use romacs_vm::Vm;
include!("support/eval_printed.rs");

#[test]
fn binary_match_data_uses_integer_registers() {
    let mut vm = Vm::new();
    let actual = match vm.eval_source("(with-temp-buffer (set-buffer-multibyte nil) (insert \"ab\") (goto-char 1) (looking-at \"ab\") (list (match-data) (match-beginning 0) (match-end 0)))") {
        Ok(v) => v.display().unwrap(),
        Err(e) => format!("VM error: {e}"),
    };
    assert_eq!(actual, "((1 3) 1 3)", "binary match-data integers");
}

#[test]
fn cyclic_match_data_reuse_is_bounded() {
    let mut vm = Vm::new();
    let result = vm.eval_source("(progn (string-match \"a\" \"a\") (let ((r (list 0))) (setcdr r r) (condition-case e (match-data nil r) (error e))))").unwrap();
    assert_eq!(
        result.display().unwrap(),
        "(error \"Circular match-data reuse list\")",
        "bounded match-data reuse"
    );
}

#[test]
fn match_string_after_actual_compaction() {
    let mut vm = Vm::new();
    vm.set_gc_moving(true);
    vm.set_collection_floor(usize::MAX);
    vm.eval_source("(dotimes (i 80) (copy-sequence \"dead\")) (setq subject (copy-sequence \"αabcβ\")) (string-match \"\\\\(ab\\\\)c\" subject)").unwrap();
    let old = format!("{:?}", vm.eval_source("subject").unwrap());
    let before = vm.heap_stats().collections;
    vm.collect_garbage();
    let new = format!("{:?}", vm.eval_source("subject").unwrap());
    assert_ne!(old, new, "fixture must move the source string");
    assert!(vm.heap_stats().collections > before, "fixture must collect");
    vm.set_collection_floor(1);
    let actual = match vm.eval_source("(list (match-string 0 subject) (match-string 1 subject) (match-beginning 0) (match-end 0))") {
        Ok(v) => v.display().unwrap(),
        Err(e) => format!("VM error: {e}"),
    };
    assert_eq!(actual, "(\"abc\" \"ab\" 1 4)", "moving-GC match-string");
}

/// Properties lie in the whole buffer, a search in the narrowed part of it,
/// piece by piece: each is a descriptor, a table or neither, some across a
/// seam.
#[test]
fn searches_in_a_narrowing_read_each_syntax_property_where_it_stands() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let found = eval_printed(&mut vm, r#"(prin1-to-string (with-temp-buffer
      (let ((parse-sexp-lookup-properties t) (table (copy-syntax-table)) (i 0) (out nil))
        (modify-syntax-entry ?- "w" table)
        (modify-syntax-entry ?e "_" table)
        (while (< i 9000) (insert "é-d ef;-h\n") (setq i (1+ i)))
        (setq i (- (point-max) 8))
        (while (> i 40)
          (put-text-property i (+ i 1 (% i 7)) 'syntax-table (nth (% i 4) (list '(2) table '(1) nil)))
          (setq i (- i 11 (% i 13))))
        (dolist (from '(5 40))
          (narrow-to-region from (- (point-max) 6))
          (dolist (rx '("\\`\\w" "\\w-+\\w" "\\_<\\w+\\_>" "\\s_+" "\\sw+;\\=?" "\\S-+$" "\\b;\\b"))
            (let ((h 0) (n 0))
              (goto-char (point-min))
              (while (re-search-forward rx nil t)
                (setq n (1+ n) h (% (+ (* h 31) (match-beginning 0) (* 7 (point))) 1000000007)))
              (goto-char (point-max))
              (while (re-search-backward rx nil t)
                (setq n (1+ n) h (% (+ (* h 31) (match-end 0) (* 7 (point))) 1000000007)))
              (setq out (cons (list from rx n h) out)))))
        out)))"#).unwrap();
    // From, pattern, matches both ways, and a sum of where they lie.
    assert_eq!(found, concat!(
        r#"((40 "\\b;\\b" 1876 140612027) (40 "\\S-+$" 17595 20458970) "#,
        r#"(40 "\\sw+;\\=?" 16408 364091112) (40 "\\s_+" 28866 642049280) "#,
        r#"(40 "\\_<\\w+\\_>" 18580 212491176) (40 "\\w-+\\w" 17396 249417649) (40 "\\`\\w" 0 0) "#,
        r#"(5 "\\b;\\b" 1876 140612027) (5 "\\S-+$" 17603 310222057) "#,
        r#"(5 "\\sw+;\\=?" 16416 144138051) (5 "\\s_+" 28882 715892636) "#,
        r#"(5 "\\_<\\w+\\_>" 18588 581659543) (5 "\\w-+\\w" 17404 469734093) (5 "\\`\\w" 2 1498))"#,
    ));
}
