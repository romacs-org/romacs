//! GNU `maphash` resumes at the next slot after each Lisp callback.
use super::{Leaf, Next, Step, Value};

// Fmaphash over DOHASH_SAFE: FUNCTION on each used slot's key and value,
// the next slot read once the call returns.
defsubr! { name = "maphash", gnu = "fns.c:5960", effect = Global,
fn maphash(cx, function: Value, table: Value) -> Next {
    maphash_from(cx, function, table, 0)
}}

fn maphash_from(cx: &mut Leaf<'_>, function: Value, table: Value, from: usize) -> Next {
    let Some((slot, key, value)) = cx.hash_slot_from(table, from)? else { return Ok(Step::Done(Value::NIL)) };
    let args = cx.step_vec(&[key, value]);
    let saved = cx.step_vec(&[function, table, Value::expect_fixnum(slot + 1)]);
    Ok(Step::Call { f: function, args, then: maphash_called, saved })
}

fn maphash_called(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    let &[function, table, next] = saved else { unreachable!("maphash saves three registers") };
    maphash_from(cx, function, table, next.saved_index())
}

#[cfg(test)]
#[test]
fn maphash_reuses_both_request_vectors_on_resume() {
    let mut vm = crate::Vm::new();
    let table = vm.eval_source_raw("(let ((h (make-hash-table))) (puthash 1 2 h) (puthash 3 4 h) h)").unwrap();
    let mut cx = Leaf::new(&mut vm);
    let Ok(Step::Call { mut args, saved, then, .. }) = maphash_from(&mut cx, Value::NIL, table, 0) else {
        panic!("expected the first callback");
    };
    let registers = saved.clone();
    args.reserve(1); // Either buffer can hold the three saved registers.
    let buffers = [args.as_ptr(), saved.as_ptr()];
    cx.give_step_vec(saved);
    cx.give_step_vec(args);
    let Ok(Step::Call { args, saved, .. }) = then(&mut cx, Value::NIL, &registers) else {
        panic!("expected the second callback");
    };
    assert_eq!(args, [Value::expect_fixnum(3), Value::expect_fixnum(4)]);
    assert!(buffers.contains(&args.as_ptr()));
    assert!(buffers.contains(&saved.as_ptr()));
}
