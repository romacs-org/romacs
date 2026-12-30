//! `equal`-based alist and sequence primitives, following GNU src/fns.c
//! `Fassoc` and `Fdelete`, and data.c `Fnlistp`.
use super::{Fault, Leaf, Next, Out, Step, Value};
pub(super) use crate::tails::next_tail;
use crate::tails::tail_poll_due;

defsubr! { name = "assoc", gnu = "fns.c:2006", effect = Calls,
fn assoc(cx, key: Value, alist: Value; optional testfn: Value) -> Next {
    assoc_scan(cx, key, alist, testfn, alist, alist, 0)
}}

defsubr! { name = "delete", gnu = "fns.c:2137", effect = MutatesArgs,
fn delete(cx, elt: Value, seq: Value) {
    delete_equal(cx, elt, seq)
}}

defsubr! { name = "nlistp", gnu = "data.c:342", effect = Pure,
fn nlistp(cx, object: Value) -> Value {
    Value::from_bool(object != Value::NIL && cx.pair(object).is_none())
}}

// Tier (PRIMITIVE-DOCTRINE section 3, candidate C5): a nil TESTFN compares with
// `eq' then `equal' (both C in GNU) and the whole walk stays a Rust leaf. A
// non-nil TESTFN is a Lisp call per element, which a Rust loop must never make,
// so that walk is a T2 state machine: each candidate is one `Step::Call' of
// `(funcall TESTFN (car ELT) KEY)', GNU's argument order, and every Value the
// walk needs afterwards (KEY, ALIST, TESTFN, the tail, GNU's FOR_EACH_TAIL
// tortoise, the candidate element and the step count) waits in the
// continuation's traced registers, so a collection inside TESTFN forwards them.
// C5's further fast path for the symbols `eq'/`equal' is NOT taken: GNU calls
// them through `calln', so a redefined or advised `eq' would be bypassed.
//
// GNU's `eq_comparable_value (key) && NILP (testfn)' shortcut to `Fassq' is
// not separate here: for such a KEY, `equal' agrees with `eq' and cannot
// signal, so the one loop below gives the same element and the same errors.
fn assoc_scan(cx: &mut Leaf<'_>, key: Value, alist: Value, testfn: Value,
              mut tail: Value, mut tortoise: Value, mut steps: i64) -> Next {
    while let Some((element, _)) = cx.pair(tail) {
        if let Some((candidate, _)) = cx.pair(element) {
            if testfn != Value::NIL {
                let steps = Value::expect_fixnum(steps);
                return Ok(Step::Call {
                    f: testfn,
                    args: vec![candidate, key],
                    then: assoc_tested,
                    saved: vec![key, alist, testfn, tail, tortoise, element, steps],
                });
            }
            if candidate == key || equal(cx, candidate, key)? {
                return Ok(Step::Done(element));
            }
        }
        (tail, tortoise, steps) = for_each_tail_step(cx, tail, tortoise, steps)?;
        if tail_poll_due(steps) { cx.quittable(Leaf::native_poll)?; }
    }
    // CHECK_LIST_END (tail, alist): GNU names the whole list.
    if tail != Value::NIL { return Err(Fault::Wrong("listp", alist)); }
    Ok(Step::Done(Value::NIL))
}

// Like GNU, the element returned is the one read before the call, and the walk
// continues from the tail's cdr as it is AFTER the call (TESTFN may mutate).
fn assoc_tested(cx: &mut Leaf<'_>, matched: Value, saved: &[Value]) -> Next {
    let &[key, alist, testfn, tail, tortoise, element, steps] = saved else {
        unreachable!("assoc saves seven registers")
    };
    if matched != Value::NIL {
        return Ok(Step::Done(element));
    }
    let steps = steps.integer_value().expect("saved FOR_EACH_TAIL count");
    let (tail, tortoise, steps) = for_each_tail_step(cx, tail, tortoise, steps)?;
    assoc_scan(cx, key, alist, testfn, tail, tortoise, steps)
}

/// Read the cdr after the loop body, which may have changed it.
pub(super) fn for_each_tail_step(cx: &Leaf<'_>, tail: Value, tortoise: Value, steps: i64)
    -> std::result::Result<(Value, Value, i64), Fault> {
    let tail = cx.pair(tail).expect("FOR_EACH_TAIL steps a cons").1;
    next_tail(tail, tortoise, steps).ok_or_else(|| Fault::Circular(tail))
}

pub(super) fn equal(cx: &Leaf<'_>, a: Value, b: Value) -> std::result::Result<bool, Fault> {
    cx.equal(a, b).map_err(|e| match e {
        crate::hash::HashFault::Wrong(p, v) => Fault::Wrong(p, v),
        crate::hash::HashFault::Error(m, _) => Fault::Error(m.into()),
        _ => Fault::Error("equal failed".into()),
    })
}

// GNU Fdelete, branch for branch: nil, list (destructive, `equal' ELT first),
// vector and string (never destructive: the same object when nothing matched,
// else a new one), anything else `(wrong-type-argument sequencep SEQ)'. The new
// vector/string is a Leaf allocation, which never collects, and no Value is
// held across a wait point, so nothing here can be moved under us.
pub(super) fn delete_equal(cx: &mut Leaf<'_>, elt: Value, seq: Value) -> Out {
    if seq == Value::NIL {
        return Ok(seq);
    }
    if cx.pair(seq).is_some() {
        return delete_from_list(cx, elt, seq);
    }
    if let Ok(items) = cx.vector_values(seq) {
        let mut kept = Vec::with_capacity(items.len());
        for (i, &item) in items.iter().enumerate() {
            if i > 0 && i.is_multiple_of(4096) { cx.quittable(Leaf::native_poll)?; }
            // GNU compares (equal (aref SEQ i) ELT) here, ELT second.
            if !equal(cx, item, elt)? { kept.push(item); }
        }
        return Ok(if kept.len() == items.len() { seq } else { cx.vector(&kept) });
    }
    if cx.string_view(seq).is_ok() {
        return delete_from_string(cx, elt, seq);
    }
    Err(Fault::Wrong("sequencep", seq))
}

fn delete_string_scan(cx: &Leaf<'_>, seq: Value, target: i64, stop: &crate::quit::NativeStop) -> Option<(bool, Vec<u8>, bool)> {
    let string = cx.string_view(seq).ok()?;
    let (bytes, multibyte) = (string.bytes(), string.is_multibyte());
    let mut kept = Vec::with_capacity(bytes.len());
    let (mut at, mut removed, mut steps) = (0, false, crate::quit::Steps::default());
    while at < bytes.len() {
        if steps.tick() && stop.due() { return None; }
        // STRING_CHAR on multibyte storage, the raw byte on unibyte.
        let (c, width) = if multibyte {
            crate::lstring::string_char(&bytes[at..])
        } else {
            (u32::from(bytes[at]), 1)
        };
        if i64::from(c) == target { removed = true; } else { kept.extend_from_slice(&bytes[at..at + width]); }
        at += width;
    }
    Some((removed, kept, multibyte))
}

fn delete_from_string(cx: &mut Leaf<'_>, elt: Value, seq: Value) -> Out {
    // !CHARACTERP (elt): nothing can match, SEQ itself is returned.
    let Some(target) = elt.integer_value()
        .filter(|c| (0..=i64::from(crate::lstring::MAX_CHAR)).contains(c)) else {
        return Ok(seq);
    };
    let (removed, kept, multibyte) = cx.quittable(|cx| {
        let mut stop = cx.native_stop();
        loop {
            if let Some(built) = delete_string_scan(cx, seq, target, &stop) {
                return Ok(built);
            }
            cx.native_poll()?;
            stop = crate::quit::NativeStop::never();
        }
    })?;
    Ok(if removed { cx.make_string(kept, multibyte) } else { seq })
}

fn delete_from_list(cx: &mut Leaf<'_>, elt: Value, mut seq: Value) -> Out {
    let (mut tail, mut previous, mut tortoise, mut steps) = (seq, Value::NIL, seq, 0);
    while let Some((car, cdr)) = cx.pair(tail) {
        if equal(cx, elt, car)? {
            if previous == Value::NIL { seq = cdr; } else { cx.setcdr(previous, cdr)?; }
        } else {
            previous = tail;
        }
        (tail, tortoise, steps) = for_each_tail_step(cx, tail, tortoise, steps)?;
        if tail_poll_due(steps) {
            // FOR_EACH_TAIL's maybe_quit: what was deleted stays deleted.
            cx.quittable(Leaf::native_poll)?;
        }
    }
    // CHECK_LIST_END (tail, seq): SEQ as already shortened by the walk.
    if tail != Value::NIL { return Err(Fault::Wrong("listp", seq)); }
    Ok(seq)
}

fn equal_props_fault(e: crate::hash::HashFault) -> Fault {
    match e {
        crate::hash::HashFault::Wrong(p, v) => Fault::Wrong(p, v),
        crate::hash::HashFault::Error(m, _) => Fault::Error(m.into()),
        crate::hash::HashFault::Internal(m) => Fault::Error(m),
        _ => Fault::Error("equal-including-properties failed".into()),
    }
}

defsubr! { name = "equal-including-properties", gnu = "fns.c:2822", effect = Reads,
fn equal_including_properties(cx, o1: Value, o2: Value) {
    cx.quittable(|cx| {
        let mut polled = true;
        loop {
            let result = if polled {
                cx.vm_mut().equal_including_properties_polled(o1, o2)
            } else {
                cx.equal_including_properties(o1, o2)
            };
            match result {
                Ok(same) => return Ok(Value::from_bool(same)),
                Err(crate::hash::HashFault::Stopped) => {
                    cx.native_poll()?;
                    polled = false;
                }
                Err(e) => return Err(equal_props_fault(e)),
            }
        }
    })
}}

#[test]
fn assoc_counts_the_cdr_left_by_a_collecting_predicate() -> crate::Result<()> {
    let mut vm = crate::Vm::new();
    vm.set_gc_moving(true);
    // The first predicate installs the ring at step 4096. Its three
    // entries are visited once each before the walk detects the cycle.
    let form = "(let* ((ring (list '(a) '(b) '(c)))
                       (pivot (list '(start)))
                       (head (nconc (make-list 4095 nil) pivot))
                       (calls 0))
                  (setcdr (cdr (cdr ring)) ring)
                  (condition-case err
                      (assoc 'missing head
                        (lambda (key _)
                          (setq calls (1+ calls))
                          (if (eq key 'start) (setcdr pivot ring))
                          (garbage-collect)
                          (> calls 4)))
                    (circular-list (list calls (eq (car (cdr err)) ring)))))";
    assert_eq!(vm.eval_source(form)?.display()?, "(4 t)");
    assert!(vm.heap_stats().collections > 0);
    Ok(())
}

#[cfg(test)]
mod quit_tests {
    use crate::{Vm, prim::{Body, Fault, Leaf, generated}, quit::QuitSignal};
    use std::sync::Arc;

    #[test]
    fn assoc_and_delete_poll_quit_and_keep_list_valid() {
        let mut vm = Vm::new();
        let signal = Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let quit = vm.intern("quit");
        let missing = vm.intern("missing");
        let alist = vm.eval_source_raw("(make-list 10000 '(a . 1))").unwrap();
        let list = vm.eval_source_raw("(make-list 10000 'a)").unwrap();
        let vec = vm.eval_source_raw("(make-vector 10000 'a)").unwrap();
        let text = vm.eval_source_raw("(make-string 10000 ?a)").unwrap();
        let ch = crate::Value::expect_fixnum(i64::from(b'z'));

        let Body::Call(assoc_f) = generated(vm.eval_source_raw("(symbol-function 'assoc)").unwrap()).unwrap().body else { panic!("assoc") };
        assert!(signal.interrupt());
        let res = assoc_f(&mut Leaf::new(&mut vm), &[missing, alist]);
        assert!(matches!(res, Err(Fault::Signal(c, _)) if c == quit));
        assert!(!signal.due());

        let Body::Leaf(del_f) = generated(vm.eval_source_raw("(symbol-function 'delete)").unwrap()).unwrap().body else { panic!("delete") };
        for (elt, seq) in [(missing, list), (missing, vec), (ch, text)] {
            assert!(signal.interrupt());
            let res = del_f(&mut Leaf::new(&mut vm), &[elt, seq]);
            assert!(matches!(res, Err(Fault::Signal(c, _)) if c == quit));
            assert!(!signal.due());
        }
        // Destructive delete mid-walk still leaves a valid proper list.
        let half = vm.eval_source_raw("(let ((l (make-list 10000 'a))) (setcar l 'keep) l)").unwrap();
        let target = vm.intern("a");
        assert!(signal.interrupt());
        let res = del_f(&mut Leaf::new(&mut vm), &[target, half]);
        assert!(matches!(res, Err(Fault::Signal(c, _)) if c == quit));
        assert!(matches!(vm.gnu_tails(half), crate::tails::TailEnd::Proper(n) if n > 0 && n < 10000));
    }
}
