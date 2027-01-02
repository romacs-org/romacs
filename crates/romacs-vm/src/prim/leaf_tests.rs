use super::*;
use super::leaf::Kind;
use crate::{GeneratedName, bytes, forwarded::PerBuffer};

fn ok<T>(result: std::result::Result<T, Fault>) -> T {
    result.unwrap_or_else(|_| panic!("unexpected Leaf fault"))
}
fn int(n: i64) -> Value { Value::integer(n).unwrap() }

#[test]
fn entry_barrier_initialized_case_mapping_stays_clean() {
    let mut vm = Vm::new();
    vm.eval_source_raw(
        "(setq entry-case (make-char-table 'case-table)) (set-case-table entry-case)",
    )
    .unwrap();
    vm.check_buffer_entry_store(false, |vm, _| {
        let expected = vm.var(vm.names["entry-case"]);
        assert_eq!(ok(Leaf::new(vm).current_case_mapping(true)), expected);
    });
}

#[test]
fn entry_barrier_initializing_case_mapping_dirties_the_buffer() {
    let mut vm = Vm::new();
    vm.eval_source_raw("(current-buffer)").unwrap();
    let index = vm.buffer_index().unwrap();
    let data::Object::Buffer(text) = vm.objects.entry_mut(index) else {
        panic!("expected a multibyte buffer")
    };
    text.case_tables = [Value::NIL; 4];

    vm.check_buffer_entry_store(true, |vm, index| {
        let expected = *vm.standard_cases.roots();
        assert_ne!(expected[0], Value::NIL);
        assert_eq!(ok(Leaf::new(vm).current_case_mapping(true)), expected[0]);
        let data::Object::Buffer(text) = &vm.objects[index] else {
            panic!("expected a multibyte buffer")
        };
        assert_eq!(text.case_tables, expected);
    });
}

#[test]
fn leaf_capability_surface_is_present() {
    // Resolve the actual methods from outside the private leaf module.
    let _ = (
        Leaf::string, Leaf::byte_string, Leaf::string_text, Leaf::string_bytes,
        Leaf::vector, Leaf::vector_values, Leaf::vector_len, Leaf::vector_get, Leaf::vector_set,
        Leaf::setcar, Leaf::setcdr, Leaf::float, Leaf::float_value, Leaf::eq, Leaf::eql, Leaf::equal,
        Leaf::symbol_name, Leaf::default_cell, Leaf::default_cell_set, Leaf::symbol_function,
        Leaf::set_symbol_function, Leaf::intern, Leaf::obarray_lookup, Leaf::obarray_symbols, Leaf::kind,
    );
}

#[test]
fn hidden_values_distinguish_unset_from_stored_nil() {
    let mut vm = Vm::new();
    let mut cx = Leaf::new(&mut vm);
    let name = "#:hidden-cell-test";
    assert_eq!(cx.hidden_value_if_bound(name), None);
    assert_eq!(cx.hidden_value(name), Value::NIL);
    for value in [Value::NIL, Value::TRUE] {
        cx.set_hidden_value(name, value);
        assert_eq!(cx.hidden_value_if_bound(name), Some(value));
        assert_eq!(cx.hidden_value(name), value);
    }
}

#[test]
fn leaf_owned_readers_allow_allocation_and_mutation_after_read() {
    let mut vm = Vm::new();
    let before = vm.heap_stats().collections;
    let mut cx = Leaf::new(&mut vm);
    let text = cx.string("héλ🙂");
    let text_copy: String = ok(cx.string_text(text));
    let bytes_copy: Vec<u8> = ok(cx.string_bytes(text));
    let raw = cx.byte_string(&[0, 0x80, 0xff]);
    assert_eq!(ok(cx.string_bytes(raw)), [0, 0x80, 0xff]);
    // P1a: Unicode-only readers keep rejecting raw bytes, now with the
    // named NotUnicode boundary fault required by the string substrate contract.
    assert!(matches!(cx.string_text(raw), Err(Fault::NotUnicode(v)) if v == raw));
    let vector = cx.vector(&[text, raw]);
    let values: Vec<Value> = ok(cx.vector_values(vector));
    let item: Value = ok(cx.vector_get(vector, int(0)));
    let replacement = cx.string("replacement");
    assert_eq!(ok(cx.vector_set(vector, int(0), replacement)), replacement);
    assert_eq!(ok(cx.vector_get(vector, int(0))), replacement);
    assert_eq!(ok(cx.vector_len(vector)), 2);
    assert_eq!(values, [text, raw]);
    assert_eq!(item, text);
    assert_eq!(text_copy, "héλ🙂");
    assert_eq!(bytes_copy, "héλ🙂".as_bytes());
    for index in [-1, 2, Value::MAX_FIXNUM] {
        assert!(matches!(cx.vector_get(vector, int(index)), Err(Fault::Range(v, i)) if v == vector && i == int(index)));
        assert!(matches!(cx.vector_set(vector, int(index), replacement), Err(Fault::Range(v, i)) if v == vector && i == int(index)));
    }
    assert!(matches!(cx.vector_get(vector, raw), Err(Fault::Wrong("integerp", v)) if v == raw));
    for _ in 0..100 { cx.string("allocation without collection"); }
    assert_eq!(vm.heap_stats().collections, before);
}

#[test]
fn a_minor_keeps_young_values_written_to_old_vector_and_record_slots() {
    let mut vm = Vm::new();
    vm.set_gc_verify(true);
    let mut cx = Leaf::new(&mut vm);
    let tag = cx.intern("point");
    let mut roots = [cx.vector(&[Value::NIL; 2]), ok(cx.record(vec![tag, Value::NIL]))];
    vm.collect(&mut roots);

    let [vector, record] = roots;
    let mut cx = Leaf::new(&mut vm);
    let first = cx.cons(int(1), Value::NIL);
    let second = cx.cons(int(2), Value::NIL);
    ok(cx.vector_slots_mut(vector)).fill(first);
    ok(cx.record_set(record, 1, second));
    assert!(matches!(cx.record_set(record, 2, first), Err(Fault::Range(v, i)) if v == record && i == int(2)));

    assert!(vm.collect_minor(&roots));
    assert_eq!(vm.display(vector), Ok("[(1) (1)]".into()));
    assert_eq!(vm.display(record), Ok("#s(point (2))".into()));
}

#[test]
fn leaf_cons_mutation_and_typed_reader_errors() {
    let mut vm = Vm::new();
    let mut cx = Leaf::new(&mut vm);
    let pair = cx.cons(int(1), int(2));
    assert_eq!(ok(cx.setcar(pair, int(3))), int(3));
    assert_eq!(cx.pair(pair), Some((int(3), int(2))));
    assert_eq!(ok(cx.setcdr(pair, pair)), pair);
    assert_eq!(cx.pair(pair), Some((int(3), pair)));
    assert!(matches!(cx.setcar(Value::NIL, pair), Err(Fault::Wrong("consp", Value::NIL))));
    assert!(matches!(cx.setcdr(int(1), pair), Err(Fault::Wrong("consp", _))));
    assert!(matches!(cx.string_text(pair), Err(Fault::Wrong("stringp", v)) if v == pair));
    assert!(matches!(cx.string_bytes(pair), Err(Fault::Wrong("stringp", v)) if v == pair));
    assert!(matches!(cx.vector_values(pair), Err(Fault::Wrong("vectorp", v)) if v == pair));
    assert!(matches!(cx.float_value(pair), Err(Fault::Wrong("floatp", v)) if v == pair));
}

#[test]
fn leaf_gnu_float_bits_identity_and_structural_equality() {
    let mut vm = Vm::new();
    let mut cx = Leaf::new(&mut vm);
    for bits in [0u64, 0x8000_0000_0000_0000, 0x7ff8_0000_0000_0042, 0xfff8_0000_0000_0042] {
        let a = cx.float(f64::from_bits(bits));
        let b = cx.float(f64::from_bits(bits));
        assert_eq!(ok(cx.float_value(a)).to_bits(), bits);
        assert!(cx.eq(a, a));
        assert!(!cx.eq(a, b));
        assert!(cx.eql(a, b));
        assert!(matches!(cx.equal(a, b), Ok(true)));
    }
    let zero = cx.float(0.0);
    let negative = cx.float(-0.0);
    assert!(!cx.eql(zero, negative));
    assert!(matches!(cx.equal(zero, negative), Ok(false)));
    assert!(!cx.eql(zero, int(0)));
    let nan1 = cx.float(f64::from_bits(0x7ff8_0000_0000_0042));
    let nan2 = cx.float(f64::from_bits(0x7ff8_0000_0000_0043));
    assert!(!cx.eql(nan1, nan2));
    assert!(matches!(cx.equal(nan1, nan2), Ok(false)));
    let a = cx.string("same");
    let b = cx.byte_string(b"same");
    assert!(!cx.eq(a, b));
    assert!(matches!(cx.equal(a, b), Ok(true)));
    let va = cx.vector(&[a, int(1)]);
    let vb = cx.vector(&[b, int(1)]);
    assert!(matches!(cx.equal(va, vb), Ok(true)));
    ok(cx.vector_set(vb, int(1), int(2)));
    assert!(matches!(cx.equal(va, vb), Ok(false)));
    let ca = cx.cons(a, Value::NIL);
    let cb = cx.cons(b, Value::NIL);
    ok(cx.setcdr(ca, ca));
    ok(cx.setcdr(cb, cb));
    assert!(matches!(cx.equal(ca, cb), Ok(true)));
    ok(cx.setcar(cb, int(9)));
    assert!(matches!(cx.equal(ca, cb), Ok(false)));
}

#[test]
fn leaf_symbols_and_default_obarray_preserve_identity_and_cells() {
    let mut vm = Vm::new();
    let generated = vm.generated_symbol(GeneratedName(987_654));
    let mut cx = Leaf::new(&mut vm);
    assert_eq!(cx.obarray_lookup("leaf-new-symbol"), None);
    let symbol = cx.intern("leaf-new-symbol");
    assert_eq!(cx.intern("leaf-new-symbol"), symbol);
    assert_eq!(cx.obarray_lookup("leaf-new-symbol"), Some(symbol));
    assert_eq!(cx.obarray_lookup("nil"), Some(Value::NIL));
    assert_eq!(cx.obarray_lookup("t"), Some(Value::TRUE));
    assert_eq!(ok(cx.symbol_name(Value::NIL)), "nil");
    assert_eq!(ok(cx.symbol_name(Value::TRUE)), "t");
    let name: String = ok(cx.symbol_name(symbol));
    assert_eq!(name, "leaf-new-symbol");
    assert!(matches!(cx.default_cell(symbol), Err(Fault::VoidVariable(v)) if v == symbol));
    assert_eq!(ok(cx.default_cell_set(symbol, int(11))), int(11));
    assert_eq!(ok(cx.default_cell(symbol)), int(11));
    assert_eq!(ok(cx.symbol_function(symbol)), Value::NIL);
    let alias = cx.intern("car");
    assert_eq!(ok(cx.set_symbol_function(symbol, alias)), alias);
    assert_eq!(ok(cx.symbol_function(symbol)), alias);
    assert!(matches!(cx.set_symbol_function(symbol, symbol), Err(Fault::CyclicFunctionIndirection(v)) if v == symbol));
    let other = cx.intern("leaf-cycle-other");
    ok(cx.set_symbol_function(other, symbol));
    assert!(matches!(cx.set_symbol_function(symbol, other), Err(Fault::CyclicFunctionIndirection(v)) if v == symbol));
    assert_eq!(ok(cx.symbol_function(symbol)), alias);
    assert_eq!(ok(cx.set_symbol_function(Value::NIL, Value::NIL)), Value::NIL);
    assert!(matches!(cx.set_symbol_function(Value::NIL, alias), Err(Fault::SettingConstant(Value::NIL))));
    assert_eq!(ok(cx.set_symbol_function(Value::TRUE, alias)), alias);
    assert_eq!(ok(cx.symbol_function(Value::TRUE)), alias);
    assert!(matches!(cx.symbol_name(int(1)), Err(Fault::Wrong("symbolp", _))));
    assert!(matches!(cx.symbol_function(Value::UNBOUND), Err(Fault::Wrong("symbolp", _))));
    assert!(matches!(cx.default_cell_set(Value::NIL, int(1)), Err(Fault::SettingConstant(Value::NIL))));
    let keyword = cx.intern(":leaf");
    assert!(matches!(cx.default_cell_set(keyword, int(1)), Err(Fault::SettingConstant(v)) if v == keyword));
    let symbols = cx.obarray_symbols();
    assert_eq!(symbols.iter().filter(|&&v| v == symbol).count(), 1);
    assert_eq!(symbols.iter().filter(|&&v| v == Value::NIL).count(), 1);
    assert_eq!(symbols.iter().filter(|&&v| v == Value::TRUE).count(), 1);
    assert!(!symbols.contains(&generated));
    assert!(!symbols.contains(&Value::UNBOUND));
    assert_eq!(vm.eval_source_raw("(leaf-new-symbol '(4 5))").unwrap(), int(4));
    // Warm a call site, replace its cell, and prove cache invalidation.
    vm.eval_source_raw("(defun leaf-caller (x) (leaf-new-symbol x))").unwrap();
    assert_eq!(vm.eval_source_raw("(leaf-caller '(8 9))").unwrap(), int(8));
    let cdr = vm.intern("cdr");
    ok(Leaf::new(&mut vm).set_symbol_function(symbol, cdr));
    let result = vm.eval_source_raw("(leaf-caller '(8 9))").unwrap();
    assert_eq!(vm.display(result).unwrap(), "(9)");
}

#[test]
fn leaf_kind_covers_every_current_storage_variant() {
    let mut vm = Vm::new();
    let mut cases = vec![(Value::NIL, Kind::Symbol), (Value::TRUE, Kind::Symbol), (Value::UNBOUND, Kind::Unbound), (int(-1), Kind::Integer)];
    for (source, kind) in [("1.25", Kind::Float), ("\"x\"", Kind::String), ("[1]", Kind::Vector), ("'(x)", Kind::Cons), ("(lambda (x) x)", Kind::Closure), ("#'car", Kind::Symbol), ("(current-buffer)", Kind::Buffer), ("(make-marker)", Kind::Marker), ("(make-overlay 1 1)", Kind::Overlay), ("(make-hash-table)", Kind::HashTable), ("(selected-window)", Kind::Window)] {
        cases.push((vm.eval_source_raw(source).unwrap_or_else(|e| panic!("{source}: {e}")), kind));
    }
    cases.push((Primitive::Car.value(), Kind::Subr));
    cases.push((vm.byte_string(b"\xffraw"), Kind::Bytes));
    vm.cells.push(Value::NIL);
    cases.push((Value::reference(vm.cells.len()-1, 5), Kind::Cell));
    let bytes = bytes::ByteBuffer::empty(bytes::BufferState::default(), PerBuffer::default());
    cases.push((vm.allocate_object(data::Object::ByteBuffer(Box::new(bytes))), Kind::ByteBuffer));
    cases.push((vm.eval_source_raw("(freeze \"x\")").unwrap(), Kind::String));
    cases.push((vm.allocate_object(data::Object::Free), Kind::Invalid));
    cases.push((Value::reference(usize::MAX >> 3, 0), Kind::Invalid));
    let cx = Leaf::new(&mut vm);
    for (value, kind) in cases {
        assert_eq!(cx.kind(value), kind, "{value:?}");
        // The predicates answer exactly as `kind` compared to a constant.
        assert_eq!(cx.is_symbol(value), kind == Kind::Symbol, "is_symbol {value:?}");
        assert_eq!(cx.is_string(value), matches!(kind, Kind::String | Kind::Bytes), "is_string {value:?}");
    }
}

/// `tag_is(k)` is `tag() == k` for every tag, on a value of each kind.
#[test]
fn tag_is_answers_as_tag_compared() {
    let mut vm = Vm::new();
    let mut values = vec![Value::NIL, Value::TRUE, Value::UNBOUND, int(0), int(-1), int(Value::MAX_FIXNUM), int(Value::MIN_FIXNUM)];
    for source in ["'(x)", "'x", "(lambda (x) x)", "\"s\"", "[1]", "1.5"] {
        values.push(vm.eval_source_raw(source).unwrap_or_else(|e| panic!("{source}: {e}")));
    }
    values.push(Primitive::Car.value());
    vm.cells.push(Value::NIL);
    values.push(Value::reference(vm.cells.len() - 1, 5));
    for v in values {
        for k in 0..8 {
            assert_eq!(v.tag_is(k), v.tag() == k, "{v:?} tag {k}");
        }
    }
}

/// Edits through every editor of a unibyte buffer's bytes, with raw bytes
/// whose width in the mirror differs from the ASCII they replace. Multibyte
/// text refuses `subst-char-in-region` such a pair, which moves no overlay.
const BYTE_EDITS: [&str; 14] = [
    "(insert (unibyte-string 200 97))",
    "(progn (goto-char 2) (insert (unibyte-string 255)))",
    "(delete-region 3 5)",
    "(progn (goto-char 1) (insert-before-markers (unibyte-string 128 66)))",
    "(or enable-multibyte-characters (subst-char-in-region 1 (point-max) 66 200))",
    "(or enable-multibyte-characters (subst-char-in-region 1 (point-max) 200 66))",
    "(upcase-region 1 (point-max))",
    "(downcase-region 1 (point-max))",
    "(progn (narrow-to-region 2 4) (goto-char 3) (insert (unibyte-string 250)) (widen))",
    "(progn (goto-char (point-max)) (insert 10 (unibyte-string 129)))",
    "(transpose-regions 1 2 4 5)",
    "(transpose-regions 1 3 5 6 t)",
    "(erase-buffer)",
    "(insert (unibyte-string 255 65))",
];
/// Each overlay's ends in the current buffer, nil for one that evaporated.
const OVERLAY_ENDS: &str =
    "(mapcar #'(lambda (o) (and (overlay-buffer o) (list (overlay-start o) (overlay-end o)))) edit-ovs)";

/// `edit-bytes`, unibyte, and `edit-chars`, of the same characters: in each the
/// four pairs of advance flags over one span, an overlay that evaporates and
/// an empty one.
fn byte_and_character_buffers(vm: &mut Vm) -> Value {
    vm.eval_source(r#"(progn
        (setq edit-chars (get-buffer-create "edit-chars") edit-bytes (get-buffer-create "edit-bytes"))
        (set-buffer edit-bytes)
        (set-buffer-multibyte nil)
        (mapc #'(lambda (buffer)
                  (set-buffer buffer)
                  (insert (unibyte-string 65 195 169 10 66 255 67))
                  (set (make-local-variable 'edit-ovs)
                       (list (make-overlay 2 8) (make-overlay 2 8 nil t) (make-overlay 2 8 nil nil t)
                             (make-overlay 2 8 nil t t) (make-overlay 2 4 nil t) (make-overlay 6 6)))
                  (overlay-put (nth 4 edit-ovs) 'evaporate t))
              (list edit-chars edit-bytes)))"#).unwrap();
    vm.eval_source_raw("edit-bytes").unwrap()
}

/// A unibyte buffer's overlays follow every kind of edit as a multibyte
/// buffer's of the same characters do, whether or not a window has shown the
/// bytes, and its mirror follows too without a rebuild.
#[test]
fn a_unibyte_buffers_mirror_follows_every_edit() {
    for mirrored in [false, true] {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        let buffer = byte_and_character_buffers(&mut vm);
        if mirrored { vm.mirror_shown(buffer).unwrap(); }
        for (i, edit) in BYTE_EDITS.into_iter().enumerate() {
            let [chars, bytes] = ["edit-chars", "edit-bytes"].map(|name| {
                let ends = vm.eval_source(&format!("(progn (set-buffer {name}) {edit} {OVERLAY_ENDS})")).unwrap();
                ends.display().unwrap()
            });
            assert_eq!(bytes, chars, "after {edit}, mirrored: {mirrored}");
            if i == 2 { assert_eq!(bytes, "((2 7) (3 7) (2 9) (3 9) nil (5 5))", "advance flags and evaporation"); }
            let crate::data::Object::ByteBuffer(b) = vm.object(buffer).unwrap() else { panic!("unibyte buffer") };
            assert_eq!(b.shown().is_some(), mirrored, "after {edit}");
            let Some(shown) = b.shown() else { continue };
            let all = crate::coordinates::ByteOffset(0)..crate::coordinates::ByteOffset(shown.len_bytes());
            assert_eq!(shown.internal(all).unwrap().as_ref(), crate::text::octets_to_multibyte(&b.all_bytes()).as_slice(), "after {edit}");
        }
    }
}

/// `buffer-swap-text` takes a unibyte buffer's overlays with its bytes, and a
/// kill detaches them and leaves none behind.
#[test]
fn a_unibyte_buffers_overlays_go_with_its_bytes() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let swapped = vm.eval_source(r#"(progn
        (setq swap-a (get-buffer-create "swap-a") swap-b (get-buffer-create "swap-b"))
        (set-buffer swap-b)
        (insert "λxyz")
        (setq swap-ob (make-overlay 1 3))
        (set-buffer swap-a)
        (set-buffer-multibyte nil)
        (insert (unibyte-string 255 65 66 67))
        (setq swap-oa (make-overlay 2 4))
        (buffer-swap-text swap-b)
        (list (eq (overlay-buffer swap-oa) swap-b) (overlay-start swap-oa) (overlay-end swap-oa)
              (eq (overlay-buffer swap-ob) swap-a) (overlay-start swap-ob) (overlay-end swap-ob)
              (equal (overlays-in 1 5) (list swap-ob))
              (progn (set-buffer swap-b) (equal (overlays-in 1 5) (list swap-oa)))))"#).unwrap();
    assert_eq!(swapped.display().unwrap(), "(t 2 4 t 1 3 t t)");
    let killed = vm.eval_source_raw("swap-b").unwrap();
    let after = vm.eval_source("(progn (set-buffer swap-a) (kill-buffer swap-b)
        (list (overlay-buffer swap-oa) (overlay-start swap-oa) (eq (overlay-buffer swap-ob) swap-a)))").unwrap();
    assert_eq!(after.display().unwrap(), "(nil nil t)");
    let crate::data::Object::ByteBuffer(b) = vm.object(killed).unwrap() else { panic!("unibyte buffer") };
    assert!(b.overlay_values.is_empty() && b.store().overlays().is_empty());
}

/// Conversion either way keeps the overlays' insertion order, puts later ones
/// after them, and tells the windows that the overlays changed.
#[test]
fn conversion_keeps_the_overlays_insertion_order() {
    let mut vm = Vm::new();
    vm.eval_source_raw("(setq io (get-buffer-create \"io\"))
      (set-buffer io) (insert \"abc\")
      (setq io-ovs (list (make-overlay 1 3)))
      (setq io-ovs (cons (make-overlay 1 3) io-ovs))").unwrap();
    let buffer = vm.buffer_cell();
    for flag in ["nil", "t"] {
        let before = vm.overlay_store(buffer).unwrap().overlay_revision;
        vm.eval_source_raw(&format!("(set-buffer-multibyte {flag})")).unwrap();
        assert!(vm.overlay_store(buffer).unwrap().overlay_revision > before, "to {flag}");
        let newest_first = vm.eval_source_raw("(setq io-ovs (cons (make-overlay 1 3) io-ovs))").unwrap();
        let order: Vec<_> = vm.list_prefix(newest_first).map(|o| vm.overlay(o).unwrap().inserted).collect();
        assert!(order.is_sorted_by(|a, b| a > b), "to {flag}: {order:?}");
    }
}

/// Display asks a unibyte buffer's boundaries in the mirror's bytes, where a
/// raw byte is two: a property or overlay after one must not land inside it.
#[test]
fn a_unibyte_buffers_boundaries_are_the_mirrors() {
    use crate::coordinates::ByteOffset;
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source(r#"(progn (set-buffer (get-buffer-create "bounds")) (set-buffer-multibyte nil)
                        (insert (unibyte-string 255 65 66 254 67)) (put-text-property 2 3 'x 1))"#).unwrap();
    let buffer = vm.buffer_cell();
    vm.mirror_shown(buffer).unwrap();
    let end = ByteOffset(7);
    let next = |vm: &Vm, at: usize| -> usize { vm.next_property_boundary(buffer, ByteOffset(at), end).unwrap().0 };
    assert_eq!((next(&vm, 0), next(&vm, 2), next(&vm, 3)), (2, 3, 7));
    vm.eval_source("(make-overlay 5 6)").unwrap();
    assert_eq!((next(&vm, 3), next(&vm, 6)), (6, 7), "from the overlay's start, past the raw byte at 4");
    let mut shown = Vec::new();
    vm.visit_overlays_at(buffer, ByteOffset(6), |_, span| shown.push((span.start.0, span.end.0))).unwrap();
    assert_eq!(shown, [(6, 7)], "display meets an overlay in the mirror's bytes");
}

/// While insert-file-contents decides a coding, the buffer's multibyte
/// representation is held aside and the unibyte one is current: its locals
/// live in the current one alone, so a local the decision kills lets go of
/// its value at the next collection, and the toggle back keeps the rest.
#[test]
fn a_held_representation_keeps_no_copy_of_the_locals() {
    let mut vm = Vm::new();
    vm.eval_source_raw("(setq hb (get-buffer-create \"hb\") hb-weak (make-hash-table :weakness 'value))
      (set-buffer hb)
      (set (make-local-variable 'hb-dropped) (list 'dropped))
      (set (make-local-variable 'hb-kept) 'kept)
      (puthash 1 hb-dropped hb-weak)").unwrap();
    assert!(Leaf::new(&mut vm).fileio_set_multibyte_flag(false).is_ok());
    vm.eval_source_raw("(kill-local-variable 'hb-dropped)").unwrap();
    vm.collect(&mut []);
    assert_eq!(vm.eval_source_raw("(hash-table-count hb-weak)").unwrap(), Value::integer(0).unwrap(), "the killed local's value is free");
    assert!(Leaf::new(&mut vm).fileio_set_multibyte_flag(true).is_ok());
    let after = vm.eval_source_raw("(list enable-multibyte-characters (local-variable-p 'hb-dropped) hb-kept)").unwrap();
    assert_eq!(vm.display(after).unwrap(), "(t nil kept)");
}

/// While the representation is held aside its overlays stay in the held
/// text: they still answer from BEG and can be deleted, and the toggle back
/// brings in one made meanwhile. Leaving the buffer unibyte for good keeps
/// them all.
#[test]
fn a_held_representation_keeps_its_overlays() {
    let mut vm = Vm::new();
    vm.eval_source_raw("(set-buffer (get-buffer-create \"ho\"))
      (setq ho-a (make-overlay 1 1) ho-b (make-overlay 1 1))").unwrap();
    let held = |vm: &mut Vm, source: &str| {
        let value = vm.eval_source_raw(source).unwrap();
        vm.display(value).unwrap()
    };
    assert!(Leaf::new(&mut vm).fileio_set_multibyte_flag(false).is_ok());
    assert_eq!(held(&mut vm, "(setq ho-c (make-overlay 1 1)) (delete-overlay ho-b) (overlay-start ho-a)"), "1");
    assert!(Leaf::new(&mut vm).fileio_set_multibyte_flag(true).is_ok());
    let all = "(list (overlay-start ho-a) (overlay-buffer ho-b) (overlay-start ho-c) (length (overlays-in 1 1)))";
    assert_eq!(held(&mut vm, all), "(1 nil 1 2)");
    assert!(Leaf::new(&mut vm).fileio_commit_unibyte().is_ok());
    assert_eq!(held(&mut vm, all), "(1 nil 1 2)");
}

/// End a coding decision: unibyte for good with COMMIT, else multibyte again.
fn decide(vm: &mut Vm, commit: bool) {
    let mut leaf = Leaf::new(vm);
    let done = if commit { leaf.fileio_commit_unibyte() } else { leaf.fileio_set_multibyte_flag(true) };
    assert!(done.is_ok(), "commit: {commit}");
}

/// An overlay from BEG to END for each of NAMES, its `n`, that grows with an
/// insertion at its end and has a modification hook.
fn name_overlays(vm: &mut Vm, names: std::ops::Range<i64>, end: i64) {
    for n in names {
        vm.eval_source_raw(&format!("(setq named (make-overlay 1 {end} nil nil t))
            (overlay-put named 'n {n}) (overlay-put named 'modification-hooks '(ignore))")).unwrap();
    }
}

/// The `n` of each overlay of the current buffer's first character, as
/// `overlays-at`, `overlays-in` and the character's deletion meet them.
fn overlay_traversals(vm: &mut Vm) -> [Vec<i64>; 3] {
    use crate::coordinates::ByteOffset;
    let n = vm.intern("n");
    let [at, inside] = ["(overlays-at 1)", "(overlays-in 1 2)"].map(|query| {
        let found = vm.eval_source_raw(query).unwrap();
        vm.list_prefix(found).collect::<Vec<_>>()
    });
    let hooks = ok(vm.overlay_change_hooks(vm.buffer_cell(), ByteOffset(0), ByteOffset(1)));
    let hooked = hooks.into_iter().map(|(_, overlay)| overlay).collect();
    [at, inside, hooked].map(|found| {
        found.into_iter().map(|overlay| vm.overlay_get(overlay, n).unwrap().integer_value().unwrap()).collect()
    })
}

/// Overlays of one start are met in an order only their insertion decides:
/// neither a conversion nor a coding decision, which make them anew in
/// another store, may change it.
#[test]
fn equal_starts_keep_their_order_in_a_new_store() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source_raw(r#"(set-buffer (get-buffer-create "converted")) (insert "abc")"#).unwrap();
    name_overlays(&mut vm, 0..12, 4);
    let made = overlay_traversals(&mut vm);
    assert!(made.iter().all(|met| met.len() == 12), "{made:?}");
    for flag in ["nil", "t"] {
        vm.eval_source_raw(&format!("(set-buffer-multibyte {flag})")).unwrap();
        assert_eq!(overlay_traversals(&mut vm), made, "to {flag}");
    }
    for commit in [false, true] {
        vm.eval_source_raw(&format!("(set-buffer (get-buffer-create \"decided-{commit}\"))")).unwrap();
        name_overlays(&mut vm, 0..6, 1);
        assert!(Leaf::new(&mut vm).fileio_set_multibyte_flag(false).is_ok());
        name_overlays(&mut vm, 6..12, 1);
        decide(&mut vm, commit);
        vm.eval_source_raw("(insert \"abc\")").unwrap();
        assert_eq!(overlay_traversals(&mut vm), made, "commit: {commit}");
    }
}

/// An overlay held aside is `equal` to one made meanwhile at the same place,
/// and hashes as it did, so a table still finds it.
#[test]
fn a_held_overlay_equals_an_active_one() {
    for commit in [false, true] {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.eval_source_raw("(set-buffer (get-buffer-create \"he\"))
          (setq he-a (make-overlay 1 1) he-b (make-overlay 1 1) he-table (make-hash-table :test 'equal))
          (puthash he-a 'found he-table)").unwrap();
        let same = |vm: &mut Vm, when: &str| {
            let value = vm.eval_source_raw("(list (equal he-a he-b) (= (sxhash-equal he-a) (sxhash-equal he-b))
                (gethash he-a he-table) (gethash he-b he-table))").unwrap();
            assert_eq!(vm.display(value).unwrap(), "(t t found found)", "{when}, commit: {commit}");
        };
        same(&mut vm, "before");
        assert!(Leaf::new(&mut vm).fileio_set_multibyte_flag(false).is_ok());
        vm.eval_source_raw("(setq he-b (make-overlay 1 1))").unwrap();
        same(&mut vm, "during");
        decide(&mut vm, commit);
        same(&mut vm, "after");
    }
}

/// `delete-all-overlays` takes the overlays held aside too, and a deletion
/// there changes what the windows compare, whichever way the decision goes.
#[test]
fn deletions_of_held_overlays_outlast_the_decision() {
    for commit in [false, true] {
        for deletion in ["(delete-overlay hd-a)", "(delete-all-overlays)"] {
            let mut vm = Vm::new();
            vm.eval_source_raw("(set-buffer (get-buffer-create \"hd\"))
              (setq hd-a (make-overlay 1 1)) (overlay-put hd-a 'face 'bold)").unwrap();
            let buffer = vm.buffer_cell();
            let revision = |vm: &Vm| vm.overlay_store(buffer).unwrap().overlay_revision;
            let before = revision(&vm);
            assert!(Leaf::new(&mut vm).fileio_set_multibyte_flag(false).is_ok());
            assert_eq!(revision(&vm), before, "held aside, none has changed");
            vm.eval_source_raw(deletion).unwrap();
            decide(&mut vm, commit);
            assert!(revision(&vm) > before, "{deletion}, commit: {commit}");
            let left = vm.eval_source_raw("(list (overlay-buffer hd-a) (overlays-in 1 1))").unwrap();
            assert_eq!(vm.display(left).unwrap(), "(nil nil)", "{deletion}, commit: {commit}");
        }
    }
}
