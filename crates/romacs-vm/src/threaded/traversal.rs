//! Coarse list kernels shared by sealed handlers and indirect primitive calls.
#![forbid(unsafe_code)]
use super::{Primitive, Result, Value, Vm, prim};

impl Vm {
    /// GNU `Fget` (fns.c): KEY of SYMBOL's entry in
    /// `overriding-plist-environment`, where the byte compiler keeps the
    /// properties a file being compiled puts, unless nil there; else KEY on
    /// SYMBOL's own plist.
    pub(crate) fn get_property(&mut self, symbol: Value, key: Value) -> std::result::Result<Value, prim::Fault> {
        let slot = self.known_slot(crate::known::Known::OverridingPlistEnvironment);
        let environment = self.change_value(slot)?;
        let conses = self.conses();
        if let Some(entry) = conses.find_in_list(environment, |entry| {
            conses.pair_if(entry).is_some_and(|(head, _)| self.lisp_eq(head, symbol))
        })? {
            let (_, plist) = self.cons_pair(entry).map_err(prim::Fault::Error)?;
            let value = self.plist_lookup(plist, key);
            if value != Value::NIL { return Ok(value); }
        }
        self.symbol_property(symbol, key).map_err(prim::Fault::Error)
    }
    /// `get_property` for a caller whose faults are text.
    pub(crate) fn get_property_text(&mut self, symbol: Value, key: Value) -> Result<Value> {
        self.get_property(symbol, key).map_err(|fault| match fault {
            prim::Fault::Error(text) => text,
            prim::Fault::Wrong(predicate, _) => format!("wrong type argument: {predicate}"),
            _ => "circular list".into(),
        })
    }
    pub(crate) fn traversal_primitive<const ENGINE: bool>(
        &mut self,
        p: Primitive,
        start: usize,
        n: usize,
    ) -> Result<Value> {
        let arity = if matches!(p, Primitive::Car | Primitive::Cdr | Primitive::Null) {
            1
        } else {
            2
        };
        if n != arity {
            return Err("wrong primitive arity".into());
        }
        let x = self.mutator.stack[start];
        let y = if n > 1 {
            self.mutator.stack[start + 1]
        } else {
            Value::NIL
        };
        self.traversal_mode::<ENGINE>(p, x, y)
    }
    #[inline]
    pub(crate) fn traversal(&mut self, p: Primitive, x: Value, y: Value) -> Result<Value> {
        self.traversal_mode::<false>(p, x, y)
    }
    #[inline]
    pub(crate) fn traversal_mode<const ENGINE: bool>(&mut self, p: Primitive, x: Value, y: Value) -> Result<Value> {
        use Primitive::{Assq, Car, Cdr, Eq, Memq, Nth, Null, Setcar, Setcdr};
        match p {
            Null => Ok(Value::from_bool(x == Value::NIL)),
            Eq => Ok(Value::from_bool(self.lisp_eq(x, y))),
            Car | Cdr => {
                if x == Value::NIL {
                    return Ok(x);
                }
                let pair = self.cons_pair(x)?;
                Ok(if p == Car { pair.0 } else { pair.1 })
            }
            Setcar | Setcdr => {
                let i = self.writable_cons(x)?;
                if p == Setcar {
                    self.conses.set_car(i, y);
                } else {
                    self.conses.set_cdr(i, y);
                }
                Ok(y)
            }
            Nth => nth::<ENGINE>(self, x, y),
            Memq | Assq => self.search_list_polled::<ENGINE>(p, x, y),
            _ => unreachable!("traversal dispatch"),
        }
    }

    fn search_list_polled<const ENGINE: bool>(&mut self, p: Primitive, key: Value, mut tail: Value) -> Result<Value> {
        let mut walk = crate::tails::TailWalk::new(tail);
        while tail != Value::NIL {
            let (item, next) = self.cons_pair(tail)?;
            if p == Primitive::Memq {
                if self.lisp_eq(item, key) { return Ok(tail); }
            } else if item.tag_is(3) && self.lisp_eq(self.cons_pair(item)?.0, key) {
                return Ok(item);
            }
            tail = next;
            let steps = walk.checked_step(tail).map_err(|_| "circular list")?;
            if crate::tails::tail_poll_due(steps) {
                self.kernel_poll::<ENGINE>()?;
            }
        }
        Ok(Value::NIL)
    }
}

fn nth<const ENGINE: bool>(vm: &mut Vm, index: Value, list: Value) -> Result<Value> {
    let count = match vm.bigint_value(index).filter(|_| index.integer_value().is_none()) {
        Some(big) => prim::prims::fns::big_nth_count(&big, list, |t| vm.cons_pair(t).ok().map(|p| p.1)),
        None => index.as_integer()?.max(0).cast_unsigned(),
    };
    let mut tail = list;
    // Brent's cycle detector activates past GNU's SMALL_LIST_LEN_MAX (127),
    // reducing the remaining count modulo the cycle rather than rejecting a valid nth.
    let (mut anchor, mut power, mut period, mut steps) = (tail, 1u64, 0u64, 0i64);
    let mut remaining = count;
    while remaining != 0 {
        if tail == Value::NIL {
            return Ok(tail);
        }
        tail = vm.cons_pair(tail)?.1;
        remaining -= 1;
        if count > 127 {
            period += 1;
            if tail == anchor {
                remaining %= period;
            } else if period == power {
                anchor = tail;
                power = power.saturating_mul(2);
                period = 0;
            }
            steps += 1;
            if crate::tails::tail_poll_due(steps) {
                vm.kernel_poll::<ENGINE>()?;
            }
        }
    }
    Ok(if tail == Value::NIL {
        tail
    } else {
        vm.cons_pair(tail)?.0
    })
}

#[cold]
#[inline(never)]
fn search_list_long(vm: &Vm, p: Primitive, key: Value, mut tail: Value) -> Value {
    let (mut tortoise, mut steps) = (tail, 0i64);
    while tail != Value::NIL {
        let Some((item, next)) = pair(vm, tail) else { return Value::UNBOUND };
        if p == Primitive::Memq {
            if item == key { return tail; }
        } else if item.tag_is(3) {
            let Some((head, _)) = pair(vm, item) else { return Value::UNBOUND };
            if head == key { return item; }
        }
        tail = next;
        if tail == tortoise { return Value::UNBOUND; }
        steps += 1;
        if crate::tails::tail_poll_due(steps) {
            if steps.cast_unsigned().is_power_of_two() { tortoise = tail; }
            if vm.own_stop_due() { return Value::UNBOUND; }
        }
    }
    Value::NIL
}

/// memq returns the matching tail, assq its first pair. Short lists stay
/// branch-minimal; longer walks, cycles, quit stops and positioned symbols
/// hand off to the cold Brent/polled path.
#[inline]
fn search_list_fast(vm: &Vm, p: Primitive, key: Value, mut tail: Value) -> Value {
    for _ in 0..32 {
        if tail == Value::NIL { return Value::NIL; }
        let Some((item, next)) = pair(vm, tail) else { return Value::UNBOUND };
        if p == Primitive::Memq {
            if item == key { return tail; }
        } else if item.tag_is(3) {
            let Some((head, _)) = pair(vm, item) else { return Value::UNBOUND };
            if head == key { return item; }
        }
        tail = next;
    }
    search_list_long(vm, p, key, tail)
}

impl Vm {
    /// The length of the proper list LIST, else UNBOUND: a dotted, circular
    /// or quit-interrupted list is the primitive's to handle.
    #[inline(never)]
    pub(super) fn list_length_kernel(&self, list: Value) -> Value {
        let mut tail = list;
        for length in 0i64..32 {
            let Some((_, next)) = pair(self, tail) else {
                return if tail == Value::NIL { Value::fixnum(length).unwrap_or(Value::UNBOUND) } else { Value::UNBOUND };
            };
            tail = next;
        }
        self.list_length_long(tail, 32)
    }
    #[cold]
    #[inline(never)]
    fn list_length_long(&self, mut tail: Value, mut length: i64) -> Value {
        let (mut tortoise, mut steps) = (tail, 0i64);
        while let Some((_, next)) = pair(self, tail) {
            tail = next;
            if tail == tortoise { return Value::UNBOUND; }
            length += 1;
            steps += 1;
            if crate::tails::tail_poll_due(steps) {
                if steps.cast_unsigned().is_power_of_two() { tortoise = tail; }
                if self.own_stop_due() { return Value::UNBOUND; }
            }
        }
        if tail == Value::NIL { Value::fixnum(length).unwrap_or(Value::UNBOUND) } else { Value::UNBOUND }
    }
    /// `nthcdr` of a count below GNU's `SMALL_LIST_LEN_MAX` on a plain walk,
    /// else UNBOUND.
    #[inline(never)]
    pub(super) fn nthcdr_kernel(&self, count: Value, list: Value) -> Value {
        let Some(count) = count.integer_value().filter(|&n| n <= 127) else { return Value::UNBOUND };
        let mut tail = list;
        for _ in 0..count.max(0) {
            match pair(self, tail) {
                Some((_, next)) => tail = next,
                None if tail == Value::NIL => return Value::NIL,
                None => return Value::UNBOUND,
            }
        }
        tail
    }
    /// `member` over a proper list, else UNBOUND.
    #[inline(never)]
    pub(super) fn member_kernel(&self, element: Value, list: Value) -> Value {
        let (mut tail, mut tortoise, mut steps) = (list, list, 0i64);
        while let Some((item, next)) = pair(self, tail) {
            match self.equal_kernel(element, item) {
                Value::TRUE => return tail,
                Value::UNBOUND => return Value::UNBOUND,
                _ => {}
            }
            tail = next;
            if tail == tortoise { return Value::UNBOUND; }
            steps += 1;
            if crate::tails::tail_poll_due(steps) {
                if steps.cast_unsigned().is_power_of_two() { tortoise = tail; }
                if self.own_stop_due() { return Value::UNBOUND; }
            }
        }
        if tail == Value::NIL { Value::NIL } else { Value::UNBOUND }
    }
    /// An unwatched `get` can read the symbol's own plist once its built-in
    /// properties are ready and the forwarded override is known to be nil.
    #[inline(never)]
    pub(super) fn get_kernel(&self, symbol: Value, property: Value) -> Value {
        let slot = self.known_captured(crate::known::Known::OverridingPlistEnvironment);
        if super::global_now(self, slot) != Value::NIL {
            return Value::UNBOUND;
        }
        match self.plist_owner(symbol) {
            Ok(Some(slot)) if self.slots[slot].builtin_plist_pending => Value::UNBOUND,
            Ok(owner) => self.plist_lookup(owner.map_or(Value::NIL, |slot| self.slots[slot].plist), property),
            Err(_) => Value::UNBOUND,
        }
    }
}

// Keep error formatting and image-authentication stack addresses out of the
// tail-threaded handler. Even a cold address escape can inhibit LLVM tail
// calls, so the pair comes back in two registers, not through a pointer to
// the handler's frame an Option would need: UNBOUND twice for no pair,
// which no cons holds (`threaded/dispatch_tests.rs`).
#[inline(never)]
fn mapped_pair(vm: &Vm, value: Value) -> (Value, Value) {
    vm.cons_pair(value).unwrap_or((Value::UNBOUND, Value::UNBOUND))
}
#[inline]
pub(super) fn pair(vm: &Vm, value: Value) -> Option<(Value, Value)> {
    // A cons's index is its payload, so the image test is the index's bit.
    let index = value.index_if(3)?;
    if index & crate::frozen::IMAGE != 0 {
        let pair = mapped_pair(vm, value);
        return (pair != (Value::UNBOUND, Value::UNBOUND)).then_some(pair);
    }
    vm.conses.get(index).copied()
}
#[inline(always)]
fn kernel<const P: usize>(vm: &Vm, x: Value, y: Value) -> Option<Value> {
    use Primitive::{Car, Cdr, Nth};
    let p = prim::descriptor(P)?.legacy()?;
    match p {
        Car | Cdr => {
            if x == Value::NIL {
                return Some(x);
            }
            let (car, cdr) = pair(vm, x)?;
            Some(if p == Car { car } else { cdr })
        }
        Nth => {
            let count = usize::try_from(x.integer_value()?.max(0)).ok()?;
            if count > 127 {
                return None;
            }
            let mut tail = y;
            for _ in 0..count {
                // Nil or malformed tails take the shared diagnostic path.
                tail = pair(vm, tail)?.1;
            }
            Some(if tail == Value::NIL {
                tail
            } else {
                pair(vm, tail)?.0
            })
        }
        _ => unreachable!("traversal handler"),
    }
}

/// Dispatch a list-traversal kernel op for `hot`, returning UNBOUND
/// when the general primitive path must run.
#[inline(always)]
pub(super) fn op(vm: &Vm, op: super::audited::TraversalOp, x: Value, y: Value) -> Value {
    use super::audited::TraversalOp::{Assq, Car, Cdr, Memq, Nth, PlistGet};
    match op {
        Car => kernel::<{ Primitive::Car as usize }>(vm, x, Value::NIL).unwrap_or(Value::UNBOUND),
        Cdr => kernel::<{ Primitive::Cdr as usize }>(vm, x, Value::NIL).unwrap_or(Value::UNBOUND),
        Memq => if vm.symbols_with_pos_enabled() { Value::UNBOUND } else { search_list_fast(vm, Primitive::Memq, x, y) },
        Assq => if vm.symbols_with_pos_enabled() { Value::UNBOUND } else { search_list_fast(vm, Primitive::Assq, x, y) },
        Nth => kernel::<{ Primitive::Nth as usize }>(vm, x, y).unwrap_or(Value::UNBOUND),
        PlistGet => plist_get_eq(vm, x, y),
    }
}

#[cold]
#[inline(never)]
fn plist_get_eq_long(vm: &Vm, mut tail: Value, key: Value) -> Value {
    let (mut tortoise, mut steps) = (tail, 0i64);
    while tail.tag_is(3) {
        let Some((item, next)) = pair(vm, tail) else { return Value::UNBOUND };
        if !next.tag_is(3) {
            return Value::NIL;
        }
        let Some((value, rest)) = pair(vm, next) else { return Value::UNBOUND };
        if item == key {
            return value;
        }
        tail = rest;
        if tail == tortoise {
            return Value::NIL;
        }
        steps += 1;
        if crate::tails::tail_poll_due(steps) {
            if steps.cast_unsigned().is_power_of_two() { tortoise = tail; }
            if vm.own_stop_due() { return Value::UNBOUND; }
        }
    }
    Value::NIL
}

#[inline]
fn plist_get_eq(vm: &Vm, mut tail: Value, key: Value) -> Value {
    if vm.symbols_with_pos_enabled() {
        return Value::UNBOUND;
    }
    for _ in 0..32 {
        if !tail.tag_is(3) {
            return Value::NIL;
        }
        let Some((item, next)) = pair(vm, tail) else { return Value::UNBOUND };
        if !next.tag_is(3) {
            return Value::NIL;
        }
        let Some((value, rest)) = pair(vm, next) else { return Value::UNBOUND };
        if item == key {
            return value;
        }
        tail = rest;
    }
    plist_get_eq_long(vm, tail, key)
}

/// `setcar` (0) or `setcdr` (1) of a private cons, making no call.
#[inline]
pub(super) fn store_half(vm: &mut Vm, x: Value, field: usize, y: Value) -> bool {
    if vm.private_cons(x).is_none() {
        return false;
    }
    vm.conses.set_half_unflagged(x.payload(), field, y);
    true
}

#[cfg(test)]
mod tests {
    use super::{Primitive, Value, Vm};
    use crate::quit::QuitSignal;
    use std::sync::Arc;

    #[test]
    fn cycles_signal_circular_list_and_plist_get_returns_nil() {
        let mut vm = Vm::new();
        vm.eval_source("(defvar trav-cyc2 (let ((x (list 'a 'b))) (setcdr (cdr x) x) x))").unwrap();
        vm.eval_source("(defvar trav-cyc1 (let ((x (cons 'a nil))) (setcdr x x) x))").unwrap();
        vm.eval_source("(defvar trav-cyc3 (let ((x (list 'a 1 'b))) (setcdr (cdr (cdr x)) x) x))").unwrap();
        vm.eval_source("(defvar trav-lasso (let ((c (list 'c0 'c1))) (setcdr (cdr c) c) (cons 'p0 (cons 'p1 c))))").unwrap();
        vm.eval_source("(defvar trav-acyc (let ((x (list '(a . 1) '(b . 2)))) (setcdr (cdr x) x) x))").unwrap();
        for form in [
            "(condition-case nil (memq 'z trav-cyc2) (circular-list 'cyc))",
            "(condition-case nil (funcall #'memq 'z trav-lasso) (circular-list 'cyc))",
            "(condition-case nil (assq 'z trav-acyc) (circular-list 'cyc))",
            "(condition-case nil (funcall #'assq 'z trav-acyc) (circular-list 'cyc))",
            "(condition-case nil (length trav-cyc2) (circular-list 'cyc))",
            "(condition-case nil (length trav-lasso) (circular-list 'cyc))",
            "(condition-case nil (member 'z trav-cyc2) (circular-list 'cyc))",
            "(condition-case nil (funcall #'member 'z trav-lasso) (circular-list 'cyc))",
        ] {
            assert_eq!(vm.eval_source(form).unwrap().display().unwrap(), "cyc", "{form}");
        }
        for (form, expected) in [
            ("(plist-get trav-cyc2 'missing)", "nil"),
            ("(plist-get trav-cyc1 'missing)", "nil"),
            ("(plist-get trav-cyc3 'missing)", "nil"),
            ("(plist-get trav-cyc3 'b)", "a"),
            ("(plist-get trav-lasso 'missing)", "nil"),
            ("(plist-get trav-lasso 'p0)", "p1"),
        ] {
            assert_eq!(vm.eval_source(form).unwrap().display().unwrap(), expected, "{form}");
        }
    }

    #[test]
    fn traversal_kernels_stop_and_cold_paths_respect_quit_scope() {
        let mut vm = Vm::new();
        let signal = Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let list = vm.eval_source_raw("(make-list 10000 'a)").unwrap();
        let alist = vm.eval_source_raw("(make-list 10000 '(a . 1))").unwrap();
        let missing = vm.intern("missing");
        let big = Value::expect_fixnum(10000);
        assert!(signal.interrupt());
        assert_eq!(vm.list_length_kernel(list), Value::UNBOUND);
        assert_eq!(vm.member_kernel(missing, list), Value::UNBOUND);
        assert_eq!(super::plist_get_eq(&vm, list, missing), Value::UNBOUND);
        assert_eq!(super::search_list_fast(&vm, Primitive::Memq, missing, list), Value::UNBOUND);
        // ENGINE = false / outside_quit_scope completes without quitting or leaving an escape.
        for (p, x, y) in [(Primitive::Memq, missing, list), (Primitive::Assq, missing, alist), (Primitive::Nth, big, list)] {
            let out = vm.outside_quit_scope(|vm| vm.traversal_mode::<false>(p, x, y));
            assert_eq!(out, Ok(Value::NIL), "{p:?} outside_quit_scope");
            assert!(signal.due(), "{p:?} leaves press pending");
            assert!(vm.take_escape().is_none(), "{p:?} leaves no dangling escape");
        }
        // ENGINE = true quits cleanly on each primitive.
        for (p, x, y) in [(Primitive::Memq, missing, list), (Primitive::Assq, missing, alist), (Primitive::Nth, big, list)] {
            if !signal.due() { assert!(signal.interrupt()); }
            let out = vm.traversal_mode::<true>(p, x, y);
            assert_eq!(out.err().as_deref(), Some(crate::quit::ESCAPED), "{p:?} ENGINE=true");
            assert!(!signal.due(), "{p:?} consumes press");
            assert!(vm.take_escape().is_some(), "{p:?} leaves escape for engine");
        }
    }
}
