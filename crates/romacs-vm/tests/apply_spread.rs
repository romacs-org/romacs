//! `apply` spreads any number of arguments, as GNU's Fapply does: gnosis
//! flattens a 39k-row query with (apply #'append rows).
use romacs_vm::Vm;

#[test]
fn apply_spreads_beyond_the_initial_reserve() {
    let mut vm = Vm::new();
    for (source, expected) in [
        ("(length (apply 'list (make-list 100000 1)))", "100000"),
        ("(let ((rows nil) (i 0)) (while (< i 40000) (setq rows (cons (list i) rows) i (1+ i)))
            (length (apply 'append rows)))", "40000"),
        ("(progn (defun spread-rest (&rest xs) (length xs)) (apply 'spread-rest 1 2 (make-list 9000 0)))", "9002"),
        // A spread inside a callee of a wide spread, then a narrow one again.
        ("(progn (defun spread-inner (&rest xs) (+ (length xs) (apply '+ (make-list 5000 1))))
                 (list (apply 'spread-inner (make-list 20000 0)) (apply '+ 1 '(2 3))))", "(25000 6)"),
    ] {
        assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), expected, "{source}");
    }
}

/// GNU's `list_length` names the tail it stopped at, and a `funcall` of
/// `apply` with nothing names the subr.
#[test]
fn a_failed_spread_names_what_ended_it() {
    let mut vm = Vm::new();
    for (call, data) in [
        ("(apply 'list 1 5)", "(wrong-type-argument listp 5)"),
        ("(apply 'list '(1 2 . 3))", "(wrong-type-argument listp 3)"),
        ("(apply 5)", "(wrong-type-argument listp 5)"),
        ("(apply '(list . 2))", "(wrong-type-argument listp 2)"),
        ("(apply 'list \"s\")", "(wrong-type-argument listp \"s\")"),
        ("(apply 'no-such-function 5)", "(wrong-type-argument listp 5)"),
        ("(funcall 'apply 'list 1 5)", "(wrong-type-argument listp 5)"),
        ("(apply 'apply '(list 1 5))", "(wrong-type-argument listp 5)"),
        ("(funcall 'apply)", "(wrong-number-of-arguments #<subr apply> 0)"),
    ] {
        let source = format!("(condition-case e {call} (error e))");
        assert_eq!(vm.eval_source(&source).and_then(romacs_vm::Local::display), Ok(data.to_owned()), "{call}");
    }
    // The tail the cycle check fires at: the ring's first cons, past the head.
    for call in ["(apply 'list l)", "(apply 'list 1 l)", "(apply l)"] {
        let source = format!("(let ((l (list 'list 1 2 3))) (setcdr (nthcdr 3 l) (cdr l)) \
            (condition-case e {call} (circular-list (list (length (cdr e)) (eq (car (cdr e)) (cdr l))))))");
        assert_eq!(vm.eval_source(&source).and_then(romacs_vm::Local::display), Ok("(1 t)".to_owned()), "{call}");
    }
}
