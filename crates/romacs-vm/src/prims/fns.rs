//! List primitives from GNU `fns.c` / `data.c`, declared with `defsubr!`.
//! Adding a primitive here touches NO shared file: build.rs discovers it.
use super::{Fault, Leaf, Out, Value};
use crate::numbers::bignum_ops::IntRef;
use crate::tails::TailWalk;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum NthcdrMode {
    /// `nthcdr`: signal `listp` on a too-short dotted list and land on the
    /// exact cons modulo the cycle length.
    Exact,
    /// `length<`/`length=`/`length>`: treat a dotted tail as nil and stop as
    /// soon as a cycle is detected (cyclic lists have infinite length).
    LengthProbe,
}

/// Decode an integer into `i64`, mapping negative bignums to `i64::MIN` and
/// positive bignums to `i64::MAX`. Every fixnum and sequence length lies
/// strictly inside `(i64::MIN, i64::MAX)`.
pub(crate) fn integer_i64_clamped(cx: &Leaf<'_>, value: Value) -> std::result::Result<i64, Fault> {
    if let Some(n) = value.integer_value() {
        return Ok(n);
    }
    match cx.int_ref(value) {
        Some(IntRef::Big(big)) if big.sign() == num_bigint::Sign::Minus => Ok(i64::MIN),
        Some(IntRef::Big(_)) => Ok(i64::MAX),
        _ => Err(Fault::Wrong("integerp", value)),
    }
}

fn end_tail(tail: Value, list: Value, mode: NthcdrMode) -> Out {
    if tail == Value::NIL || mode == NthcdrMode::LengthProbe {
        Ok(Value::NIL)
    } else {
        Err(Fault::Wrong("listp", list))
    }
}

fn walk_small_nthcdr(cx: &Leaf<'_>, count: i64, list: Value, mode: NthcdrMode) -> Out {
    let mut tail = list;
    for _ in 0..count.max(0) {
        let Some((_, cdr)) = cx.pair(tail) else {
            return end_tail(tail, list, mode);
        };
        tail = cdr;
    }
    Ok(tail)
}

/// GNU `internal_nthcdr`: take `cdr` COUNT times on LIST (`i64::MAX` stands
/// for a positive bignum N, `<= 0` returns LIST unchanged). Long walks detect
/// cycles and poll `native_poll`.
pub(crate) fn internal_nthcdr(cx: &mut Leaf<'_>, count: i64, n: Value, list: Value, mode: NthcdrMode) -> Out {
    if count <= 127 {
        return walk_small_nthcdr(cx, count, list, mode);
    }
    let target = (count < i64::MAX).then_some(count.cast_unsigned());
    let (mut tail, mut tortoise, mut power, mut period, mut steps) = (list, list, 1u64, 0u64, 0u64);
    let mut poll = crate::quit::Steps::default();
    loop {
        let Some((_, cdr)) = cx.pair(tail) else {
            return end_tail(tail, list, mode);
        };
        tail = cdr;
        steps += 1;
        if target == Some(steps) { return Ok(tail); }
        period += 1;
        if tail == tortoise { break; }
        if period == power {
            (tortoise, power, period) = (tail, power.saturating_mul(2), 0);
        }
        if poll.tick() { cx.quittable(Leaf::native_poll)?; }
    }
    if mode == NthcdrMode::LengthProbe { return Ok(tail); }
    let rem = if let Some(fix) = n.integer_value() {
        (fix.cast_unsigned() - steps) % period
    } else if let Some(big) = cx.bigint_value(n) {
        big_cycle_remainder(&big, steps, period)
    } else {
        return Err(Fault::Wrong("integerp", n));
    };
    for _ in 0..rem {
        let Some((_, cdr)) = cx.pair(tail) else { break; };
        tail = cdr;
        if poll.tick() { cx.quittable(Leaf::native_poll)?; }
    }
    Ok(tail)
}

/// GNU `FOR_EACH_TAIL_SAFE` (lisp.h:5845-5905), reproduced exactly, because
/// Lisp observes its counts (`safe-length` on a cycle): the conses of LIST
/// counted, each read once, and the tail that ends it, None after a cycle.
fn walk_tails(cx: &Leaf<'_>, list: Value) -> (i64, Option<Value>) {
    // `Leaf::pair` reads a cons of the VM's own table in place, so the walk
    // costs a load and a compare a cons where it once read each cons twice.
    let mut walk = TailWalk::new(list);
    let (mut tail, mut count) = (list, 0);
    while let Some((_, cdr)) = cx.pair(tail) {
        tail = cdr;
        count += 1;
        if walk.cycle(tail) {
            return (count, None);
        }
    }
    (count, Some(tail))
}

defsubr! { name = "nthcdr", gnu = "fns.c:1749", effect = Pure,
fn nthcdr(cx, n: Value, list: Value) {
    let count = integer_i64_clamped(cx, n)?;
    internal_nthcdr(cx, count, n, list, NthcdrMode::Exact)
}}

defsubr! { name = "proper-list-p", gnu = "fns.c:244", effect = Pure,
fn proper_list_p(cx, object: Value) -> Value {
    // A cycle, or a tail that is not nil, is no proper list; its length
    // is the conses walked.
    let (len, end) = walk_tails(cx, object);
    match end {
        Some(end) if end == Value::NIL => Value::expect_fixnum(len),
        _ => Value::NIL,
    }
}}

defsubr! { name = "safe-length", gnu = "fns.c:162", effect = Pure,
fn safe_length(cx, list: Value) -> Value {
    // A circular list counts the conses walked before the cycle showed.
    let (len, _end) = walk_tails(cx, list);
    Value::expect_fixnum(len)
}}

defsubr! { name = "cdr-safe", gnu = "data.c:688", effect = Pure,
fn cdr_safe(cx, object: Value) -> Value {
    cx.pair(object).map_or(Value::NIL, |(_, cdr)| cdr)
}}

defsubr! { name = "take", gnu = "fns.c:1671", effect = Pure,
fn take(cx, n: Value, list: Value) {
    // GNU's check order is conditional: N <= 0 returns before LIST is checked.
    let mut m = match n.integer_value() {
        Some(m) if m <= 0 => return Ok(Value::NIL),
        Some(m) => m,
        None => return Err(Fault::Wrong("integerp", n)),
    };
    if list != Value::NIL && cx.pair(list).is_none() {
        return Err(Fault::Wrong("listp", list));
    }
    let mut items = Vec::new();
    let (mut tail, mut steps) = (list, 0i64);
    while m > 0 {
        let Some((car, cdr)) = cx.pair(tail) else { break };
        if items.len() == items.capacity() {
            let grow = items.len().max(16).min(usize::try_from(m).unwrap_or(usize::MAX));
            items.try_reserve(grow).map_err(|_| Fault::Error("memory exhausted".into()))?;
        }
        items.push(car);
        tail = cdr;
        m -= 1;
        steps += 1;
        if crate::tails::tail_poll_due(steps) {
            cx.quittable(Leaf::native_poll)?;
        }
    }
    if m > 0 && tail != Value::NIL {
        return Err(Fault::Wrong("listp", tail));
    }
    let mut acc = Value::NIL;
    for (i, &car) in items.iter().rev().enumerate() {
        if i > 0 && i.is_multiple_of(4096) {
            cx.quittable(Leaf::native_poll)?;
        }
        acc = cx.cons(car, acc);
    }
    Ok(acc)
}}

fn big_cycle_remainder(big: &num_bigint::BigInt, steps: u64, period: u64) -> u64 {
    let reduced = (big - num_bigint::BigInt::from(steps)) % num_bigint::BigInt::from(period);
    u64::try_from(reduced).expect("a positive bignum exceeds any walked length")
}

/// The steps from LIST, along NEXT, that land where BIG steps would.
pub(crate) fn big_nth_count(big: &num_bigint::BigInt, list: Value, next: impl Fn(Value) -> Option<Value>) -> u64 {
    use num_bigint::Sign;
    if big.sign() == Sign::Minus {
        return 0;
    }
    let (mut tail, mut anchor, mut steps, mut period, mut power) = (list, list, 0u64, 0u64, 1u64);
    while let Some(cdr) = next(tail) {
        tail = cdr;
        steps += 1;
        period += 1;
        if tail == anchor {
            return steps + big_cycle_remainder(big, steps, period);
        }
        if period == power {
            (anchor, period, power) = (tail, 0, power * 2);
        }
    }
    i64::MAX as u64
}

#[cfg(test)]
mod tests {
    use crate::{Value, Vm, prim::{Body, Fault, Leaf, generated}, quit::QuitSignal};
    use std::sync::Arc;

    #[test]
    fn take_handles_finite_cycles_and_quits_on_huge_cyclic_take() {
        let mut vm = Vm::new();
        assert_eq!(
            vm.eval_source("(let ((c (list 'a 'b))) (setcdr (cdr c) c) (take 5 c))").unwrap().display().unwrap(),
            "(a b a b a)"
        );
        // Even when N exceeds the small fresh-VM cons count, finite cyclic take succeeds.
        assert_eq!(
            vm.eval_source("(let ((c (list 'a 'b))) (setcdr (cdr c) c) (length (take 100 c)))").unwrap().display().unwrap(),
            "100"
        );
        let signal = Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let quit = vm.intern("quit");
        let cyc = vm.eval_source_raw("(let ((c (list 'a 'b))) (setcdr (cdr c) c) c)").unwrap();
        let max_fix = vm.eval_source_raw("most-positive-fixnum").unwrap();
        let Body::Leaf(take_f) = generated(vm.eval_source_raw("(symbol-function 'take)").unwrap()).unwrap().body else { panic!("take") };
        assert!(signal.interrupt());
        let res = take_f(&mut Leaf::new(&mut vm), &[max_fix, cyc]);
        assert!(matches!(res, Err(Fault::Signal(c, _)) if c == quit));
        assert!(!signal.due());

        let long = vm.eval_source_raw("(make-list 10000 'x)").unwrap();
        assert!(signal.interrupt());
        let res = take_f(&mut Leaf::new(&mut vm), &[Value::expect_fixnum(10000), long]);
        assert!(matches!(res, Err(Fault::Signal(c, _)) if c == quit));
    }
}
