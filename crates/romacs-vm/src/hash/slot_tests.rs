use super::{HashFault, HashTable, Native, Test, Value, Weakness};
use crate::data::Object;

#[test]
fn empty_strong_and_weak_tables_keep_their_user_test_symbols() {
    let mut vm = crate::Vm::new();
    vm.set_gc_verify(true);
    vm.eval_source_raw(
        r#"(defun test-table (name weakness)
             (put name 'sentinel (list name))
             (define-hash-table-test name #'equal-including-properties #'sxhash-equal-including-properties)
             (make-hash-table :test name :weakness weakness))
           (setq strong (test-table (make-symbol "strong") nil)
                 weak (test-table (make-symbol "weak") 'key)
                 control (test-table 'interned nil))"#
    ).unwrap();
    vm.collect_garbage();
    let names = vm.eval_source_raw(
        "(defun test-info (table)
           (let ((name (hash-table-test table)))
             (list (symbol-name name) (eq name (car (get name 'sentinel))))))
         (list (test-info strong) (test-info weak) (test-info control))"
    ).and_then(|v| vm.display(v));
    assert_eq!(names.as_deref(), Ok(r#"(("strong" t) ("weak" t) ("interned" t))"#));

    vm.eval_source_raw(
        r#"(defun add-key (table) (puthash (make-symbol "key") t table))
           (add-key strong) (add-key weak)"#
    ).unwrap();
    vm.collect_compacting();
    let counts = vm.eval_source_raw("(list (hash-table-count strong) (hash-table-count weak))").and_then(|v| vm.display(v));
    assert_eq!(counts.as_deref(), Ok("(1 0)"));
}

#[test]
fn collision_chains_unlink_head_middle_and_tail_then_reuse_slots_in_reverse() {
    let mut table = HashTable::new(Test::Eq, Weakness::None, 0);
    // Give each key the same hash to force collisions across resizes.
    for key in 0..10 {
        table.insert(Value::expect_fixnum(key), Value::NIL, 7, false);
    }
    for index in [9, 4, 0] {
        table.remove(index);
        assert_eq!(table.identity_slot(Value::expect_fixnum(index), 7), None);
    }
    table.rebuild();
    for index in [1, 2, 3, 5, 6, 7, 8] {
        assert_eq!(table.identity_slot(Value::expect_fixnum(index), 7), Some(index));
    }
    for (key, slot) in [(10, 0), (11, 4), (12, 9)] {
        let key = Value::expect_fixnum(key);
        table.insert(key, Value::TRUE, 7, false);
        assert_eq!(table.identity_slot(key, 7), Some(slot));
    }
    assert_eq!(table.count(), 10);
}

#[test]
fn circular_spines_compare_both_periods_and_keep_dotted_tails() {
    let mut vm = crate::Vm::new();
    let result = vm.eval_source_raw(
        "(let ((a (list 1 2)) (b (list 1 2 1 2)) (c (list 1 2 1 3)))
           (setcdr (cdr a) a)
           (setcdr (cdr (cdr (cdr b))) b)
           (setcdr (cdr (cdr (cdr c))) c)
           (list (equal a b) (equal b a) (equal a c) (equal c b)
                 (equal a '(1 2 1 2)) (equal '(1 2 . 1) a)
                 (equal '(1 . [2]) '(1 . [2])) (equal '(1 . [2]) '(1 . [3]))))"
    ).and_then(|v| vm.display(v));
    assert_eq!(result.as_deref(), Ok("(t t nil nil nil nil t nil)"));
}

#[test]
fn printing_uses_the_callers_encoding_and_limits_whole_entries() {
    let mut vm = crate::Vm::new();
    let table = vm.eval_source_raw(
        r#"(setq h (make-hash-table :test 'equal))
           (puthash "λ" (unibyte-string 255 65) h)
           (puthash 'other 42 h)
           h"#
    ).unwrap();
    assert_eq!(vm.display(table).as_deref(), Ok(r#"#s(hash-table test equal data ("λ" #u8(255 65) other 42))"#));
    let printed = vm.eval_source_raw(
        "(let ((print-length 1) (print-escape-nonascii t) (print-escape-multibyte nil))
           (prin1-to-string h))"
    ).unwrap();
    assert_eq!(vm.str_view(printed).unwrap().bytes, r#"#s(hash-table test equal data ("λ" "\377A" ...))"#.as_bytes());
    let hidden = vm.eval_source_raw("(let ((print-length 0)) (prin1-to-string h))").unwrap();
    assert_eq!(vm.str_view(hidden).unwrap().bytes, b"#s(hash-table test equal data (...))");
}

#[test]
fn nested_keys_follow_markers_and_compare_properties_only_when_requested() {
    let mut vm = crate::Vm::new();
    vm.install_lisp_prelude().unwrap();
    let result = vm.eval_source_raw(
        r#"(define-hash-table-test 'with-props #'equal-including-properties #'sxhash-equal-including-properties)
           (with-temp-buffer
             (insert "λz")
             (goto-char 2)
             (let* ((a (point-marker)) (b (copy-marker a t))
                    (s (propertize "x" 'face 'bold))
                    (left (vector (list a s))) (right (vector (list b "x")))
                    (plain (make-hash-table :test 'equal))
                    (props (make-hash-table :test 'with-props)))
               (puthash left 1 plain)
               (puthash left 2 props)
               (list (gethash right plain) (gethash right props)
                     (gethash (vector (list b (copy-sequence s))) props)
                     (progn (insert "λ") (equal a b))
                     (progn (set-marker a nil) (set-marker b nil) (equal a b)))))"#
    ).and_then(|v| vm.display(v));
    assert_eq!(result.as_deref(), Ok("(1 nil 2 nil t)"));
}

/// A key that stays put is hashed by what it contains, so a collection that
/// moves only the contents must rebuild the index (`HashTable::forward`).
/// The lookup key is a new cons: the stored one would be found by identity
/// whenever the two hashes share a bucket.
#[test]
fn an_equal_key_is_found_after_only_its_contents_move() {
    let object = |test| Object::HashTable(Box::new(HashTable::new(test, Weakness::None, 0)));
    for test in [Test::Equal, Test::User(Value::NIL, Native::EqualIncludingProperties)] {
        let mut vm = crate::Vm::new();
        vm.set_gc_moving(true);
        vm.collect(&mut []);
        let still = vm.allocate_object(object(Test::Eq));
        vm.allocate_object(object(Test::Eq));
        let inner = vm.allocate_object(object(Test::Eq));
        let key = vm.alloc_cons(inner, Value::NIL);
        let content = vm.alloc_cons(Value::expect_fixnum(7), Value::NIL);
        // One entry each: moved contents, stable contents, and an identity
        // whose object stays put.
        let tables = [(test, key), (test, content), (Test::Eq, still)].map(|(test, key)| {
            let table = vm.allocate_object(object(test));
            assert!(vm.hash_put(table, key, Value::TRUE).is_ok());
            table
        });
        let mut roots = [still, inner, key, content, tables[0], tables[1], tables[2]];
        vm.collect(&mut roots);
        assert_eq!((roots[0], roots[2], roots[3]), (still, key, content), "the keys stay put");
        assert_ne!(roots[1], inner, "what the first contains moves");
        let stale = [4, 5, 6].map(|i| matches!(vm.object_if(roots[i]), Some(Object::HashTable(t)) if t.state.is_stale()));
        let equal = vm.alloc_cons(roots[1], Value::NIL);
        assert_ne!(equal, key);
        assert_eq!(vm.hash_get(roots[4], equal, Value::NIL).ok(), Some(Value::TRUE), "{test:?} finds its key");
        assert_eq!(stale, [true, false, false], "only the first table's index is rebuilt");
    }
}

/// A user's table has `Test::Eq` for its test. What runs no Lisp must not
/// take it for an `eq` table: not for the very key it holds, nor a fixnum or a
/// symbol, which the fast paths know, nor once a collection emptied a slot.
#[test]
fn what_runs_no_lisp_never_takes_a_users_table_for_an_eq_table() {
    let mut vm = crate::Vm::new();
    let table = vm.eval_source_raw(
        "(define-hash-table-test 'mine 'equal 'sxhash-equal)
         (setq keys (list (list 1) 2 'three) mine (make-hash-table :test 'mine))
         (puthash (car keys) 0 mine) (puthash 2 0 mine) (puthash 'three 0 mine) (puthash 4 0 mine) mine"
    ).unwrap();
    let keys = vm.eval_source_raw("keys").unwrap();
    let keys = vm.list_values(keys).unwrap();
    let copy = vm.eval_source_raw("(copy-hash-table mine)").unwrap();
    let refused = |answer| matches!(answer, Err(HashFault::UserTest(_)));
    for table in [table, copy] {
        for swept in [false, true] {
            for &key in &keys {
                if swept {
                    let index = table.payload() - 1;
                    let slot = vm.table_mut(index).0.entries().last().unwrap().0;
                    if vm.table_mut(index).0.count() > keys.len() { vm.table_mut(index).0.sweep(slot); }
                }
                assert!(refused(vm.hash_get(table, key, Value::NIL)));
                assert!(refused(vm.hash_put(table, key, Value::TRUE)));
                assert!(refused(vm.hash_remove(table, key)));
            }
        }
        let Some(Object::HashTable(t)) = vm.object_if(table) else { panic!("a table") };
        assert!(!t.tests_by(Test::Eq));
        assert_eq!(t.entries().map(|(_, _, value)| value).collect::<Vec<_>>(), [Value::expect_fixnum(0); 3], "nothing was stored or removed");
    }
}
