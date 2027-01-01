//! Hash tables whose test is two functions of the user's
//! (`define-hash-table-test`): run in place where they are plain reads or call
//! functions that are, else called from the table's Lisp half (lisp/vm/hash.el).
use romacs_vm::Vm;
include!("support/eval.rs");

fn eval(vm: &mut Vm, source: &str) -> String {
    eval_display(vm, source).unwrap_or_else(|error| format!("<error: {error}>"))
}

/// `by-cdr` runs in place; `folded` calls a primitive that never does.
fn session() -> Vm {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    assert_eq!(eval(&mut vm, "(progn
        ;; As subr.el has them.
        (defalias 'string= 'string-equal) (defalias 'sxhash 'sxhash-equal)
        (defun cdr-same (a b) (equal (cdr a) (cdr b)))
        (defun cdr-hash (k) (sxhash-equal (cdr k)))
        (define-hash-table-test 'by-cdr 'cdr-same 'cdr-hash)
        (defun fold-same (a b) (string= (downcase a) (downcase b)))
        (defun fold-hash (k) (sxhash-equal (downcase k)))
        (define-hash-table-test 'folded 'fold-same 'fold-hash)
        (defun table (test &rest entries)
          (let ((h (make-hash-table :test test)))
            (while entries (puthash (car entries) (car (cdr entries)) h) (setq entries (cdr (cdr entries))))
            h))
        (defun keys (h) (let (r) (maphash (lambda (k v) (setq r (cons (cons k v) r))) h) (nreverse r)))
        t)"), "t");
    vm
}

/// Each SOURCE prints its answer, twice: at the first call, before anything
/// it calls is compiled, and warm.
fn check(vm: &mut Vm, cases: &[(&str, &str)]) {
    for (source, expected) in cases {
        for state in ["cold", "warm"] {
            assert_eq!(eval(vm, source), *expected, "{state}: {source}");
        }
    }
}

#[test]
fn a_table_finds_replaces_and_removes_by_the_users_test() {
    let mut vm = session();
    check(&mut vm, &[
        // The report's own script.
        ("(progn (define-hash-table-test 'my-key (lambda (a b) (equal (cdr a) (cdr b))) (lambda (k) (sxhash-equal (cdr k))))
            (let ((h (make-hash-table :test 'my-key))) (puthash '(a . 1) 'found h) (gethash '(b . 1) h)))", "found"),
        // A replaced value keeps the first key; a miss gives the default, and a nil value is not a miss.
        ("(let ((h (table 'by-cdr '(a . 1) 'one '(b . 2) nil)))
            (list (puthash '(c . 1) 'uno h) (keys h) (gethash '(z . 2) h 'none) (gethash '(z . 3) h 'none) (gethash '(z . 3) h)))",
         "(uno (((a . 1) . uno) ((b . 2))) nil none nil)"),
        ("(let ((h (table 'folded \"Ab\" 1 \"cd\" nil)))
            (list (puthash \"aB\" 2 h) (keys h) (gethash \"CD\" h 'none) (gethash \"x\" h 'none) (gethash \"x\" h)))",
         "(2 ((\"Ab\" . 2) (\"cd\")) nil none nil)"),
        ("(mapcar (lambda (h) (list (remhash (car h) (cdr h)) (hash-table-count (cdr h)) (remhash (car h) (cdr h)) (keys (cdr h))))
            (list (cons '(q . 1) (table 'by-cdr '(a . 1) 1 '(b . 2) 2)) (cons \"AB\" (table 'folded \"ab\" 1 \"cd\" 2))))",
         "((nil 1 nil (((b . 2) . 2))) (nil 1 nil ((\"cd\" . 2))))"),
        // Every way to call them, `apply' and callbacks included.
        ("(let ((h (table 'folded \"a\" 1)) (f #'gethash))
            (list (apply #'gethash (list \"A\" h)) (apply 'gethash \"B\" h '(none)) (funcall f \"A\" h) (apply #'puthash \"A\" 2 (list h))
                  (mapcar (lambda (k) (gethash k h)) '(\"a\" \"A\")) (mapcar (lambda (k) (apply #'gethash k (list h))) '(\"A\"))))",
         "(1 none 1 2 (2 2) (2))"),
        ("(let ((h (table 'folded \"a\" 1 \"b\" 2)) (other (table 'folded)) r)
            (maphash (lambda (k v) (puthash (upcase k) v other) (setq r (cons (gethash (upcase k) h) r))) h) (list r (keys other)))",
         "((2 1) ((\"A\" . 1) (\"B\" . 2)))"),
        ("(let* ((h (table 'folded \"a\" 1)) (c (copy-hash-table h)))
            (puthash \"A\" 2 c) (puthash \"b\" 3 c) (list (keys h) (keys c) (hash-table-test c) (progn (clrhash c) (gethash \"a\" c 'none))))",
         "(((\"a\" . 1)) ((\"a\" . 2) (\"b\" . 3)) folded none)"),
        ("(prin1-to-string (table 'folded \"a\" 1))", "\"#s(hash-table test folded data (\\\"a\\\" 1))\""),
        ("(condition-case e (gethash \"a\") (error (car e)))", "wrong-number-of-arguments"),
    ]);
}

/// Enough entries to grow the table several times, their hashes few: chains
/// are long, and the test decides nearly every step, in place and in Lisp.
#[test]
fn long_chains_keep_every_key() {
    let mut vm = session();
    for same in ["(lambda (a b) (= (car a) (car b)))", "(lambda (a b) (= (+ 0 (car a)) (car b)))"] {
        assert_eq!(eval(&mut vm, &format!("(let ((i 0) (bad 0))
            (define-hash-table-test 'few {same} (lambda (k) (cdr k)))
            (setq h (make-hash-table :test 'few))
            (while (< i 60) (puthash (cons i (% i 3)) i h) (setq i (1+ i)))
            (setq i 0) (while (< i 60) (if (= (% i 4) 0) (remhash (cons i (% i 3)) h)) (setq i (1+ i)))
            (setq i 0) (while (< i 60) (or (eq (gethash (cons i (% i 3)) h) (if (= (% i 4) 0) nil i)) (setq bad (1+ bad))) (setq i (1+ i)))
            (list bad (hash-table-count h)))")), "(0 45)");
    }
}

/// The functions `=`, `string=` and `sxhash` by name, an alias of an alias,
/// branches, and an argument the native read refuses.
#[test]
fn reads_in_place_answer_as_the_functions_do() {
    let mut vm = session();
    check(&mut vm, &[
        ("(progn (define-hash-table-test 'text 'string= 'sxhash)
           (let ((h (table 'text \"a\" 1))) (list (gethash (copy-sequence \"a\") h) (gethash \"b\" h 'none))))", "(1 none)"),
        // `string=' takes a symbol for its name, though `sxhash' tells them apart.
        ("(progn (define-hash-table-test 'text0 'string= (lambda (_) 0))
           (let ((h (table 'text0 \"a\" 1))) (list (gethash 'a h) (gethash (string-to-unibyte \"a\") h) (gethash 'b h 'none)
              (condition-case e (gethash 7 h) (error e)))))", "(1 1 none (wrong-type-argument stringp 7))"),
        ("(progn (define-hash-table-test 'number '= (lambda (_) 0))
           (let ((h (table 'number 2 'two))) (list (gethash 2.0 h) (gethash 0.0e+NaN h 'none)
              (with-temp-buffer (insert \"abc\") (goto-char 2) (gethash (point-marker) h))
              (condition-case e (gethash 'x h) (error e)))))", "(two none two (wrong-type-argument number-or-marker-p x))"),
        ("(progn (define-hash-table-test 'mixed
             (lambda (a b) (if (consp a) (if (consp b) (equal (cdr a) (cdr b)) nil) (equal a b)))
             (lambda (k) (if (consp k) (sxhash-equal (cdr k)) 0)))
           (let ((h (table 'mixed '(a . 0) 'pair 5 'five))) (list (gethash '(b . 0) h) (gethash 5 h) (gethash '(b . 5) h 'none) (gethash nil h 'none))))",
         "(pair five none none)"),
        ("(progn (define-hash-table-test 'slot (lambda (a b) (eq (aref a 1) (aref b 1))) (lambda (k) (sxhash-equal (aref k 1))))
           (let ((h (table 'slot [a x] 1))) (list (gethash [b x] h) (gethash (record 'r 'x) h) (condition-case e (gethash [b] h) (error e)))))",
         "(1 1 (args-out-of-range [b] 1))"),
    ]);
}

/// Every type predicate on every pair of kinds, the test itself the control.
#[test]
fn predicates_in_place_answer_as_the_functions_do() {
    let mut vm = session();
    assert_eq!(eval(&mut vm, "(let ((kinds (list \"s\" 'a 1 (vector 1) (list 1) nil 1.5 (make-bool-vector 1 t) (1+ most-positive-fixnum) (record 'r))) wrong)
        (mapc (lambda (p)
            (let ((same (eval (list 'lambda '(a b) (list 'eq (list p 'a) (list p 'b))) t)))
              (define-hash-table-test 'kind same (lambda (_) 1))
              (mapc (lambda (a) (mapc (lambda (b)
                  (or (eq (funcall same a b) (gethash a (table 'kind b t))) (setq wrong (cons (list p a b) wrong)))) kinds)) kinds)))
          '(null not consp listp stringp symbolp integerp numberp vectorp))
        wrong)"), "nil");
}

/// An `eq` table keeps a symbol without the position it came with. A user's
/// test decides what is one key, so its table keeps what it was given.
#[test]
fn a_users_table_keeps_the_key_it_was_given() {
    let mut vm = session();
    check(&mut vm, &[("(progn (define-hash-table-test 'native-reads 'eq (lambda (_) 1))
        (define-hash-table-test 'calls (lambda (a b) (eq (identity a) b)) (lambda (_) 1))
        (mapcar (lambda (test) (let ((h (make-hash-table :test test)) (symbols-with-pos-enabled t))
              (puthash (position-symbol 'a 3) 1 h) (symbol-with-pos-p (car (car (keys h))))))
            '(eq native-reads calls)))", "(nil t t)")]);
}

#[test]
fn a_redefined_function_is_used_from_the_next_lookup() {
    let mut vm = session();
    check(&mut vm, &[("(progn (defun late-same (a b) (eq (car a) (car b)))
        (define-hash-table-test 'late 'late-alias (lambda (_) 1))
        (defalias 'late-alias 'late-same)
        (let ((h (table 'late '(1 2) 'found)) r)
          (setq r (list (gethash '(1 3) h) (gethash '(0 2) h)))
          (defun late-same (a b) (equal (cdr a) (cdr b)))
          (setq r (append r (list (gethash '(1 3) h) (gethash '(0 2) h))))
          (defun late-same (a b) (= (length a) (length b)))
          (append r (list (gethash '(1 3) h) (gethash '(0) h)))))", "(found nil nil found found nil)"),
        // The test's name can be taken again: a table keeps what it was made with.
        ("(progn (define-hash-table-test 'renamed 'cdr-same 'cdr-hash)
            (let ((h (table 'renamed '(a . 1) 1)))
              (define-hash-table-test 'renamed 'fold-same 'fold-hash)
              (list (gethash '(b . 1) h) (gethash \"A\" (table 'renamed \"a\" 2)))))", "(1 2)")]);
}

/// A table by what `outer` gives of a key, which calls `inner`, and lookups
/// of two keys: one alike in its cdr, one in its car.
const CALLEES: &str = "(progn
    (defun inner (x) (cdr x)) (defun outer (x) (inner x)) (defun other (x) (car x))
    (defun outer-same (a b) (equal (outer a) (outer b)))
    (define-hash-table-test 'by-outer 'outer-same (lambda (_) 1))
    (setq h (table 'by-outer '(1 . 2) 'found))
    (defun finds () (list (gethash '(9 . 2) h) (gethash '(1 . 9) h)))
    t)";

/// What the functions call, and what that calls, is as much the test as they
/// are: a change of either, or of an alias on the way, holds at once.
#[test]
fn a_changed_callee_is_used_from_the_next_lookup() {
    let mut vm = session();
    eval(&mut vm, CALLEES);
    let (same_rest, same_first) = ("(found nil)", "(nil found)");
    let wrong: Vec<_> = [
        ("nil", same_rest),
        ("(defun outer (x) (car x))", same_first), ("(defun outer (x) (inner x))", same_rest),
        ("(defun inner (x) (car x))", same_first), ("(defun inner (x) (cdr x))", same_rest),
        ("(defalias 'outer 'other)", same_first), ("(defalias 'other 'inner)", same_rest),
        ("(defun inner (x) (car x))", same_first), ("(defalias 'other 'cdr)", same_rest),
    ].into_iter().filter_map(|(change, expected)| {
        let found = eval(&mut vm, &format!("(progn (finds) (finds) {change} (finds))"));
        (found != expected).then(|| format!("{change}: {found}"))
    }).collect();
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// What a macro's expander looked up depends on the macros the table's
/// functions used, or those they call: once one changes, the code compiled
/// with that expansion is compiled again.
#[test]
fn an_expansion_depends_on_the_macros_of_the_functions_it_asked() {
    let mut wrong = vec![];
    for (test, hash, answers) in [
        ("(equal (part a) (part b))", "1", "(by-cdr by-car)"),
        ("(equal (through a) (through b))", "1", "(by-cdr by-car)"),
        // The keys were stored under the hash of their cdr.
        ("t", "(sxhash-equal (part k))", "(by-cdr nil)"),
        ("t", "(sxhash-equal (through k))", "(by-cdr nil)"),
    ] {
        let mut vm = session();
        for form in [
            "(defmacro part (x) (list 'cdr x))",
            "(defun through (x) (part x))",
            &format!("(defun asked-same (a b) {test})"),
            &format!("(defun asked-hash (k) {hash})"),
            "(define-hash-table-test 'asked 'asked-same 'asked-hash)",
            "(progn (setq h (make-hash-table :test 'asked)) (puthash '(1 . 2) 'by-cdr h) (puthash '(9 . 8) 'by-car h) (gethash '(9 . 2) h))",
            "(defmacro found () (list 'quote (gethash '(9 . 2) h)))",
            "(defun uses-found () (found))",
        ] {
            eval(&mut vm, form);
        }
        let found = eval(&mut vm, "(list (uses-found) (progn (defmacro part (x) (list 'car x)) (uses-found)))");
        if found != answers { wrong.push(format!("{test}, {hash}: {found}")); }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// What a call cannot answer, it signals, from the frames of that call. A
/// test that makes a list, which only Lisp can, is the control.
#[test]
fn a_callee_that_fails_signals_as_its_call_does() {
    let mut vm = session();
    eval(&mut vm, CALLEES);
    eval(&mut vm, "(defun outcome (key) (let (frames)
        (condition-case e
            (handler-bind-1 (lambda () (gethash key h)) '(error)
              (lambda (_) (mapbacktrace (lambda (_ f args _) (setq frames (cons (cons f (if (eq f 'gethash) nil args)) frames))))))
          (error (list e (memq 'gethash (mapcar #'car frames)) frames)))))");
    for (change, key, error) in [
        ("nil", "\"s\"", "((wrong-type-argument listp \"s\") (gethash outer-same outer inner cdr"),
        ("(defun outer (x) (inner x x))", "'(1 . 2)", "((wrong-number-of-arguments "),
        ("(fset 'inner (cons 'macro (lambda (x) x)))", "'(1 . 2)", "((invalid-function "),
        ("(fmakunbound 'inner)", "'(1 . 2)", "((void-function inner) (gethash outer-same outer"),
    ] {
        eval(&mut vm, CALLEES);
        let run = format!("(progn (finds) (finds) {change} (list (outcome {key}) (outcome {key})))");
        let translated = eval(&mut vm, &run);
        eval(&mut vm, CALLEES);
        eval(&mut vm, "(defun outer-same (a b) (equal (outer a) (if (list a) (outer b))))");
        assert_eq!(translated, eval(&mut vm, &run), "{change}");
        assert!(translated.starts_with(&format!("({error}")), "{change}: {translated}");
    }
}

/// `eval` makes a `let` of a variable that may yet become special: dynamic
/// from then on, its watchers told. A call of the test itself is the control.
#[test]
fn a_test_that_binds_a_watched_variable_binds_it() {
    let mut vm = session();
    assert_eq!(eval(&mut vm, "(progn (setq seen nil)
        (fset 'binds-same (eval '(lambda (a b) (let ((late-special (car a))) (eq late-special (car b)))) t))
        (define-hash-table-test 'binds 'binds-same (lambda (_) 1))
        (setq h (table 'binds (list 1) 'one))
        (list (gethash (list 1) h) (gethash (list 1) h)))"), "(one one)");
    assert_eq!(eval(&mut vm, "(progn (defvar late-special 0)
        (add-variable-watcher 'late-special (lambda (_ value op _) (setq seen (cons (list op value) seen)))))"), "nil");
    for (call, value) in [("(binds-same (list 1) (list 1))", "t"), ("(gethash (list 1) h)", "one")] {
        assert_eq!(eval(&mut vm, &format!("(progn (setq seen nil) (list {call} (reverse seen)))")), format!("({value} ((let 1) (unlet 0)))"));
    }
}

/// An exit from either function leaves the table as it was.
#[test]
fn an_exit_from_either_function_changes_nothing() {
    let mut vm = session();
    for (exit, caught) in [("(signal 'args-out-of-range '(7))", "(args-out-of-range 7)"), ("(throw 'out 'thrown)", "thrown"), ("(signal 'quit nil)", "(quit)")] {
        for function in ["same", "hash"] {
            for call in ["(gethash '(b . 1) h)", "(puthash '(b . 1) 'new h)", "(remhash '(b . 1) h)", "(apply #'gethash '(b . 1) (list h))"] {
                assert_eq!(eval(&mut vm, &format!("(progn (setq armed nil)
                    (define-hash-table-test 'leaves
                      (lambda (a b) (if (eq armed 'same) {exit}) (equal (cdr a) (cdr b)))
                      (lambda (k) (if (eq armed 'hash) {exit}) (cdr k)))
                    (let ((h (table 'leaves '(a . 1) 'old)))
                      (setq armed '{function})
                      (list (catch 'out (condition-case e {call} ((error quit) e)))
                            (progn (setq armed nil) (gethash '(c . 1) h)) (keys h))))")),
                    format!("({caught} old (((a . 1) . old)))"), "{exit} in {function} of {call}");
            }
        }
    }
}

/// The test empties, grows and refills its table while a lookup waits for
/// its answer, and the lookup answers for the table as it then is.
#[test]
fn a_test_may_change_its_own_table() {
    let mut vm = session();
    check(&mut vm, &[
        ("(let (h act (n 0))
            (define-hash-table-test 'acts (lambda (a b) (let ((f act)) (setq act nil) (if f (funcall f))) (equal (cdr a) (cdr b))) (lambda (_) 1))
            (mapcar (lambda (f)
                (setq act nil h (table 'acts '(a . 1) 'a '(b . 2) 'b) act f)
                (list (gethash '(z . 1) h 'none) (hash-table-count h)))
              (list (lambda () (clrhash h))
                    (lambda () (remhash '(a . 1) h))
                    (lambda () (puthash '(c . 3) 'c h))
                    (lambda () (clrhash h) (puthash '(d . 1) 'd h))
                    ;; Added ahead of the entry asked about, where a no goes on from.
                    (lambda () (remhash '(a . 1) h) (puthash '(y . 1) 'y h))
                    (lambda () (while (< n 100) (puthash (cons 'e (+ n 10)) n h) (setq n (1+ n)))))))",
         "((none 0) (none 1) (a 3) (d 1) (y 2) (a 102))"),
        // The question was about (a . 1); its slot now holds another key.
        ("(let (h act)
            (define-hash-table-test 'acts (lambda (a b) (let ((f act)) (setq act nil) (if f (funcall f))) (equal (cdr a) (cdr b))) (lambda (_) 1))
            (setq h (table 'acts '(a . 1) 'a))
            (setq act (lambda () (remhash '(a . 1) h) (puthash '(x . 9) 'x h)))
            (puthash '(z . 1) 'z h)
            (list (keys h) (gethash '(q . 9) h) (gethash '(q . 1) h)))",
         "((((x . 9) . x) ((z . 1) . z)) x z)"),
        // One that changes it at every question would have no end.
        ("(let (h (busy nil))
            (define-hash-table-test 'never (lambda (_a _b) (if busy nil (setq busy t) (remhash '(k) h) (puthash (list 'k) 1 h) (setq busy nil))) (lambda (_) 1))
            (setq h (table 'never '(k) 1))
            (condition-case e (gethash '(z) h) (error e)))",
         "(error \"Hash table test keeps changing its table\")"),
    ]);
}

/// A moving collection at every question: the table's lambdas, the key, the
/// stored keys and the question's own cons all move or are held by nothing
/// but the lookup.
#[test]
fn a_collection_in_the_test_moves_what_the_lookup_holds() {
    let mut vm = session();
    vm.set_gc_moving(true);
    vm.set_gc_verify(true);
    assert_eq!(eval(&mut vm, "(progn
        (define-hash-table-test 'collects
          (lambda (a b) (garbage-collect) (equal (cdr a) (cdr b)))
          (lambda (k) (garbage-collect) (% (cdr k) 2)))
        (setq h (make-hash-table :test 'collects))
        ;; The table alone holds its functions now.
        (define-hash-table-test 'collects 'cdr-same 'cdr-hash)
        (let ((i 0)) (while (< i 8) (make-vector 9 i) (puthash (cons (list i) i) (list 'v i) h) (setq i (1+ i))))
        (garbage-collect)
        (list (gethash (cons nil 0) h) (gethash (cons nil 7) h) (gethash (cons nil 9) h 'none)
              (remhash (cons nil 6) h) (gethash (cons nil 6) h) (hash-table-count h)))"), "((v 0) (v 7) none nil nil 7)");
}

#[test]
fn a_weak_table_drops_dead_keys_and_finds_live_ones() {
    let mut vm = session();
    assert_eq!(eval(&mut vm, "(progn (setq live (list \"Live\") weak (make-hash-table :test 'folded :weakness 'key))
        (puthash (car live) 1 weak) (let ((i 0)) (while (< i 20) (puthash (format \"dead%d\" i) i weak) (setq i (1+ i)))) nil)"), "nil");
    vm.clear_source_cache();
    vm.collect_garbage();
    assert_eq!(eval(&mut vm, "(list (hash-table-count weak) (gethash \"LIVE\" weak) (gethash \"DEAD3\" weak) (progn (puthash \"dead3\" 'again weak) (gethash \"DEAD3\" weak)))"),
               "(1 1 nil again)");
}

/// The lookup's own primitives, called by hand with what no lookup made.
#[test]
fn a_made_up_question_is_refused_or_starts_the_lookup_again() {
    let mut vm = session();
    check(&mut vm, &[
        ("(let* ((h (table 'by-cdr '(a . 1) 'one)) (code (cdr-hash '(a . 1))) (key '(b . 1)))
            (mapcar (lambda (asked) (condition-case e (car (romacs--hash-find h key code (car asked) (cdr asked))) (error e)))
                    '((nil) (((a . 1) 999 . 0) . t) (((a . 1) 0 . -1)) (((a . 1) -1 . 0) . t) ((x 0 . 0) . t)
                      ((x . y) . t) ((x) . t) ((x y . 0) . t) ((x 0 . y) . t))))",
         "((a . 1) (a . 1) (a . 1) (error \"Hash table test keeps changing its table\") (a . 1) \
           (wrong-type-argument consp y) (wrong-type-argument consp nil) (wrong-type-argument fixnump y) (wrong-type-argument fixnump y))"),
        // The entry asked about is gone, its slot empty or past the end.
        ("(let* ((h (table 'by-cdr '(a . 1) 'one)) (code (cdr-hash '(a . 1))) (key '(b . 1)) (asked (romacs--hash-find h key code nil nil)))
            (remhash '(a . 1) h)
            (list (romacs--hash-find h key code asked t) (romacs--hash-drop h key code asked t) (progn (clrhash h) (romacs--hash-find h key code asked t))
                  (romacs--hash-store h key 'new code asked t) (keys h)))",
         "(nil nil nil nil (((b . 1) . new)))"),
        ("(mapcar (lambda (h) (condition-case e (romacs--hash-store h 1 1 1 nil nil) (error (list (car e) (car (cdr e)))))) (list (make-hash-table) [1] nil))",
         "((wrong-type-argument hash-table-p) (wrong-type-argument hash-table-p) (wrong-type-argument hash-table-p))"),
    ]);
}

/// The Lisp half is a function like any other: the next call uses a new
/// definition, and one that is missing is named.
#[test]
fn a_redefined_lisp_half_is_the_one_called() {
    let mut vm = session();
    assert_eq!(eval(&mut vm, "(let ((h (table 'folded \"a\" 1)) (old (symbol-function 'romacs--hash-get)) r)
        (setq r (list (gethash \"A\" h)))
        (fset 'romacs--hash-get (lambda (key table &rest more) (list 'mine key (apply old key table more))))
        (setq r (append r (list (gethash \"A\" h 0) (apply #'gethash (list \"B\" h 0)))))
        (fset 'half-alias old) (fset 'romacs--hash-get 'half-alias)
        (setq r (append r (list (gethash \"A\" h))))
        (fmakunbound 'romacs--hash-get)
        (append r (list (condition-case e (gethash \"A\" h) (error e)))))"),
        "(1 (mine \"A\" 1) (mine \"B\" 0) 1 (void-function romacs--hash-get))");
}

/// The backtrace names the call the program made, and what watches calls
/// sees the functions of a test that would run in place.
#[test]
fn a_watched_lookup_shows_its_call_and_its_functions() {
    let mut vm = session();
    assert_eq!(eval(&mut vm, "(let (frames)
        (define-hash-table-test 'looks (lambda (a b) (mapbacktrace (lambda (_ f _ _) (setq frames (cons f frames)))) (equal a b)) (lambda (_) 1))
        (let ((h (table 'looks '(1) 1)))
          (gethash (list 1) h)
          (list (and (memq 'gethash frames) t) (progn (setq frames nil) (apply #'gethash (list 1) (list h)) (and (memq 'gethash frames) t)))))"), "(t t)");
    // Functions that run in place unwatched run in Lisp under a profiler:
    // its log, which holds the stacks that allocate, has the lookup's steps.
    let steps = "(let ((h (table 'by-cdr '(a . 1) 1)) (i 0) found)
        (gethash '(b . 1) h) (gethash '(b . 1) h)
        (profiler-memory-start)
        (while (< i 100) (gethash (cons i 1) h) (setq i (1+ i)))
        (maphash (lambda (stack _) (if (memq 'gethash (memq 'romacs--hash-find (append stack nil))) (setq found t))) (profiler-memory-log))
        (profiler-memory-stop)
        found)";
    assert_eq!(eval(&mut vm, steps), "t");
}

/// Rust callers run no Lisp, so they refuse the table by its test's name,
/// whether or not its functions have run in place before.
#[test]
fn what_runs_no_lisp_refuses_the_table() {
    let mut vm = session();
    let refused = "Hash table test `by-cdr' is a Lisp function, which cannot run here";
    check(&mut vm, &[
        ("(condition-case e (read \"#s(hash-table test by-cdr data ((a . 1) 1))\") (error (error-message-string e)))", &format!("{refused:?}")),
        ("(let ((h (read \"#s(hash-table test by-cdr)\"))) (puthash '(a . 1) 1 h) (gethash '(b . 1) h))", "1"),
        // Refused before the mark of a key it holds is used, or that of one it would find is missed.
        ("(let* ((held (list 'a 1)) (numbers (table 'by-cdr held 1)))
            (mapcar (lambda (x) (let ((print-circle t) (print-continuous-numbering t) (print-number-table numbers))
                      (condition-case e (prin1-to-string x) (error (error-message-string e)))))
                    (list held (list 'b 1))))", &format!("({refused:?} {refused:?})")),
        // Completion settles a test by the keys' text instead.
        ("(let ((h (table 'folded \"abc\" 1 \"abd\" 2)))
            (list (test-completion \"abc\" h) (test-completion \"ABC\" h) (test-completion \"abd\" h (lambda (_ v) (= v 1))) (try-completion \"a\" h) (all-completions \"abd\" h)))",
         "(t nil nil \"ab\" (\"abd\"))"),
    ]);
}
