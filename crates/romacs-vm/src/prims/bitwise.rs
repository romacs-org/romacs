//! GNU data.c arithmetic driver (3199) and bitwise DEFUNs (3494ff).
use crate::Value;
use crate::numbers::bignum_ops::IntRef;
use crate::prim::{Fault, Leaf};
use num_bigint::{BigInt, Sign};

fn integer_marker<'a>(cx: &'a Leaf<'_>, value: Value, first: bool) -> Result<IntRef<'a>, Fault> {
    if let Some(n) = cx.int_ref(value) {
        return Ok(n);
    }
    if let Some(position) = cx.coerce_marker(value)? {
        return Ok(IntRef::Fix(position));
    }
    let predicate = if first || cx.is_float(value) {
        "integer-or-marker-p"
    } else {
        "number-or-marker-p"
    };
    Err(Fault::Wrong(predicate, value))
}

// Shared by the leaf and the version-checked direct call. Both operands
// carry the same tag. XOR clears it, AND and OR preserve it.
#[inline]
pub(crate) fn fixnum_logand(a: Value, b: Value) -> Option<Value> {
    (a.tag_is(1) && b.tag_is(1)).then_some(Value(a.0 & b.0))
}

#[inline]
pub(crate) fn fixnum_logior(a: Value, b: Value) -> Option<Value> {
    (a.tag_is(1) && b.tag_is(1)).then_some(Value(a.0 | b.0))
}

#[inline]
pub(crate) fn fixnum_logxor(a: Value, b: Value) -> Option<Value> {
    (a.tag_is(1) && b.tag_is(1)).then_some(Value((a.0 ^ b.0) | 1))
}

/// ARGS folded by OP from IDENTITY when every one is a fixnum, as GNU's
/// `arith_driver` folds them in machine words before it reaches for a bignum.
/// The bitwise operations of two fixnums are fixnums.
#[expect(
    clippy::inline_always,
    reason = "specializes hot fixnum bitwise folds per closure"
)]
#[inline(always)]
fn fold_fixnums<F: Fn(i64, i64) -> i64>(args: &[Value], identity: i64, op: F) -> Option<Value> {
    let mut result = identity;
    for value in args {
        result = op(result, value.integer_value()?);
    }
    Value::fixnum(result)
}

defsubr! { name = "logior", gnu = "data.c:3506", effect = Reads,
    fn logior(cx; rest args) {
        if let [a, b] = *args && let Some(v) = fixnum_logior(a, b) { return Ok(v); }
        if let Some(value) = fold_fixnums(args, 0, |a, b| a | b) { return Ok(value); }
        if args.len() == 1 && cx.int_ref(args[0]).is_some() { return Ok(args[0]); }
        let mut result = BigInt::from(0);
        for (i, value) in args.iter().copied().enumerate() {
            match integer_marker(cx, value, i == 0)? {
                IntRef::Fix(n) => result |= BigInt::from(n),
                IntRef::Big(n) => result |= n.to_bigint(),
            }
        }
        Ok(cx.bigint(result))
    }
}

defsubr! { name = "logand", gnu = "data.c:3494", effect = Reads,
    fn logand(cx; rest args) {
        if let [a, b] = *args && let Some(v) = fixnum_logand(a, b) { return Ok(v); }
        if let Some(value) = fold_fixnums(args, -1, |a, b| a & b) { return Ok(value); }
        if args.len() == 1 && cx.int_ref(args[0]).is_some() { return Ok(args[0]); }
        let mut result = BigInt::from(-1);
        for (i, value) in args.iter().copied().enumerate() {
            match integer_marker(cx, value, i == 0)? {
                IntRef::Fix(n) => result &= BigInt::from(n),
                IntRef::Big(n) => result &= n.to_bigint(),
            }
        }
        Ok(cx.bigint(result))
    }
}

defsubr! { name = "logxor", gnu = "data.c:3518", effect = Reads,
    fn logxor(cx; rest args) {
        if let [a, b] = *args && let Some(v) = fixnum_logxor(a, b) { return Ok(v); }
        if let Some(value) = fold_fixnums(args, 0, |a, b| a ^ b) { return Ok(value); }
        if args.len() == 1 && cx.int_ref(args[0]).is_some() { return Ok(args[0]); }
        let mut result = BigInt::from(0);
        for (i, value) in args.iter().copied().enumerate() {
            match integer_marker(cx, value, i == 0)? {
                IntRef::Fix(n) => result ^= BigInt::from(n),
                IntRef::Big(n) => result ^= n.to_bigint(),
            }
        }
        Ok(cx.bigint(result))
    }
}

defsubr! { name = "lognot", gnu = "data.c:3684", effect = Reads,
    fn lognot(cx, number: Value) {
        if number.tag_is(1) { return Ok(Value((!number.0) ^ 3)); }
        let n = cx.bignum_ref(number).ok_or_else(|| Fault::Wrong("integerp", number))?;
        let out = !n.to_bigint();
        Ok(cx.bigint(out))
    }
}

defsubr! { name = "logcount", gnu = "data.c:3530", effect = Pure,
    fn logcount(cx, value: Value) {
        if let Some(n) = value.integer_value() {
            let ones = if n < 0 { !n } else { n }.count_ones();
            return Ok(Value::fixnum(i64::from(ones)).expect("a count of bits is a fixnum"));
        }
        let n = cx.bignum_ref(value).ok_or_else(|| Fault::Wrong("integerp", value))?;
        // A negative VALUE counts its zero bits: the ones of its complement.
        let ones: u64 = if n.is_negative() {
            (!n.to_bigint()).magnitude().count_ones()
        } else {
            n.limbs().iter().map(|w| u64::from(w.count_ones())).sum()
        };
        Value::integer(ones.cast_signed()).map_err(Fault::Error)
    }
}

/// A right shift of a fixnum always fits. Check a left shift in a wide
/// word before narrowing so a lost sign bit also takes the bignum path.
#[inline]
pub(crate) fn fixnum_ash(value: Value, count: Value) -> Option<Value> {
    let (n, c) = (value.integer_value()?, count.integer_value()?);
    if c <= 0 {
        Value::fixnum(n >> c.unsigned_abs().min(63))
    } else if c < 64 {
        Value::fixnum(i128::from(n) << c)
    } else {
        None
    }
}

/// GNU integer-width's default (bignum.c): results wider than this overflow.
pub(crate) const INTEGER_WIDTH: u64 = 65536;

defsubr! { name = "ash", gnu = "data.c:3555", effect = Reads,
    fn ash(cx, value: Value, count: Value) {
        if let Some(v) = fixnum_ash(value, count) { return Ok(v); }
        let n = cx.int_ref(value).ok_or_else(|| Fault::Wrong("integerp", value))?;
        let c = cx.int_ref(count).ok_or_else(|| Fault::Wrong("integerp", count))?;
        // GNU Fash returns zero immediately for bignum counts. A fixnum
        // count still passes emacs_mpz_mul_2exp's limb check (64-bit GMP).
        if n.is_zero() && !matches!(c, IntRef::Fix(s) if s / 64 >= i64::from(i32::MAX)) {
            return Ok(value);
        }
        let (n_neg, n_bits) = match n {
            IntRef::Fix(v) => (v < 0, u64::from(64 - v.unsigned_abs().leading_zeros())),
            IntRef::Big(v) => (v.sign() == Sign::Minus, v.bits()),
        };
        let shift = match c {
            IntRef::Fix(s) if u32::try_from(s.unsigned_abs()).is_ok() => Some(Ok(s)),
            IntRef::Fix(s) if s < 0 => Some(Err(())),
            IntRef::Big(s) if s.sign() == Sign::Minus => Some(Err(())),
            _ => None,
        };
        let shifted = match shift {
            Some(Err(())) => return Ok(cx.bigint(BigInt::from(if n_neg { -1 } else { 0 }))),
            None => None,
            Some(Ok(s)) if s >= 0 => {
                if n_bits + s.cast_unsigned() > INTEGER_WIDTH { None }
                else {
                    let sh = usize::try_from(s.cast_unsigned()).unwrap_or(usize::MAX);
                    Some(match n {
                        IntRef::Fix(v) => BigInt::from(v) << sh,
                        IntRef::Big(v) => v.to_bigint() << sh,
                    })
                }
            }
            Some(Ok(s)) => {
                let sh = usize::try_from(s.unsigned_abs()).unwrap_or(usize::MAX);
                Some(match n {
                    IntRef::Fix(v) => BigInt::from(v) >> sh,
                    IntRef::Big(v) => v.to_bigint() >> sh,
                })
            }
        };
        if let Some(out) = shifted {
            Ok(cx.bigint(out))
        } else {
            let symbol = cx.intern("overflow-error");
            Err(Fault::Signal(symbol, Value::NIL))
        }
    }
}
