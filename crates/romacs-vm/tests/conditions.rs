use romacs_vm::{Form, Vm};
use serde_json::json;

/// Romacs's own built-in condition, which GNU's catalog lacks, reads as
/// GNU's do: its ancestry and its message, found by its name.
#[test]
fn romacs_builtin_condition_has_its_conditions_and_message() {
    let mut vm = Vm::new();
    for (property, expected) in [
        ("error-conditions", "(not-unicode-string error)"),
        ("error-message", "\"String is not Unicode text\""),
    ] {
        let form = json!(["get", ["quote", "not-unicode-string"], ["quote", property]]);
        let entry = vm.compile(&Form::from_json(form).unwrap()).unwrap();
        assert_eq!(vm.execute(entry).and_then(romacs_vm::Local::display), Ok(expected.to_owned()), "{property}");
    }
}

#[test]
fn runtime_hierarchy_and_success_arm() {
    let mut vm = Vm::new();
    let form = Form::from_json(json!(["progn",
        ["define-error", ["quote", "s49-parent"], {"string": "Parent"}],
        ["define-error", ["quote", "s49-child"], {"string": "Child"}, ["quote", "s49-parent"]],
        ["vector",
            ["condition-case", "e", ["signal", ["quote", "s49-child"], "nil"], ["s49-parent", 7], ["error", 9]],
            ["condition-case", "e", 42, [":success", ["+", "e", 1]]]]])).unwrap();
    let entry = vm.compile(&form).unwrap();
    let result = vm.execute(entry).and_then(romacs_vm::Local::display);
    assert_eq!(result, Ok("[7 43]".into()));

    // Reproduce json.el's change in error ancestry with `define-error'
    // alone, without loading the library.
    let worlds = json!([
        ["json-end-of-file", "json-parse-error", "json-error", "error"],
        ["json-end-of-file", "end-of-file", "error", "json-error"]
    ]);
    let worlds = worlds.as_array().unwrap();
    assert_eq!(worlds.len(), 2);
    assert_ne!(worlds[0], worlds[1]);
    for (index, ancestors) in worlds.iter().enumerate() {
        let ancestors = ancestors.as_array().unwrap();
        if index == 1 {
            let redefine = Form::from_json(json!([
                "define-error", ["quote", "json-end-of-file"],
                {"string": "End of file while parsing JSON"},
                ["quote", &ancestors[1..]]
            ]))
            .unwrap();
            vm.eval_form(&redefine).unwrap();
        }
        let projection = Form::from_json(json!([
            "get",
            ["quote", "json-end-of-file"],
            ["quote", "error-conditions"]
        ]))
        .unwrap();
        let expected = format!(
            "({})",
            ancestors
                .iter()
                .map(|a| a.as_str().unwrap())
                .collect::<Vec<_>>()
                .join(" ")
        );
        let actual = vm
            .eval_form(&projection)
            .and_then(romacs_vm::Local::display);
        assert_eq!(actual, Ok(expected), "json ancestry world {index}");
        for parent in &ancestors[1..] {
            let handler = Form::from_json(json!([
                "condition-case",
                "nil",
                ["signal", ["quote", "json-end-of-file"], "nil"],
                [parent, 7],
                ["t", 9]
            ]))
            .unwrap();
            let actual = vm.eval_form(&handler).and_then(romacs_vm::Local::display);
            assert_eq!(
                actual,
                Ok("7".into()),
                "json ancestry world {index}: {parent}"
            );
        }
    }
}

/// The condition properties are ordinary plist entries, as on pinned GNU
/// (answers from its `-Q --batch`): `define-error` puts them, a whole-plist
/// read shows them, built-ins included, `setplist` replaces them, and a
/// built-in's list edited in place is the one `signal` reads. A built-in's
/// go on its plist when first seen, which is no write of the symbol.
#[test]
fn condition_properties_are_the_plist() {
    let mut vm = Vm::new();
    for (source, expected) in [
        ("(progn (condition-case nil (signal 'overflow-error nil) (error nil)) (romacs--written-p 'overflow-error))", "nil"),
        ("(progn (define-error 'c10-made \"Made\") (symbol-plist 'c10-made))", "(error-conditions (c10-made error) error-message \"Made\")"),
        ("(progn (define-error 'c10-nomsg nil) (symbol-plist 'c10-nomsg))", "(error-conditions (c10-nomsg error))"),
        ("(symbol-plist 'arith-error)", "(error-conditions (arith-error error) error-message \"Arithmetic error\")"),
        ("(progn (setplist 'c10-set (list 'error-conditions (list 'c10-set 'error) 'error-message \"C!\")) \
          (condition-case e (signal 'c10-set (list 1)) (error (error-message-string e))))", "\"C!: 1\""),
        ("(progn (define-error 'c10-rep \"Old\") \
          (setplist 'c10-rep (list 'error-conditions (list 'c10-rep 'error) 'error-message \"New\")) \
          (condition-case e (signal 'c10-rep (list 2)) (error (error-message-string e))))", "\"New: 2\""),
        ("(progn (put 'c10-p 'error-conditions (list 'error)) (define-error 'c10-q \"Q\" 'c10-p) (get 'c10-q 'error-conditions))", "(c10-q c10-p error)"),
        ("(let ((l (get 'arith-error 'error-conditions))) (setcdr l (list 'c10-extra 'error)) \
          (prog1 (condition-case nil (signal 'arith-error nil) (c10-extra 'caught-extra)) (setcdr l (list 'error))))", "caught-extra"),
    ] {
        assert_eq!(vm.eval_source(source).and_then(romacs_vm::Local::display), Ok(expected.to_owned()), "{source}");
    }
}

fn signalled(vm: &mut Vm, call: &str) -> String {
    let source = format!("(condition-case e {call} (error e))");
    vm.eval_source(&source).and_then(romacs_vm::Local::display).unwrap_or_else(|error| panic!("{call}: {error}"))
}

/// The subr and the count, as GNU `funcall_subr` signals. In GNU a direct
/// call, the first here, names the symbol instead (`eval_sub`).
#[test]
fn a_miscounted_throw_or_signal_names_its_subr() {
    let mut vm = Vm::new();
    for (call, function, count) in [
        ("(throw 'a)", "throw", 1), ("(funcall 'throw)", "throw", 0), ("(apply 'throw '(1 2 3))", "throw", 3),
        ("(funcall 'signal)", "signal", 0), ("(funcall 'signal 1 2 3)", "signal", 3),
    ] {
        assert_eq!(signalled(&mut vm, call), format!("(wrong-number-of-arguments #<subr {function}> {count})"), "{call}");
    }
}

/// eval.c `signal_or_quit`: an error object is signalled again, given as the
/// condition with no data or as the data of nil, and its car must be a symbol.
#[test]
fn an_error_object_is_signalled_again_from_either_argument() {
    let mut vm = Vm::new();
    for (call, expected) in [
        ("(signal nil '(wrong-type-argument listp 1))", "(wrong-type-argument listp 1)"),
        ("(signal '(wrong-type-argument listp 1))", "(wrong-type-argument listp 1)"),
        ("(signal '(wrong-type-argument listp 1) nil)", "(wrong-type-argument listp 1)"),
        ("(condition-case e (signal nil '(wrong-type-argument listp 1)) (wrong-type-argument (cons 'caught e)))", "(caught wrong-type-argument listp 1)"),
        ("(signal nil '(error . 5))", "(error . 5)"),
        ("(signal nil 5)", "(error . 5)"),
        ("(signal nil nil)", "(error)"),
        ("(signal nil)", "(error)"),
        ("(signal 'error 5)", "(error . 5)"),
        ("(signal nil '(5))", "(wrong-type-argument symbolp 5)"),
        ("(signal nil '(5 6))", "(wrong-type-argument symbolp 5)"),
        ("(signal '(5 1))", "(wrong-type-argument symbolp 5)"),
        ("(signal '(error 1) '(2))", "(wrong-type-argument symbolp (error 1))"),
        ("(signal \"s\" 1)", "(wrong-type-argument symbolp \"s\")"),
    ] {
        assert_eq!(signalled(&mut vm, call), expected, "{call}");
    }
}

/// eval.c `signal_or_quit`: an error object is one by its car's
/// `error-conditions`.
#[test]
fn an_error_object_must_name_a_condition() {
    let mut vm = Vm::new();
    for call in ["(signal '(no-such 1))", "(signal nil '(no-such 1))", "(signal nil '(no-such . 1))"] {
        assert_eq!(signalled(&mut vm, call), r#"(error "Invalid error symbol" no-such)"#, "{call}");
    }
    assert_eq!(signalled(&mut vm, "(signal nil '(t 1))"), r#"(error "Invalid error symbol" t)"#);
    for call in ["(signal nil '(nil))", "(signal nil '(nil 1))"] {
        assert_eq!(signalled(&mut vm, call), r#"(error "Invalid error symbol")"#, "{call}");
    }
    vm.eval_source("(put 'made-here 'error-conditions '(made-here error))").unwrap();
    assert_eq!(signalled(&mut vm, "(signal nil '(made-here 1))"), "(made-here 1)");
}

/// The object's name is checked after the signal hook, which may leave or
/// define it, and the hook hears of the error the check raises.
#[test]
fn an_error_object_is_checked_after_the_signal_hook() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let cases = [
        ("(catch 'seen (condition-case e (let ((signal-hook-function (lambda (c d) (if (eq c 'plugin-failure) (throw 'seen d))))) (signal '(plugin-failure 42))) (error e)))", "(42)"),
        ("(condition-case e (let ((signal-hook-function (lambda (&rest _) (put 'plugin-late 'error-conditions '(plugin-late error))))) (signal '(plugin-late 7))) (error e))", "(plugin-late 7)"),
        ("(condition-case e (signal '(plugin-none 7)) (error e) (t (list 'other e)))", r#"(error "Invalid error symbol" plugin-none)"#),
        ("(let (heard) (condition-case nil (let ((signal-hook-function (lambda (c _) (setq heard (cons c heard))))) (signal '(plugin-none 7))) (error heard)))", "(error plugin-none)"),
    ];
    let answers = cases.map(|(source, _)| vm.eval_source(source).and_then(romacs_vm::Local::display).unwrap_or_else(|error| error));
    assert_eq!(answers, cases.map(|(_, expected)| expected));
}

/// An error object signalled again is the one every handler receives, past
/// a collection, the hook, a `handler-bind` and a cleanup.
#[test]
fn an_error_object_signalled_again_keeps_its_identity() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let mut value = |source: &str| vm.eval_source(source).and_then(romacs_vm::Local::display).unwrap_or_else(|error| panic!("{source}: {error}"));
    for call in ["(signal nil x)", "(signal x)", "(signal x nil)", "(funcall 'signal nil x)", "(condition-case f (signal nil x) (error (signal nil f)))",
        "(unwind-protect (signal nil x) (garbage-collect))", "(let ((signal-hook-function (lambda (&rest _) (garbage-collect)))) (signal x))"] {
        let source = format!("(let ((x (list 'error 5))) (condition-case e {call} (error (list (eq x e) e))))");
        assert_eq!(value(&source), "(t (error 5))", "{call}");
    }
    assert_eq!(value("(let ((x (list 'error 5)) got) (condition-case e (handler-bind-1 (lambda () (signal nil x)) 'error (lambda (o) (setq got (eq o x)))) (error (list got (eq x e)))))"), "(t t)");
    assert_eq!(value("(let (got) (condition-case e (let ((signal-hook-function (lambda (c d) (setq got (list c d))))) (signal '(error 5))) (error got)))"), "(error (5))");
}

/// lisp.h `SYMBOLP`: a positioned symbol names its condition while the flag
/// is set, and the handler's object keeps it.
#[test]
fn a_positioned_symbol_is_signalled_as_its_condition() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source("(setq positioned (position-symbol 'arith-error 3))").unwrap();
    for (flag, call, expected) in [
        ("t", "(signal positioned '(1))", "(caught t (1))"),
        ("t", "(signal nil (list positioned 1))", "(caught t (1))"),
        ("nil", "(signal positioned '(1))", "(wrong-type-argument symbolp t)"),
    ] {
        let source = format!("(condition-case e (let ((symbols-with-pos-enabled {flag})) {call}) (arith-error (list 'caught (symbol-with-pos-p (car e)) (cdr e)))             (error (list (car e) (nth 1 e) (symbol-with-pos-p (nth 2 e)))))");
        assert_eq!(vm.eval_source(&source).and_then(romacs_vm::Local::display).as_deref(), Ok(expected), "{flag}: {call}");
    }
}

/// An error the signal hook raises was searched where it arose: its handlers
/// run once, and the clause chosen then stands though its ancestry changes.
#[test]
fn an_error_from_the_signal_hook_is_searched_once() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let mut value = |source: &str| vm.eval_source(source).and_then(romacs_vm::Local::display).unwrap_or_else(|error| panic!("{source}: {error}"));
    assert_eq!(value("(let ((n 0) (signal-hook-function (lambda (&rest _) (let ((signal-hook-function nil)) (signal 'arith-error nil)))))
        (condition-case nil (handler-bind-1 (lambda () (car 1)) 'arith-error (lambda (_) (setq n (1+ n)))) (error n)))"), "1");
    value("(put 'moved 'error-conditions '(moved first))");
    assert_eq!(value("(let ((signal-hook-function (lambda (&rest _) (let ((signal-hook-function nil))
          (unwind-protect (signal 'moved nil) (put 'moved 'error-conditions '(moved second)))))))
        (condition-case nil (car 1) (second 'second) (first 'first)))"), "first");
}

/// The signal hook receives a positioned name as it was signalled.
#[test]
fn the_signal_hook_hears_a_positioned_name() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    for (call, expected) in [("(signal (position-symbol 'error 1) nil)", "(t nil)"), ("(signal (list (position-symbol 'error 1) 7))", "(t (7))"), ("(signal 'error '(7))", "(nil (7))")] {
        let source = format!("(let ((symbols-with-pos-enabled t) got) (condition-case nil
            (let ((signal-hook-function (lambda (c d) (setq got (list (symbol-with-pos-p c) d))))) {call}) (error got)))");
        assert_eq!(vm.eval_source(&source).and_then(romacs_vm::Local::display).as_deref(), Ok(expected), "{call}");
    }
}

/// GNU's search takes `memq` of the ancestry, so one that is no list is the
/// error.
#[test]
fn an_ancestry_that_is_no_list_is_the_error() {
    let mut vm = Vm::new();
    vm.eval_source("(put 'bad 'error-conditions 1)").unwrap();
    for call in ["(signal nil '(bad))", "(signal '(bad 2))", "(signal 'bad nil)"] {
        for clauses in ["(error e) (t 'escaped)", "(t e)"] {
            let source = format!("(condition-case e {call} {clauses})");
            assert_eq!(vm.eval_source(&source).and_then(romacs_vm::Local::display).as_deref(), Ok("(wrong-type-argument listp 1)"), "{source}");
        }
    }
}

/// An internal window is valid but not live, a deleted one neither, and a
/// setter blames the window before the argument after it.
#[test]
fn a_window_setter_blames_the_internal_or_deleted_window() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.set_frame_geometry(80, 25, 1, 1).unwrap();
    vm.eval_source("(let ((h (window-pixel-height (setq a (selected-window)))))
        (set-window-new-pixel a (- h (/ h 2))) (setq other (split-window-internal a (/ h 2) nil 0.5) w (window-parent other)))").unwrap();
    let live = ["set-window-start w X", "set-window-point w X", "set-window-margins w X"].map(|call| (call, "window-live-p"));
    let blames = |vm: &mut Vm, calls: &[(&str, &str)]| for (call, predicate) in calls {
        for value in ["1", "'bad"] {
            let form = format!("(condition-case e ({}) (error (list (car e) (nth 1 e) (eq (nth 2 e) w))))", call.replace('X', value));
            assert_eq!(vm.eval_source(&form).and_then(romacs_vm::Local::display), Ok(format!("(wrong-type-argument {predicate} t)")), "{form}");
        }
    };
    blames(&mut vm, &live);
    vm.eval_source("(let ((h (window-pixel-height w))) (set-window-new-pixel a h) (set-window-new-pixel w h) (delete-window-internal other) (setq w other))").unwrap();
    blames(&mut vm, &live);
    blames(&mut vm, &["set-window-new-pixel w X", "split-window-internal w X nil nil"].map(|call| (call, "window-valid-p")));
}

/// `aref` and `aset` check the index's type, the array's, then the range.
#[test]
fn array_access_blames_the_index_then_the_array_then_the_range() {
    let mut vm = Vm::new();
    for value in ["nil", "5", "'a", "'(1)", "1.5", "(ash 1 70)", "(make-hash-table)", "(symbol-function 'car)", "(make-marker)"] {
        for index in ["-1", "0"] {
            for call in [format!("(aref x {index})"), format!("(aset x {index} 0)")] {
                let form = format!("(let ((x {value})) (condition-case e {call} (error (list (car e) (nth 1 e) (eq (nth 2 e) x)))))");
                assert_eq!(signalled(&mut vm, &form), "(wrong-type-argument arrayp t)", "{call} of {value}");
            }
        }
        assert_eq!(signalled(&mut vm, &format!("(aref {value} 'bad)")), "(wrong-type-argument fixnump bad)", "{value}");
        assert_eq!(signalled(&mut vm, &format!("(aset {value} (ash 1 70) 0)")), "(wrong-type-argument fixnump 1180591620717411303424)", "{value}");
    }
    for (call, expected) in [
        ("(aref [1] -1)", "(args-out-of-range [1] -1)"),
        ("(aref \"abc\" 9)", "(args-out-of-range \"abc\" 9)"),
        ("(aset (vector 1) 5 0)", "(args-out-of-range [1] 5)"),
        ("(aset (copy-sequence \"abc\") 0 'x)", "(wrong-type-argument characterp x)"),
        ("(aset (copy-sequence \"abc\") 9 'x)", "(args-out-of-range \"abc\" 9)"),
        ("(aref (make-char-table 'x) -1)", "(wrong-type-argument characterp -1)"),
        ("(aset (make-char-table 'x) -1 0)", "(wrong-type-argument characterp -1)"),
        ("(aref (lambda () 1) 'x)", "(wrong-type-argument fixnump x)"),
        ("(car (condition-case e (aref (lambda () 1) 99) (error e)))", "args-out-of-range"),
        ("(nth 1 (condition-case e (aset (lambda () 1) 0 0) (error e)))", "arrayp"),
    ] {
        assert_eq!(signalled(&mut vm, call), expected, "{call}");
    }
}

/// The predicate and argument pinned GNU blames in a bad call of each.
#[test]
fn a_wrong_type_names_the_predicate_and_argument_gnu_does() {
    let mut vm = Vm::new();
    for (predicate, calls) in [
        ("stringp", &["format X", "get-buffer X", "switch-to-buffer X", "string-as-unibyte X", "string-as-multibyte X", "string-to-unibyte X"][..]),
        ("symbolp", &["boundp X", "fboundp X", "set X 1", "makunbound X", "make-local-variable X", "make-variable-buffer-local X", "symbol-value X",
            "special-variable-p X", "defalias X 'car", "documentation-property X 'variable-documentation", "documentation-property X 'p"]),
        ("fixnump", &["byte-to-position X", "split-window-internal nil X nil nil"]),
        ("integerp", &["unibyte-string X", "unibyte-string 1 X", "set-window-new-pixel nil X", "set-window-margins nil X", "set-window-margins nil 1 X"]),
        ("integer-or-marker-p", &["position-bytes X", "buffer-substring X 1", "buffer-substring 1 X", "buffer-substring-no-properties X X",
            "get-text-property X 'p", "text-properties-at X", "get-char-property X 'p", "get-char-property X 'p 5", "set-marker (make-marker) X",
            "make-overlay X 1", "make-overlay 1 X", "move-overlay (make-overlay 1 1) X 1", "move-overlay (make-overlay 1 1) 1 X",
            "set-window-start nil X", "set-window-point nil X"]),
        ("buffer-or-string-p", &["get-text-property 1 'p X", "get-text-property 'a 'p X", "text-properties-at 1 X", "get-char-property 1 'p X"]),
        ("bufferp", &["set-marker (make-marker) 1 X", "set-marker 5 1 X", "make-overlay 1 1 X", "make-overlay 'a 1 X", "move-overlay (make-overlay 1 1) 'a 1 X"]),
        ("windowp", &["window-buffer X", "window-parameter X 'p", "set-window-parameter X 'p 1", "delete-window-internal X"]),
        ("window-live-p", &["window-start X", "window-point X", "window-vscroll X", "set-window-vscroll X 1", "set-window-margins X 'a", "set-window-start X 'a", "window-margins X"]),
        ("window-valid-p", &["window-total-height X", "window-total-width X", "window-pixel-width X", "window-pixel-height X", "window-new-pixel X",
            "set-window-new-pixel X 'a", "window-parent X", "window-next-sibling X", "window-prev-sibling X", "window-parameters X", "split-window-internal X 5 nil nil"]),
        ("keymapp", &["define-key X \"a\" 'car"]),
        ("arrayp", &["define-key (make-sparse-keymap) X 'car"]),
        ("consp", &["make-interpreted-closure nil X nil"]),
    ] {
        for call in calls {
            let form = format!("(let ((x 1.5)) (condition-case e ({}) (error (list (car e) (nth 1 e) (eq (nth 2 e) x)))))", call.replace('X', "x"));
            assert_eq!(signalled(&mut vm, &form), format!("(wrong-type-argument {predicate} t)"), "{call}");
        }
    }
    // `make-interpreted-closure' checks its body, its arguments, then the
    // interactive form and its cdr. What GNU accepts is given no blame.
    for (call, expected) in [
        ("(make-interpreted-closure '(a) '(a) nil nil 'bad)", "(wrong-type-argument listp bad)"),
        ("(make-interpreted-closure '(a) '(a) nil nil '(interactive . bad))", "(wrong-type-argument listp bad)"),
        ("(make-interpreted-closure 'args '(a) nil nil 'bad)", "(wrong-type-argument listp args)"),
        ("(make-interpreted-closure '(a) 'body nil nil 'bad)", "(wrong-type-argument consp body)"),
        ("(make-interpreted-closure '(a) '(a . 5) nil)", "(wrong-type-argument)"),
    ] {
        assert_eq!(signalled(&mut vm, call), expected, "{call}");
    }
    for constant in ["nil", "t"] {
        assert_eq!(signalled(&mut vm, &format!("(make-variable-buffer-local {constant})")), format!("(setting-constant {constant})"));
    }
    assert_eq!(signalled(&mut vm, "(defalias nil 'car)"), "(setting-constant nil)");
}
