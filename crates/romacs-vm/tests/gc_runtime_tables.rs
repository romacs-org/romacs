//! Weak keys observe identity without keeping the runtime tables' values alive.
use romacs_vm::Vm;
include!("support/eval_ok.rs");
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;

#[test]
fn translation_keeps_the_delayed_switch_and_the_stream_keeps_the_raw_click() {
    let mut vm = gnu_lisp::gnu_lisp(&[]);
    vm.set_gc_moving(true);
    eval(
        &mut vm,
        r"(setq seen (make-hash-table :test 'eq :weakness 'key)
                key-translation-map (make-sparse-keymap))
          (define-key key-translation-map [mouse-9]
            (lambda (_prompt) (garbage-collect) [f9]))
          (let ((switch (list 'switch-frame (selected-frame)))
                (pos (list (selected-window) 1 (cons 3 4) 5)))
            (puthash switch 'switch seen)
            (puthash (list 'discard) 'dead seen)
            (setq unread-command-events (list switch (list 'mouse-9 pos))))
          nil",
    );
    assert_eq!(
        eval(
            &mut vm,
            "(list (read-key-sequence nil) (hash-table-count seen)
                   (gethash (read-event nil nil 0) seen))"
        ),
        "([f9] 1 switch)"
    );

    // GNU copies cons events into the raw buffer. Track that entry itself.
    eval(
        &mut vm,
        "(puthash (aref (this-single-command-raw-keys) 0) 'raw seen)
         (setq last-input-event nil last-nonmenu-event nil)",
    );
    vm.collect_compacting();
    assert_eq!(eval(&mut vm, "(hash-table-count seen)"), "1");
    assert_eq!(
        eval(
            &mut vm,
            "(let ((event (aref (this-single-command-raw-keys) 0)))
               (list (gethash event seen)
                     (equal event (list 'mouse-9 (list (selected-window) 1 (cons 3 4) 5)))))"
        ),
        "(raw t)"
    );
    eval(
        &mut vm,
        "(setq unread-command-events '(f9)) (read-key-sequence nil)",
    );
    vm.collect_compacting();
    assert_eq!(eval(&mut vm, "(hash-table-count seen)"), "0");
}

#[test]
fn only_the_empty_json_array_is_shared_across_collection() {
    let mut vm = Vm::new();
    // Allocate the dead vector first so compaction moves the cached empty vector.
    eval(
        &mut vm,
        r#"(setq seen (make-hash-table :test 'eq :weakness 'key))
           (puthash (json-parse-string "[1]") 'discard seen)
           (puthash (json-parse-string "[]") 'empty seen)"#,
    );
    vm.collect_compacting();
    assert_eq!(eval(&mut vm, "(hash-table-count seen)"), "1");
    assert_eq!(
        eval(
            &mut vm,
            r#"(gethash (aref (json-parse-string "[[]]") 0) seen)"#
        ),
        "empty"
    );
}
