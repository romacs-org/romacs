//! Plain leaf sequence operations, following GNU src/fns.c.
use super::{Fault, Leaf, Out, Value};
use super::fns_equal::for_each_tail_step;
use crate::tails::{TailWalk, tail_poll_due};

defsubr! { name = "memql", gnu = "fns.c:1933", effect = Pure,
fn memql(cx, elt: Value, list: Value) {
    search(cx, elt, list, false)
}}

defsubr! { name = "rassq", gnu = "fns.c:2049", effect = Pure,
fn rassq(cx, key: Value, alist: Value) {
    search(cx, key, alist, true)
}}

// GNU FOR_EACH_TAIL (lisp.h:5839-5904) reports the detecting tail,
// not necessarily the original list. Preserve its delayed tortoise movement.
fn search(cx: &mut Leaf<'_>, key: Value, list: Value, alist: bool) -> Out {
    let mut tail = list;
    let mut walk = TailWalk::new(list);
    while let Some((car, cdr)) = cx.pair(tail) {
        if alist {
            if let Some((_, value)) = cx.pair(car) && cx.eq(key, value) { return Ok(car); }
        } else if cx.eql(key, car) {
            return Ok(tail);
        }
        tail = cdr;
        let steps = walk.checked_step(tail)?;
        if tail_poll_due(steps) { cx.quittable(Leaf::native_poll)?; }
    }
    if tail != Value::NIL { return Err(Fault::Wrong("listp", list)); }
    Ok(Value::NIL)
}

defsubr! { name = "delq", gnu = "fns.c:2081", effect = MutatesArgs,
fn delq(cx, elt: Value, list: Value) {
    delete_eq(cx, elt, list)
}}

defsubr! { name = "ntake", gnu = "fns.c:1712", effect = MutatesArgs,
fn ntake(cx, n: Value, list: Value) {
    truncate(cx, n, list)
}}

// GNU Fnconc: each list but the last must be a cons, walked with
// FOR_EACH_TAIL (a cycle signals); its last cons takes the next argument,
// and a nil argument hands that cons on to the one after.
defsubr! { name = "nconc", gnu = "fns.c:3390", effect = MutatesArgs,
fn nconc(cx; rest lists) {
    nconc_values(cx, lists)
}}

// `nconc' of the elements of a list: Fmapcan's Fnconc over its results,
// which the prelude's `mapcan' collects (lisp/vm/prelude.el).
defsubr! { name = "romacs--nconc-list", gnu = "fns.c:3585", effect = MutatesArgs,
fn nconc_list(cx, lists: Value) {
    let lists = cx.list_elements(lists)?;
    nconc_values(cx, &lists)
}}

/// The key reader also uses this splice. Check each non-final argument
/// just before linking it, so a later error leaves earlier changes intact.
pub(crate) fn nconc_values(cx: &mut Leaf<'_>, lists: &[Value]) -> Out {
    let mut args = lists.iter().copied();
    let Some(head) = args.find(|&arg| arg != Value::NIL) else { return Ok(Value::NIL) };
    let mut current = head;
    for (i, next) in args.enumerate() {
        if i > 0 && i.is_multiple_of(4096) { cx.quittable(Leaf::native_poll)?; }
        let end = last_cons(cx, current)?;
        cx.setcdr(end, next)?;
        current = if next == Value::NIL { end } else { next };
    }
    Ok(head)
}

/// A dotted tail is replaced by the splice. Only a bare atom is invalid.
fn last_cons(cx: &mut Leaf<'_>, list: Value) -> Out {
    let mut walk = TailWalk::new(list);
    let mut tail = list;
    let mut end = Value::NIL;
    while let Some((_, cdr)) = cx.pair(tail) {
        end = tail;
        tail = cdr;
        let steps = walk.checked_step(tail)?;
        if tail_poll_due(steps) { cx.quittable(Leaf::native_poll)?; }
    }
    if end == Value::NIL { return Err(Fault::Wrong("consp", list)); }
    Ok(end)
}

fn delete_eq(cx: &mut Leaf<'_>, elt: Value, mut list: Value) -> Out {
    let mut tail = list;
    let mut previous = Value::NIL;
    let mut tortoise = list;
    let mut steps = 0;
    while let Some((car, cdr)) = cx.pair(tail) {
        if cx.eq(elt, car) {
            if previous == Value::NIL { list = cdr; }
            else { cx.setcdr(previous, cdr)?; }
        } else { previous = tail; }
        (tail, tortoise, steps) = for_each_tail_step(cx, tail, tortoise, steps)?;
        if tail_poll_due(steps) {
            // FOR_EACH_TAIL's maybe_quit: what was deleted stays deleted.
            cx.quittable(Leaf::native_poll)?;
        }
    }
    if tail != Value::NIL { return Err(Fault::Wrong("listp", list)); }
    Ok(list)
}

fn truncate(cx: &mut Leaf<'_>, n: Value, list: Value) -> Out {
    let n = n.integer_value().ok_or_else(|| Fault::Wrong("integerp", n))?;
    if n <= 0 { return Ok(Value::NIL); }
    if list != Value::NIL && cx.pair(list).is_none() {
        return Err(Fault::Wrong("listp", list));
    }
    // O(1)-space Brent cycle reduction: reduce remaining steps modulo the cycle
    // period without mutating until the final cons is reached, so a mid-walk
    // quit leaves LIST untouched and structurally valid.
    let mut remaining = (n - 1).cast_unsigned();
    let (mut tail, mut anchor, mut power, mut period, mut steps) = (list, list, 1u64, 0u64, 0i64);
    while remaining > 0 {
        let Some((_, cdr)) = cx.pair(tail) else { break };
        tail = cdr;
        remaining -= 1;
        period += 1;
        if tail == anchor {
            remaining %= period;
        } else if period == power {
            (anchor, power, period) = (tail, power.saturating_mul(2), 0);
        }
        steps += 1;
        if tail_poll_due(steps) { cx.quittable(Leaf::native_poll)?; }
    }
    if cx.pair(tail).is_some() { cx.setcdr(tail, Value::NIL)?; }
    else if tail != Value::NIL { return Err(Fault::Wrong("listp", list)); }
    Ok(list)
}

#[cfg(test)]
mod tests {
    use crate::Vm;

    #[test]
    fn nconc_splices_preserve_identity_and_earlier_writes() {
        let mut vm = Vm::new();
        for (form, expected) in [
            ("(let* ((head (cons 'a 'old)) (next (list 'b))
                     (joined (nconc nil head nil nil next 'end)))
                (list (eq head joined) (eq (cdr head) next) joined))",
             "(t t (a b . end))"),
            ("(let ((head (list 'a)))
                (condition-case data (nconc head 7 (list 'b))
                  (wrong-type-argument (list data head))))",
             "((wrong-type-argument consp 7) (a . 7))"),
            ("(let ((head (list 'a)))
                (condition-case data (nconc head head 'end)
                  (circular-list (eq (car (cdr data)) head))))",
             "t"),
        ] {
            assert_eq!(vm.eval_source(form).unwrap().display().unwrap(), expected, "{form}");
        }
    }

    #[test]
    fn ntake_handles_cycles_and_large_counts_without_hashmap() {
        let mut vm = Vm::new();
        for (form, expected) in [
            ("(ntake 0 'not-a-list)", "nil"),
            ("(ntake -5 '(a b))", "nil"),
            ("(ntake 2 '(a b c d))", "(a b)"),
            ("(ntake 2 '(a b . c))", "(a b)"),
            ("(condition-case e (ntake 5 '(a b . c)) (wrong-type-argument (car (cdr e))))", "listp"),
            // 2-cons cycle with most-positive-fixnum (odd -> remaining = even -> lands on cons 0).
            ("(let ((c (list 'a 'b))) (setcdr (cdr c) c) (ntake most-positive-fixnum c))", "(a)"),
            // 3-cons cycle with n=5 -> remaining=4 -> 4 % 3 = 1 -> lands on cons 1 -> (a b).
            ("(let ((c (list 'a 'b 'c))) (setcdr (cdr (cdr c)) c) (ntake 5 c))", "(a b)"),
            // Lasso: prefix 2, cycle 3, n=100 -> remaining=99 -> 2 + 97%3 = 3 -> lands on c1 -> (p0 p1 c0 c1).
            ("(let ((c (list 'p0 'p1 'c0 'c1 'c2))) (setcdr (nthcdr 4 c) (nthcdr 2 c)) (ntake 100 c))", "(p0 p1 c0 c1)"),
            // 1-cons self-loop with most-positive-fixnum.
            ("(let ((c (list 'only))) (setcdr c c) (ntake most-positive-fixnum c))", "(only)"),
        ] {
            assert_eq!(vm.eval_source(form).unwrap().display().unwrap(), expected, "{form}");
        }
    }

    #[test]
    fn fns_seq_primitives_quit_and_preserve_structure() {
        use crate::{Value, prim::{Body, Fault, Leaf, generated}, quit::QuitSignal};
        use std::sync::Arc;
        let mut vm = Vm::new();
        let signal = Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let quit = vm.intern("quit");
        let missing = vm.intern("missing");
        let list = vm.eval_source_raw("(make-list 10000 'a)").unwrap();
        let alist = vm.eval_source_raw("(make-list 10000 '(1 . a))").unwrap();
        let tail = vm.eval_source_raw("(list 'end)").unwrap();

        for (name, args) in [
            ("memql", vec![missing, list]),
            ("rassq", vec![missing, alist]),
            ("nconc", vec![list, tail]),
            ("ntake", vec![Value::expect_fixnum(10000), list]),
        ] {
            let Body::Leaf(f) = generated(vm.eval_source_raw(&format!("(symbol-function '{name})")).unwrap()).unwrap().body else { panic!("{name}") };
            assert!(signal.interrupt());
            let res = f(&mut Leaf::new(&mut vm), &args);
            assert!(matches!(res, Err(Fault::Signal(c, _)) if c == quit), "{name}");
            assert!(!signal.due(), "{name}");
        }
        // Neither nconc nor ntake corrupted LIST when quit fired mid-walk.
        assert!(matches!(vm.gnu_tails(list), crate::tails::TailEnd::Proper(10000)));
    }
}
