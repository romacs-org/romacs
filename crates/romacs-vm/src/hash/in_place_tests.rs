//! Which functions a lookup runs in place, in how much room, and what they
//! answer there. One in too much room, or left to Lisp, still answers right,
//! at several times the cost.
use super::in_place::{Room, Way};
use crate::{Value, Vm};

/// SOURCE's value, which names what it allocates: nothing here roots it.
fn eval(vm: &mut Vm, source: &str) -> Value {
    vm.eval_source_raw(source).unwrap_or_else(|error| panic!("{source}: {error:?}"))
}

/// The way of `same`, whose body is BODY, once it has been called.
fn way_of(vm: &mut Vm, body: &str) -> Way {
    let same = eval(vm, &format!("(defun same (a b) {body}) (let ((key '(1 2))) (condition-case nil (same key key) (error nil))) #'same"));
    vm.way(same, 2, true)
}

#[test]
fn compiled_reads_run_in_place_and_the_rest_in_lisp() {
    let mut vm = Vm::new();
    eval(&mut vm, "(defun outside (a) a) (defun deep (a) (outside (cdr a))) (defun makes (a) (list a)) (defun more (a &optional b) a)
        (let ((seen 1)) (defun closed (a) (eq a seen)))
        (defun itself (a) (if (consp a) (itself (cdr a)) a))
        (defun other (a) (if (consp a) (another (cdr a)) a)) (defun another (a) (if (consp a) (other (cdr a)) a))
        (defun spin () (spin)) (defalias 'alias 'outside)
        (outside 1) (deep '(1)) (makes 1) (more 1) (closed 1) (itself '(1)) (other '(1))");
    for (body, expected) in [
        ("(equal (cdr a) (cdr b))", Some(Room::R16)),
        ("(if (cdr a) (equal (cdr a) (cdr b)) (equal (car a) (car b)))", Some(Room::R32)),
        ("(if (consp a) (and (consp b) (equal (car a) (car b)) (equal (cdr a) (cdr b))) (equal a b))", Some(Room::R64)),
        ("(equal (outside a) (outside b))", Some(Room::R16)),
        ("(equal (deep a) (deep b))", Some(Room::R32)),
        ("(equal (alias a) (alias b))", Some(Room::R16)),
        ("(equal (list a) (list b))", None),
        ("(while (not (eq a b)) (equal a b))", None),
        // What a call reaches is held to the same.
        ("(equal (makes a) (makes b))", None),
        ("(equal (more a) (more b))", None),
        ("(closed a)", None),
        ("(outside a b)", None),
        ("(equal (itself a) (itself b))", None),
        ("(equal (other a) (other b))", None),
        ("(eq a (spin))", None),
    ] {
        let room = match way_of(&mut vm, body) {
            Way::InPlace(room, _) => Some(room),
            _ => None,
        };
        assert_eq!(room, expected, "{body}");
    }
}

/// Functions that each call the next three times: 27 calls are written out,
/// 81 are too many, though few registers deep.
#[test]
fn calls_that_multiply_are_left_to_lisp() {
    let mut vm = Vm::new();
    eval(&mut vm, "(defun d0 (x) x) (d0 1)");
    for n in 1..=4 {
        let next = n - 1;
        eval(&mut vm, &format!("(defun d{n} (x) (d{next} (d{next} (d{next} x)))) (d{n} 1)"));
    }
    assert!(matches!(way_of(&mut vm, "(if (eq a b) t (d3 a))"), Way::InPlace(..)));
    assert!(matches!(way_of(&mut vm, "(if (eq a b) t (d4 a))"), Way::Lisp));
}

/// A function's ops count from its call on, those after the calls it makes
/// too: one call of `outer` is written out, two are too many.
#[test]
fn a_call_takes_its_whole_length_from_the_limit() {
    let mut vm = Vm::new();
    let long = format!("(cond {})", "(x 1) ".repeat(7));
    eval(&mut vm, &format!("(defun inner (x) {long}) (defun outer (x) (inner x) {long}) (outer 1)"));
    assert!(matches!(way_of(&mut vm, "(eq (outer a) b)"), Way::InPlace(Room::R64, _)));
    assert!(matches!(way_of(&mut vm, "(eq (outer a) (outer b))"), Way::Lisp));
}

/// What a function answers in place is what a call of it does: every shape a
/// call can have in it, its jumps over the call's steps and into them.
#[test]
fn a_call_in_place_answers_as_the_call_does() {
    let mut vm = Vm::new();
    eval(&mut vm, "(defun rest (x) (cdr x)) (defun pick (x) (if (consp x) (car x) x)) (defun third (x) (pick (rest (rest x))))
        (defun which (x y) (if (eq x y) 7 (if (consp x) y x))) (defun other (x y) (which y x)) (defun five () 5)
        (defun maybe (x) (if (consp x) (car x))) (defun held (x) (let (y) (if (consp x) (setq y 7)) y))
        (setq pairs '(((1 2 3) . (1 2 3)) ((1 2 3) . (1 2 4)) ((1 . 2) . 2) (5 . 5) (5 . (5)) (nil . nil) ((nil) . (7 . 8))))");
    let bodies = [
        "(pick a)", "(which a b)", "(eq (which a b) (which b a))", "(eq (pick a) (pick b))", "(other (pick b) a)",
        "(progn (setq a (pick a)) (setq b (which a b)) (eq a b))", "(which (which a b) (other a b))",
        "(if (consp a) (pick a) (which a b))", "(if (pick a) (if (consp b) (eq (pick a) (pick b)) 1) (which b a))",
        "(if (if (consp a) (consp b)) (eq (third a) (third b)) (eq a b))", "(eq (five) a)", "(if (eq (pick b) (five)) (five) (pick a))",
        // The second call's nil, on registers the first has written.
        "(eq (maybe a) (maybe b))", "(eq (held a) (held b))",
    ];
    for body in bodies {
        let way = way_of(&mut vm, body);
        for pair in 0..7 {
            eval(&mut vm, &format!("(setq x (car (nth {pair} pairs)) y (cdr (nth {pair} pairs)))"));
            let called = eval(&mut vm, "(setq called (condition-case nil (same x y) (error 'failed)))");
            let (x, y, failed) = (eval(&mut vm, "x"), eval(&mut vm, "y"), eval(&mut vm, "'failed"));
            let answer = vm.run_in_place(&way, x, y);
            assert!(answer == Some(called) || answer.is_none() && called == failed, "{body} on pair {pair}: {answer:?}, called {called:?}");
        }
    }
}

/// While Lisp runs the test it runs the hash function too, so then the steps
/// of what that calls would be run for nothing. Once the test has code and
/// runs in place, so does the hash function.
#[test]
fn a_hash_follows_its_calls_only_beside_a_test_in_place() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let mut table = |test: &str, hash: &str| eval(&mut vm, &format!("(defun of-cdr (x) (cdr x)) (defun in-lisp (a b) (equal (list a) (list b)))
        (defun in-place (a b) (equal (cdr a) (cdr b)))
        (define-hash-table-test 'beside '{test} (lambda (k) {hash}))
        (setq h (make-hash-table :test 'beside)) (puthash '(1 . 2) 1 h) (puthash '(1 . 2) 1 h) (gethash '(1 . 2) h) h"));
    let called = "(sxhash-equal (of-cdr k))";
    let (followed, kept, read) = (table("in-place", called), table("in-lisp", called), table("in-lisp", "(sxhash-equal (cdr k))"));
    let ways = [followed, kept, read].map(|table| vm.user_plan(table).unwrap().1.in_place());
    assert_eq!(ways, [(true, true), (false, false), (true, false)]);
}

/// A function one calls may have no code for long, its branch not taken: one
/// defined by `eval` has none before its first call. The lookups until then
/// are not each to try again, and the hash function waits with the test.
#[test]
fn a_plan_waits_for_the_code_it_lacks() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let table = eval(&mut vm, "(eval '(defun later (x) (cdr x)) t) (defun of-cdr (x) (cdr x))
        (defun waits (a b) (if (eq a b) t (equal (later a) (later b))))
        (define-hash-table-test 'waiting 'waits (lambda (k) (sxhash-equal (of-cdr k))))
        (setq k '(1 . 2) h (make-hash-table :test 'waiting)) (puthash k 'found h) (gethash k h) (gethash k h) h");
    let plan = |vm: &Vm| { let plan = vm.user_plan(table).unwrap().1; (plan.is_current(vm), plan.in_place()) };
    assert_eq!(plan(&vm), (true, (false, false)), "planned again at every lookup");
    eval(&mut vm, "(later k)");
    assert!(!plan(&vm).0, "left in Lisp for good");
    assert_eq!(eval(&mut vm, "(gethash '(3 . 2) h)"), eval(&mut vm, "'found"));
    assert_eq!(plan(&vm), (true, (true, true)));
}
