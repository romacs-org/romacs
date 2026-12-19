use romacs_vm::Vm;
include!("support/eval_signal.rs");

fn shown(vm: &mut Vm, source: &str) -> String {
    eval_signal(vm, source, "ERROR:")
}

#[test]
fn inventory() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    for name in ["elt", "copy-alist", "rassoc", "string-distance", "mapconcat", "sort", "compare-strings", "string-version-lessp", "string-collate-lessp", "string-collate-equalp", "value<", "nthcdr", "aref", "string-search", "safe-length", "length<", "length=", "length>", "regexp-quote", "eql", "funcall", "mapcar"] {
        println!("{name}: {}", shown(&mut vm, &format!("(fboundp '{name})")));
    }
    println!("funcall: {}", shown(&mut vm, "(funcall #'car '(7))"));
    println!("mapcar: {}", shown(&mut vm, "(mapcar #'car '((7) (8)))"));
}

#[test]
fn elt_contract() {
    let mut vm = Vm::new();
    for (source, expected) in [
        ("(elt '(a b c) 1)", "b"),
        ("(elt '(a b c) -1)", "a"),
        ("(elt nil 9)", "nil"),
        ("(elt '(a) 2305843009213693951)", "nil"),
        ("(elt [a b] 1)", "b"),
        ("(elt \"aλ雪😀z\" 2)", "38634"),
        ("(elt (unibyte-string 255 128 97) 1)", "128"),
        ("(elt (string-to-multibyte (unibyte-string 255 128 97)) 1)", "4194176"),
        ("(let ((ct (make-char-table 'test 'default))) (set-char-table-range ct 955 'lambda) (elt ct 955))", "lambda"),
        ("(condition-case e (elt \"a\" 1) (error e))", "(args-out-of-range \"a\" 1)"),
        ("(condition-case e (elt [] 0) (error e))", "(args-out-of-range [] 0)"),
        ("(condition-case e (elt \"\" -1) (error e))", "(args-out-of-range \"\" -1)"),
        ("(condition-case e (elt [a] 2305843009213693951) (error e))", "(args-out-of-range [a] 2305843009213693951)"),
        ("(condition-case e (elt [a] 'bad) (error e))", "(wrong-type-argument fixnump bad)"),
        ("(condition-case e (elt 'bad 'bad-index) (error e))", "(wrong-type-argument sequencep bad)"),
        ("(condition-case e (elt '(a . b) 1) (error e))", "(wrong-type-argument listp b)"),
        ("(condition-case e (elt (make-char-table 'test) -1) (error (list (car e) (car (cdr e)))))", "(wrong-type-argument characterp)"),
        ("(elt '(a) (car (read-from-string \"#x2000000000000000\")))", "nil"),
        ("(elt '(a) (car (read-from-string \"#x-2000000000000001\")))", "a"),
        ("(let ((xs (list 'a 'b 'c))) (setcdr (cdr (cdr xs)) xs) (elt xs (car (read-from-string \"#x2000000000000000\"))))", "c"),
        ("(condition-case e (elt [a] (car (read-from-string \"#x2000000000000000\"))) (error (list (car e) (car (cdr e)))))", "(wrong-type-argument fixnump)"),
        // GNU 32.0.50 (45b0f769): syntax tables are character-table sequences.
        ("(condition-case e (elt (standard-syntax-table) 97) (error (list (car e) (car (cdr e)))))", "(2)"),
        ("(funcall #'elt (standard-syntax-table) 97)", "(2)"),
        ("(funcall #'elt [a b] 1)", "b"),
        ("(let ((xs (list 'a 'b))) (setcdr (cdr xs) xs) (elt xs 2305843009213693951))", "b"),
    ] {
        assert_eq!(shown(&mut vm, source), expected, "elt contract: {source}");
    }
}

#[test]
fn copy_alist_contract() {
    let mut vm = Vm::new();
    for (source, expected) in [
        ("(copy-alist '((a . 1) (b . 2)))", "((a . 1) (b . 2))"),
        ("(copy-alist nil)", "nil"),
        ("(let* ((entry (cons (list 'key) (list 'value))) (atom (vector 1)) (xs (list entry atom)) (ys (copy-alist xs))) (list (eq xs ys) (eq entry (car ys)) (eq (car entry) (car (car ys))) (eq (cdr entry) (cdr (car ys))) (eq atom (car (cdr ys)))))", "(nil nil t t t)"),
        ("(condition-case e (copy-alist '(a . b)) (error e))", "(wrong-type-argument listp b)"),
        ("(condition-case e (copy-alist [a]) (error e))", "(wrong-type-argument listp [a])"),
        ("(let ((xs (list 'a 'b))) (setcdr (cdr xs) xs) (condition-case e (copy-alist xs) (circular-list (list (car e) (eq (car (cdr e)) (cdr xs))))))", "(circular-list t)"),
        ("(funcall #'copy-alist '((a . 2)))", "((a . 2))"),
    ] { assert_eq!(shown(&mut vm, source), expected, "copy-alist contract: {source}"); }
}

#[test]
fn rassoc_contract() {
    let mut vm = Vm::new();
    for (source, expected) in [
        ("(rassoc '(1 2) '((a 1 2) (b 3)))", "(a 1 2)"),
        ("(rassoc nil '(nil a (a) (b . 2)))", "(a)"),
        ("(rassoc 2 '((a . 1) (b . 2)))", "(b . 2)"),
        ("(let* ((entry (cons 'key (list 1 2))) (xs (list entry))) (eq entry (rassoc (list 1 2) xs)))", "t"),
        ("(condition-case e (rassoc 1 '((a . 2) . bad)) (error e))", "(wrong-type-argument listp ((a . 2) . bad))"),
        ("(rassoc 1 '((a . 1) . bad))", "(a . 1)"),
        ("(let ((xs (list (cons 'a 1)))) (setcdr xs xs) (condition-case e (rassoc 2 xs) (circular-list (eq (car (cdr e)) xs))))", "t"),
        ("(funcall #'rassoc 2 '((a . 2)))", "(a . 2)"),
    ] { assert_eq!(shown(&mut vm, source), expected, "rassoc contract: {source}"); }
}

const LONG_ROW: &str = "(let ((s (make-string 70000 ?x)))
  (aset s 65535 ?a) (aset s 65536 ?b) (aset s 65537 ?c)
  (list (string-distance s \"abc\") (string-distance \"abc\" s)
        (string-distance s \"abc\" t) (string-distance (concat s \"λ\") \"abcλ\")))";

#[test]
fn string_distance_contract() {
    let mut vm = Vm::new();
    for (source, expected) in [
        ("(string-distance \"kitten\" \"sitting\")", "3"),
        ("(string-distance \"λ雪\" \"λ😀\")", "1"),
        ("(string-distance \"\" \"λ雪\")", "2"),
        ("(string-distance \"\" \"λ雪\" t)", "5"),
        ("(string-distance (unibyte-string 255) (string-to-multibyte (unibyte-string 255)))", "1"),
        ("(string-distance (unibyte-string 255) (unibyte-string 128))", "1"),
        ("(condition-case e (string-distance 'wrong 'also-wrong) (error e))", "(wrong-type-argument stringp wrong)"),
        ("(condition-case e (string-distance \"ok\" 'wrong) (error e))", "(wrong-type-argument stringp wrong)"),
        ("(funcall #'string-distance \"ABC\" \"abc\")", "3"),
        // A row of more than one run, the match across the first's end (the
        // pinned GNU segfaults on a STRING1 this long).
        (LONG_ROW, "(69997 69997 69997 69997)"),
    ] { assert_eq!(shown(&mut vm, source), expected, "string-distance contract: {source}"); }
}

fn assert_length_order(vm: &mut Vm, seq: &str, count: &str, expected: std::cmp::Ordering) {
    use std::cmp::Ordering;
    for (op, want) in [
        ("length<", expected == Ordering::Less),
        ("length=", expected == Ordering::Equal),
        ("length>", expected == Ordering::Greater),
    ] {
        let form = format!("({op} {seq} {count})");
        let expected_str = if want { "t" } else { "nil" };
        assert_eq!(shown(vm, &form), expected_str, "{op} mismatch: {form}");
    }
}

#[test]
fn length_cmp_dotted_matches_nthcdr() {
    use std::cmp::Ordering::{Equal, Greater, Less};
    let mut vm = Vm::new();
    for (n, ord) in [("-1", Greater), ("0", Greater), ("1", Equal), ("2", Less)] {
        assert_length_order(&mut vm, "(cons 1 2)", n, ord);
    }
    for (len, atom) in [(128, "tail"), (200, "end")] {
        let setup = format!(
            "(progn (setq test-dotted (make-list {len} 'x)) \
                    (setcdr (nthcdr {} test-dotted) '{atom}))",
            len - 1
        );
        shown(&mut vm, &setup);
        for (n, ord) in [
            (format!("{}", len - 1), Greater),
            (format!("{len}"), Equal),
            (format!("{}", len + 1), Less),
            ("(1+ most-positive-fixnum)".into(), Less),
            ("(1- most-negative-fixnum)".into(), Greater),
        ] {
            assert_length_order(&mut vm, "test-dotted", &n, ord);
        }
        assert_eq!(shown(&mut vm, &format!("(consp (nthcdr {} test-dotted))", len - 1)), "t");
        assert_eq!(shown(&mut vm, &format!("(nthcdr {len} test-dotted)")), atom);
        let too_far = format!(
            "(condition-case e (nthcdr {} test-dotted)
               (wrong-type-argument (list (car e) (nth 1 e) (eq (nth 2 e) test-dotted))))",
            len + 1
        );
        assert_eq!(shown(&mut vm, &too_far), "(wrong-type-argument listp t)");
    }
}

#[test]
fn length_cmp_cycles_and_nthcdr() {
    use std::cmp::Ordering::Greater;
    let mut vm = Vm::new();
    shown(&mut vm, "(progn (setq test-cycle (list 1)) (setcdr test-cycle test-cycle) nil)");
    for n in [
        "(- (expt 2 100))",
        "(1- most-negative-fixnum)",
        "most-negative-fixnum",
        "-1",
        "0",
        "1",
        "#x1fffe",
        "#x80000000",
        "#x100000001",
        "most-positive-fixnum",
        "(1+ most-positive-fixnum)",
        "(expt 2 100)",
    ] {
        assert_length_order(&mut vm, "test-cycle", n, Greater);
    }
    shown(
        &mut vm,
        "(progn (setq test-lasso (list 's0 's1 'c0 'c1 'c2))
                (setcdr (nthcdr 4 test-lasso) (nthcdr 2 test-lasso))
                nil)",
    );
    for n in ["#x1fffe", "(expt 2 100)"] {
        assert_length_order(&mut vm, "test-lasso", n, Greater);
    }
    for (n, expected) in [
        ("(1+ most-positive-fixnum)", "c0"),
        ("(expt 2 100)", "c2"),
        ("(1- most-negative-fixnum)", "s0"),
    ] {
        let form = format!("(car (nthcdr {n} test-lasso))");
        assert_eq!(shown(&mut vm, &form), expected, "lasso nthcdr: {form}");
    }
}

#[test]
fn length_cmp_integer_extremes_and_bignums() {
    use std::cmp::Ordering::{Greater, Less};
    let mut vm = Vm::new();
    for (n, ord) in [
        ("(- (expt 2 100))", Greater),
        ("(1- most-negative-fixnum)", Greater),
        ("most-negative-fixnum", Greater),
        ("most-positive-fixnum", Less),
        ("(1+ most-positive-fixnum)", Less),
        ("(expt 2 100)", Less),
    ] {
        assert_length_order(&mut vm, "'(x)", n, ord);
    }
}

#[test]
fn length_cmp_non_cons_sequences() {
    use std::cmp::Ordering::{Equal, Greater, Less};
    let mut vm = Vm::new();
    let cases = [
        ("nil", "nil", "0"),
        ("vector", "[1 2 3]", "3"),
        ("multibyte-string", "\"λ雪\"", "2"),
        ("unibyte-string", "(unibyte-string 255 128 97)", "3"),
        ("bool-vector", "(make-bool-vector 5 nil)", "5"),
        ("record", "(record 'r 1 2)", "3"),
        ("closure", "(lambda (x) x)", "(length test-seq)"),
        ("char-table", "(make-char-table 't)", "(1+ (max-char))"),
        ("syntax-table", "(standard-syntax-table)", "(1+ (max-char))"),
    ];
    for (label, expr, len_expr) in cases {
        shown(&mut vm, &format!("(setq test-seq {expr})"));
        assert_eq!(shown(&mut vm, &format!("(= (length test-seq) {len_expr})")), "t", "{label}: length");
        assert_length_order(&mut vm, "test-seq", len_expr, Equal);
        assert_length_order(&mut vm, "test-seq", &format!("(1- {len_expr})"), Greater);
        assert_length_order(&mut vm, "test-seq", &format!("(1+ {len_expr})"), Less);
        assert_length_order(&mut vm, "test-seq", "(1- most-negative-fixnum)", Greater);
        assert_length_order(&mut vm, "test-seq", "(1+ most-positive-fixnum)", Less);
    }
}

#[test]
fn length_cmp_and_nthcdr_invalid_arguments() {
    let mut vm = Vm::new();
    for (form, expected) in [
        // Invalid lengths signal integerp before checking sequence.
        ("(length< 'bad 1.5)", "(wrong-type-argument integerp 1.5)"),
        ("(length= 'bad 1.0)", "(wrong-type-argument integerp 1.0)"),
        ("(length> 'bad 0.0e+NaN)", "(wrong-type-argument integerp 0.0e+NaN)"),
        ("(length< '(1) 'x)", "(wrong-type-argument integerp x)"),
        ("(length= [1] nil)", "(wrong-type-argument integerp nil)"),
        ("(length> \"a\" \"1\")", "(wrong-type-argument integerp \"1\")"),
        ("(nthcdr 1.5 'bad)", "(wrong-type-argument integerp 1.5)"),
        // Invalid sequences signal sequencep for all integers, including negatives and bignums.
        ("(length< 'bad -1)", "(wrong-type-argument sequencep bad)"),
        ("(length= 'bad -1)", "(wrong-type-argument sequencep bad)"),
        ("(length> 'bad -1)", "(wrong-type-argument sequencep bad)"),
        ("(length= 'bad (1- most-negative-fixnum))", "(wrong-type-argument sequencep bad)"),
        ("(length< 42 (1+ most-positive-fixnum))", "(wrong-type-argument sequencep 42)"),
        ("(length> 1.5 0)", "(wrong-type-argument sequencep 1.5)"),
        ("(length= t 0)", "(wrong-type-argument sequencep t)"),
        // nthcdr: non-positive counts return LIST unchanged; positive counts signal listp.
        ("(nthcdr -1 'bad)", "bad"),
        ("(nthcdr 0 'bad)", "bad"),
        ("(nthcdr (1- most-negative-fixnum) 'bad)", "bad"),
        ("(nthcdr 1 'bad)", "(wrong-type-argument listp bad)"),
        ("(nthcdr 128 'bad)", "(wrong-type-argument listp bad)"),
        ("(nthcdr (1+ most-positive-fixnum) 'bad)", "(wrong-type-argument listp bad)"),
    ] {
        let wrapped = format!("(condition-case e {form} (error e))");
        assert_eq!(shown(&mut vm, &wrapped), expected, "invalid arg: {form}");
    }
}
