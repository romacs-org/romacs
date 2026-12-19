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

#[test]
fn length_cmp_and_nthcdr_contract() {
    let mut vm = Vm::new();
    for (source, expected) in [
        // Dotted lists of length 1, 2, 128 (past SMALL_LIST_LEN_MAX), 200 match nthcdr.
        ("(list (length< (cons 1 2) 1) (length< (cons 1 2) 2) (length= (cons 1 2) 0) (length= (cons 1 2) 1) (length= (cons 1 2) 2) (length> (cons 1 2) 0) (length> (cons 1 2) 1))",
         "(nil t nil t nil t nil)"),
        ("(let ((d (make-list 128 'x))) (setcdr (nthcdr 127 d) 'tail) (list (length< d 128) (length< d 129) (length= d 127) (length= d 128) (length= d 129) (length> d 127) (length> d 128) (consp (nthcdr 127 d)) (nthcdr 128 d) (condition-case e (nthcdr 129 d) (wrong-type-argument (list (car e) (nth 1 e) (eq (nth 2 e) d))))))",
         "(nil t nil t nil t nil t tail (wrong-type-argument listp t))"),
        ("(let ((d (make-list 200 'x))) (setcdr (nthcdr 199 d) 'end) (list (length< d 200) (length< d 201) (length= d 200) (length> d 199) (length> d 200) (nthcdr 200 d) (length< d (1+ most-positive-fixnum)) (length> d (1+ most-positive-fixnum)) (length= d (1+ most-positive-fixnum))))",
         "(nil t t t nil end t nil nil)"),
        // Cyclic lists (1-node and lasso) have infinite length for all fixnums and bignums.
        ("(let ((c (list 1)) (ok t)) (setcdr c c) (dolist (n (list (- (expt 2 100)) (1- most-negative-fixnum) most-negative-fixnum -1 0 1 #x1fffe #x80000000 #x100000001 most-positive-fixnum (1+ most-positive-fixnum) (expt 2 100))) (setq ok (and ok (length> c n) (not (length= c n)) (not (length< c n))))) ok)",
         "t"),
        ("(let ((lasso (list 's0 's1 'c0 'c1 'c2))) (setcdr (nthcdr 4 lasso) (nthcdr 2 lasso)) (list (length> lasso #x1fffe) (length> lasso (expt 2 100)) (length< lasso (expt 2 100)) (length= lasso (expt 2 100)) (car (nthcdr (1+ most-positive-fixnum) lasso)) (car (nthcdr (expt 2 100) lasso)) (car (nthcdr (1- most-negative-fixnum) lasso))))",
         "(t t nil nil c0 c2 s0)"),
        // Large fixnums and bignums are never truncated to 32-bit int.
        ("(list (length< '(x) #x80000000) (length= '(x) #x80000000) (length> '(x) #x80000000) (length< '(x) #x100000001) (length= '(x) #x100000001) (length> '(x y) #x100000001) (length< '(x) most-positive-fixnum) (length> '(x) most-negative-fixnum) (length< '(x) (1+ most-positive-fixnum)) (length> '(x) (1- most-negative-fixnum)) (length< '(x) (1- most-negative-fixnum)) (length= '(x) (1- most-negative-fixnum)))",
         "(t nil nil t nil nil t t t t nil nil)"),
        // Non-cons sequences agree with `length' across all sequence types and integer extremes.
        ("(let* ((ct (make-char-table 't)) (st (standard-syntax-table)) (bv (make-bool-vector 5 nil)) (rec (record 'r 1 2)) (cl (lambda (x) x)) (cl-len (length cl)) (ct-len (1+ (max-char))) (v [1 2 3]) (s \"λ雪\") (ub (unibyte-string 255 128 97))) (list (length= nil 0) (length< nil 0) (length> nil (1- most-negative-fixnum)) (length< nil (1+ most-positive-fixnum)) (length= v 3) (length< v 4) (length> v 2) (length< v (1+ most-positive-fixnum)) (length> v (1- most-negative-fixnum)) (length= v (1+ most-positive-fixnum)) (length= s 2) (length= ub 3) (length= bv 5) (length= rec 3) (length= cl cl-len) (length= ct ct-len) (length> ct (max-char)) (length< ct ct-len) (length= st ct-len)))",
         "(t nil t t t t t t t nil t t t t t t t nil t)"),
        // Invalid length types (floats, symbols, nil, strings) signal integerp BEFORE sequence check.
        ("(condition-case e (length< 'bad 1.5) (error e))", "(wrong-type-argument integerp 1.5)"),
        ("(condition-case e (length= 'bad 1.0) (error e))", "(wrong-type-argument integerp 1.0)"),
        ("(condition-case e (length> 'bad 0.0e+NaN) (error e))", "(wrong-type-argument integerp 0.0e+NaN)"),
        ("(condition-case e (length< '(1) 'x) (error e))", "(wrong-type-argument integerp x)"),
        ("(condition-case e (length= [1] nil) (error e))", "(wrong-type-argument integerp nil)"),
        ("(condition-case e (length> \"a\" \"1\") (error e))", "(wrong-type-argument integerp \"1\")"),
        ("(condition-case e (nthcdr 1.5 'bad) (error e))", "(wrong-type-argument integerp 1.5)"),
        // Invalid sequences signal sequencep for all valid integers including negative fixnums/bignums.
        ("(condition-case e (length< 'bad -1) (error e))", "(wrong-type-argument sequencep bad)"),
        ("(condition-case e (length= 'bad -1) (error e))", "(wrong-type-argument sequencep bad)"),
        ("(condition-case e (length> 'bad -1) (error e))", "(wrong-type-argument sequencep bad)"),
        ("(condition-case e (length= 'bad (1- most-negative-fixnum)) (error e))", "(wrong-type-argument sequencep bad)"),
        ("(condition-case e (length< 42 (1+ most-positive-fixnum)) (error e))", "(wrong-type-argument sequencep 42)"),
        ("(condition-case e (length> 1.5 0) (error e))", "(wrong-type-argument sequencep 1.5)"),
        ("(condition-case e (length= t 0) (error e))", "(wrong-type-argument sequencep t)"),
        // nthcdr negative counts return LIST unchanged; positive counts on non-list signal listp.
        ("(list (nthcdr -1 'bad) (nthcdr 0 'bad) (nthcdr (1- most-negative-fixnum) 'bad) (condition-case e (nthcdr 1 'bad) (error e)) (condition-case e (nthcdr 128 'bad) (error e)) (condition-case e (nthcdr (1+ most-positive-fixnum) 'bad) (error e)))",
         "(bad bad bad (wrong-type-argument listp bad) (wrong-type-argument listp bad) (wrong-type-argument listp bad))"),
    ] { assert_eq!(shown(&mut vm, source), expected, "length_cmp/nthcdr contract: {source}"); }
}
