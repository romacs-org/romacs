//! GNU `internal_equal` on Lisp values. One walk carries cycle detection
//! and polling through recursive comparisons and iterative list tails.
use super::{HashFault, Hashed, Native, Test, keys::Shape, walk::{Mode, Walk, WALK_CHUNK}};
use crate::{Closure, Result, Value, Vm, char_table::CharTable, data, store_val::StoreVal, tails::TailWalk};
use romacs_store::{PropSet, Runs, runs::Masked as _};
use std::ops::{ControlFlow::{self, Break, Continue}, Range};

/// Per-walk state extending `Walk` with optional polling during
/// `Mode::IncludingProperties` (for the standalone `equal-including-properties`
/// primitive; hash-table comparisons never quit) and mode-isolated cycle sets
/// so plain-`equal` comparisons inside text properties never pollute outer
/// `equal-including-properties` cycle tracking.
struct EqualWalk {
    walk: Walk,
    prop_seen: Option<rustc_hash::FxHashSet<(u64, u64)>>,
    poll_including_props: bool,
    prop_steps: usize,
}

impl EqualWalk {
    fn new(mode: Mode, poll_including_props: bool) -> Self {
        Self { walk: Walk::new(mode), prop_seen: None, poll_including_props, prop_steps: 0 }
    }

    #[inline]
    fn including_properties(&self) -> bool {
        self.walk.mode == Mode::IncludingProperties
    }

    #[inline]
    fn seen_pair(&mut self, a: Value, b: Value) -> bool {
        if self.including_properties() {
            !self.prop_seen.get_or_insert_default().insert((a.0, b.0))
        } else {
            self.walk.seen_pair(a, b)
        }
    }

    #[inline]
    fn poll_due(&mut self, n: usize) -> bool {
        if self.walk.poll_due(n) { return true; }
        if !self.poll_including_props { return false; }
        self.prop_steps += n;
        if self.prop_steps < WALK_CHUNK { return false; }
        self.prop_steps = 0;
        true
    }
}

fn active_prop_set<'a>(
    cur: Option<&'a (Range<usize>, &'a PropSet<StoreVal>)>,
    pos: usize,
    byte_len: usize,
    empty: &'a PropSet<StoreVal>,
) -> (&'a PropSet<StoreVal>, usize) {
    match cur {
        Some((r, set)) if r.start <= pos => (set, r.end),
        Some((r, _)) => (empty, r.start),
        None => (empty, byte_len),
    }
}

/// Ordered slots, with the first mismatch or fault ending the walk.
fn same_slots<T: Copy>(left: &[T], right: &[T], mut same: impl FnMut(T, T) -> Hashed<bool>) -> Hashed<bool> {
    if left.len() != right.len() { return Ok(false); }
    for (&x, &y) in left.iter().zip(right) {
        if !same(x, y)? { return Ok(false); }
    }
    Ok(true)
}

impl Vm {
    /// GNU `Feql`: floats by bit pattern, so 0.0 and -0.0 differ and NaNs
    /// with identical bits match.
    pub(crate) fn eql(&self, a: Value, b: Value) -> bool {
        if self.lisp_eq(a, b) { return true; }
        match (self.object_if(a), self.object_if(b)) {
            (Some(data::Object::Float(x)), Some(data::Object::Float(y))) => x.to_bits() == y.to_bits(),
            (Some(data::Object::Bignum(x)), Some(data::Object::Bignum(y))) => x == y,
            _ => false,
        }
    }
    pub(super) fn keys_match(&self, test: Test, a: Value, b: Value) -> Hashed<bool> {
        Ok(match test {
            Test::Eq => self.lisp_eq(a, b),
            Test::Eql => self.eql(a, b),
            Test::Equal => self.equal(a, b)?,
            Test::User(_, Native::FunctionEqual) => self.function_equal(a, b),
            Test::User(_, Native::EqualIncludingProperties) => self.equal_including_properties(a, b)?,
        })
    }
    /// GNU `internal_equal` (plain `equal`): cycle-aware and depth-limited.
    pub(crate) fn equal(&self, a: Value, b: Value) -> Hashed<bool> {
        self.equal_at(a, b, 0, &mut EqualWalk::new(Mode::Plain, false))
    }
    /// `equal` for a primitive whose faults travel as text
    /// (`primitive_condition`).
    pub(crate) fn equal_text(&self, a: Value, b: Value) -> Result<bool> {
        self.equal(a, b).map_err(|fault| match fault {
            HashFault::Error(message, _) => message.to_owned(),
            HashFault::Internal(text) => text,
            _ => "equal failed".to_owned(),
        })
    }
    /// `equal` called as itself, at its engine site: the walk polled
    /// (`Mode::Polled`), UNBOUND on a fault or a stop, which the primitive's
    /// full call raises or polls (`equal_primitive`).
    #[inline(never)]
    pub(crate) fn equal_site_kernel(&self, a: Value, b: Value) -> Value {
        self.equal_at(a, b, 0, &mut EqualWalk::new(Mode::Polled, false)).map_or(Value::UNBOUND, Value::from_bool)
    }
    /// `equal` called as itself, inside the scope its call target grants:
    /// the walk polled; stopped, the poll quits (`native_poll_text`), or,
    /// with nothing to quit for after all, the walk runs again unpolled.
    /// Nothing is made, so a stop anywhere is consistent.
    pub(crate) fn equal_primitive(&mut self, a: Value, b: Value) -> Result<bool> {
        match self.equal_at(a, b, 0, &mut EqualWalk::new(Mode::Polled, false)) {
            Err(HashFault::Stopped) => {
                self.native_poll_text()?;
                self.equal_text(a, b)
            }
            Ok(equal) => Ok(equal),
            Err(_) => self.equal_text(a, b),
        }
    }
    /// `equal` for a kernel: UNBOUND on a fault, which the primitive raises.
    #[inline(never)]
    pub(crate) fn equal_kernel(&self, a: Value, b: Value) -> Value {
        self.equal(a, b).map_or(Value::UNBOUND, Value::from_bool)
    }
    /// `internal_equal` with `EQUAL_INCLUDING_PROPERTIES`: strings must also
    /// carry equal text properties at every position.
    pub(crate) fn equal_including_properties(&self, a: Value, b: Value) -> Hashed<bool> {
        self.equal_at(a, b, 0, &mut EqualWalk::new(Mode::IncludingProperties, false))
    }
    /// `equal-including-properties` called as its own primitive: polled via
    /// `own_stop_due()`, returning `HashFault::Stopped` when a quit is due.
    pub(crate) fn equal_including_properties_polled(&self, a: Value, b: Value) -> Hashed<bool> {
        self.equal_at(a, b, 0, &mut EqualWalk::new(Mode::IncludingProperties, true))
    }
    /// fns.c `internal_equal`'s guard past depth 10: whether A and B, a
    /// container pair, are already being compared, which makes them equal
    /// so far; recorded if not. Past depth 200, an error.
    fn equal_pair_seen(&self, a: Value, b: Value, depth: usize, walk: &mut EqualWalk) -> Hashed<bool> {
        if depth > 200 {
            return Err(HashFault::Error("Stack overflow in equal", None));
        }
        let container = matches!(self.shape(a), Shape::Cons | Shape::Vector(_) | Shape::Record(_) | Shape::Closure(..)
            | Shape::Marker(..) | Shape::Overlay(..) | Shape::Opaque);
        if !container {
            return Ok(false);
        }
        Ok(walk.seen_pair(a, b))
    }

    fn string_props(&self, v: Value) -> Option<&data::StringProperties> {
        match self.object_if(v) {
            Some(data::Object::String(s) | data::Object::RawString(s)) => Some(&s.properties),
            _ => None,
        }
    }

    fn equal_at(
        &self,
        mut a: Value,
        mut b: Value,
        mut depth: usize,
        walk: &mut EqualWalk,
    ) -> Hashed<bool> {
        loop {
            if depth > 10 && self.equal_pair_seen(a, b, depth, walk)? { return Ok(true); }
            if a == b { return Ok(true); }
            // Only conses, closures and heap objects compare by content.
            match (a.tag(), b.tag()) {
                (3, 3) => {
                    match self.equal_spine(a, b, depth, walk, false)? {
                        Break(verdict) => return Ok(verdict),
                        Continue(tails) => (a, b) = tails,
                    }
                    depth += 1;
                }
                (0, 0) if a != Value::NIL && b != Value::NIL => break,
                (4, 4) => break,
                _ => return Ok(self.lisp_eq(a, b)),
            }
        }
        if let (Some(data::Object::String(x) | data::Object::RawString(x)), Some(data::Object::String(y) | data::Object::RawString(y)))
            = (self.object_if(a), self.object_if(b))
        {
            if x.len() != y.len() || x.bytes() != y.bytes() { return Ok(false); }
            if !walk.including_properties() || (x.properties.is_empty() && y.properties.is_empty()) {
                return Ok(true);
            }
            return self.string_properties_equal(Some(&x.properties), Some(&y.properties), x.bytes().len(), walk);
        }
        self.equal_object_shape(a, b, depth, walk)
    }

    fn equal_object_shape(&self, a: Value, b: Value, depth: usize, walk: &mut EqualWalk) -> Hashed<bool> {
        Ok(match (self.shape(a), self.shape(b)) {
            (Shape::Float(x), Shape::Float(y)) => x == y,
            (Shape::Bignum(x), Shape::Bignum(y)) => x == y,
            (Shape::BoolVector(x), Shape::BoolVector(y)) => x == y,
            // fns.c: symbol and position with the flag off, the symbol alone with it on.
            (Shape::Positioned(sym, at), Shape::Positioned(other, there)) => sym == other && (at == there || self.symbols_with_pos_enabled()),
            (Shape::Text { bytes: x, chars: left }, Shape::Text { bytes: y, chars: right }) => {
                if left != right || x != y { return Ok(false); }
                if !walk.including_properties() { return Ok(true); }
                let (lp, rp) = (self.string_props(a), self.string_props(b));
                if lp.is_none_or(data::StringProperties::is_empty) && rp.is_none_or(data::StringProperties::is_empty) {
                    return Ok(true);
                }
                self.string_properties_equal(lp, rp, x.len(), walk)?
            }
            (Shape::Vector(x), Shape::Vector(y))
            | (Shape::Record(x), Shape::Record(y)) => self.equal_items(x, y, depth, walk)?,
            (Shape::Closure(x), Shape::Closure(y)) => self.equal_closures(x, y, depth, walk)?,
            (Shape::Marker(x, at), Shape::Marker(y, there)) => x == y && (x == Value::NIL || at == there),
            (Shape::TreesitNode(x), Shape::TreesitNode(y)) => x == y,
            (Shape::CharTable(x), Shape::CharTable(y)) => self.char_tables_equal((a, x), (b, y), depth, walk)?,
            (Shape::Overlay(x, range, left), Shape::Overlay(y, other, right)) => {
                x == y && range == other && same_slots(left, right, |(k, v), (key, value)| {
                    Ok(self.equal_at(k, key, depth + 1, walk)? && self.equal_at(v, value, depth + 1, walk)?)
                })?
            }
            _ => false,
        })
    }

    /// Whether two closures, one of them compiled at least, have one body.
    fn same_compiled_body(&self, left: &Closure, right: &Closure) -> bool {
        if !left.metadata.is_empty() { return self.matches_compiled_closure(left, right); }
        if !right.metadata.is_empty() { return self.matches_compiled_closure(right, left); }
        // By function identity or their source keys.
        let key = |c: &Closure| self.functions.get(c.function).and_then(|f| f.key);
        left.function == right.function || matches!((key(left), key(right)), (Some(a), Some(b)) if a == b)
    }

    /// A compiled closure exposes no body. Compare its source key against
    /// the kept slots, and its captures against GNU's environment marker:
    /// `(t)` when it captures nothing, only the captured bindings otherwise.
    fn matches_compiled_closure(&self, kept: &Closure, compiled: &Closure) -> bool {
        let Some(key) = self.functions.get(compiled.function).and_then(|function| function.key) else { return false };
        if crate::closure_key::of_slots(self, &kept.metadata) != Some(key) { return false; }
        let env = kept.metadata[2];
        let marked = self.list_values(env).is_ok_and(|values| values.contains(&Value::TRUE));
        env == Value::NIL || marked == compiled.captures.is_empty()
    }

    /// GNU compares the slots as they stand now. A caller may have changed
    /// the body, interactive modes or an environment binding. Two closures
    /// that keep theirs compare by them alone, a binding no form can spell
    /// too (an oclosure has those). Otherwise a docstring is a slot of its
    /// own, and bindings are read from the current environment when
    /// retained, else from capture cells.
    fn equal_closures(&self, left: &Closure, right: &Closure, depth: usize, walk: &mut EqualWalk) -> Hashed<bool> {
        if !left.metadata.is_empty() && !right.metadata.is_empty() {
            return same_slots(&left.metadata, &right.metadata, |a, b| self.equal_at(a, b, depth + 1, walk));
        }
        if !self.same_compiled_body(left, right) { return Ok(false); }
        let document = |closure: &Closure| closure.metadata.get(4).copied().unwrap_or(closure.document);
        if !self.equal_at(document(left), document(right), depth + 1, walk)? { return Ok(false); }
        let bindings = |closure: &Closure| match closure.metadata.get(2) {
            Some(&env) => crate::closure_key::environment_values(self, env),
            None => Some(closure.captures.iter().map(|&v| {
                v.index_if(5).map_or(v, |cell| self.read_capture_cell(cell))
            }).collect()),
        };
        let (Some(left), Some(right)) = (bindings(left), bindings(right)) else { return Ok(false) };
        same_slots(&left, &right, |a, b| self.equal_at(a, b, depth + 1, walk))
    }

    /// fns.c `internal_equal` over two char-tables, by what they hold: the
    /// same purpose, default, parent and extra slots, and `equal` values
    /// for every character, read a run of equal slots at a time, a
    /// compressed Unicode property block decoded. GNU compares their
    /// sub-char-table layout too (VM2-CHAR-TABLE-EQUAL). A pair met again
    /// inside itself is taken as equal from the first, as GNU takes every
    /// pair past its depth limit, so a table that holds itself is no
    /// exponential walk.
    fn char_tables_equal(
        &self,
        (a, left): (Value, &CharTable),
        (b, right): (Value, &CharTable),
        depth: usize,
        walk: &mut EqualWalk,
    ) -> Hashed<bool> {
        if walk.seen_pair(a, b) { return Ok(true); }
        let mut same = |x, y| self.equal_at(x, y, depth + 1, walk);
        if !same(left.purpose(), right.purpose())? || !same(left.default(), right.default())?
            || !same(left.parent(), right.parent())? || !same_slots(left.extras(), right.extras(), &mut same)? {
            return Ok(false);
        }
        let mut at = 0usize;
        while at <= crate::lstring::MAX_CHAR as usize {
            let (x, _, end_left) = left.span(at).map_err(HashFault::Internal)?;
            let (y, _, end_right) = right.span(at).map_err(HashFault::Internal)?;
            let end = end_left.min(end_right);
            match (self.property_block(left, x)?, self.property_block(right, y)?) {
                (None, None) => if !same(x, y)? { return Ok(false); },
                (first, second) => for code in at..=end {
                    let one = |values: Option<&[Value]>, plain| values.map_or(plain, |values| values[code % 128]);
                    if !same(one(first.as_deref(), x), one(second.as_deref(), y))? { return Ok(false); }
                },
            }
            at = end + 1;
        }
        Ok(true)
    }

    /// A compressed block's 128 values, its nil ones the default
    /// (`char_table_own`'s decoding), or None for a plain value.
    fn property_block(&self, table: &CharTable, value: Value) -> Hashed<Option<Vec<Value>>> {
        if !self.is_uniprop_table(table) { return Ok(None); }
        let Some(codes) = self.uniprop_compressed(value) else { return Ok(None) };
        let mut values = crate::char_table::uniprop_block(&codes).map_err(HashFault::Internal)?;
        for value in &mut values {
            if *value == Value::NIL { *value = table.default(); }
        }
        Ok(Some(values))
    }

    /// `compare_string_intervals`: lockstep-merge property runs over `0..byte_len`
    /// without B-tree point lookups, comparing keys by `eq` (bijective store
    /// `Key`, including uninterned keys) and property values with plain `equal`.
    fn string_properties_equal(
        &self,
        left: Option<&data::StringProperties>,
        right: Option<&data::StringProperties>,
        byte_len: usize,
        walk: &mut EqualWalk,
    ) -> Hashed<bool> {
        if byte_len == 0 { return Ok(true); }
        let empty_runs = Runs::default();
        let empty_set = PropSet::default();
        let mut left_it = left.map_or(&empty_runs, data::StringProperties::runs).iter(0..byte_len);
        let mut right_it = right.map_or(&empty_runs, data::StringProperties::runs).iter(0..byte_len);
        let (mut left_cur, mut right_cur, mut pos) = (left_it.next(), right_it.next(), 0usize);
        while pos < byte_len {
            let (l_set, l_end) = active_prop_set(left_cur.as_ref(), pos, byte_len, &empty_set);
            let (r_set, r_end) = active_prop_set(right_cur.as_ref(), pos, byte_len, &empty_set);
            if !self.prop_sets_equal(l_set, r_set, walk)? { return Ok(false); }
            pos = l_end.min(r_end);
            if left_cur.as_ref().is_some_and(|(r, _)| r.end <= pos) { left_cur = left_it.next(); }
            if right_cur.as_ref().is_some_and(|(r, _)| r.end <= pos) { right_cur = right_it.next(); }
            if walk.poll_due(1) && self.own_stop_due() { return Err(HashFault::Stopped); }
        }
        Ok(true)
    }

    fn prop_sets_equal(
        &self,
        left: &PropSet<StoreVal>,
        right: &PropSet<StoreVal>,
        walk: &mut EqualWalk,
    ) -> Hashed<bool> {
        if left.same_repr(right) { return Ok(true); }
        if left.mask() != right.mask() { return Ok(false); }
        let (a, b) = (left.props(), right.props());
        if a.len() != b.len() { return Ok(false); }
        if a.iter().zip(b).all(|(x, y)| x.key == y.key) {
            for (x, y) in a.iter().zip(b) {
                if x.value != y.value && !self.equal_prop_value(&x.value, &y.value, walk)? {
                    return Ok(false);
                }
            }
            return Ok(true);
        }
        if a.len() <= 16 {
            for x in a {
                let Some(y) = right.get(x.key) else { return Ok(false) };
                if x.value != y.value && !self.equal_prop_value(&x.value, &y.value, walk)? {
                    return Ok(false);
                }
            }
            return Ok(true);
        }
        let by_key: rustc_hash::FxHashMap<_, _> = b.iter().map(|p| (p.key, &p.value)).collect();
        for x in a {
            let Some(&y) = by_key.get(&x.key) else { return Ok(false) };
            if x.value != *y && !self.equal_prop_value(&x.value, y, walk)? {
                return Ok(false);
            }
        }
        Ok(true)
    }

    /// GNU `compare_string_intervals` compares property values with plain `equal`
    /// (NOT `equal-including-properties`), starting depth at 0 while sharing cycle tracking.
    fn equal_prop_value(
        &self,
        left: &StoreVal,
        right: &StoreVal,
        walk: &mut EqualWalk,
    ) -> Hashed<bool> {
        let (a, b) = (self.store_pool.resolve(left), self.store_pool.resolve(right));
        if self.lisp_eq(a, b) { return Ok(true); }
        let saved = walk.walk.mode;
        walk.walk.mode = if walk.poll_including_props { Mode::Polled } else { Mode::Plain };
        let result = self.equal_at(a, b, 0, walk);
        walk.walk.mode = saved;
        result
    }

    fn equal_items(
        &self,
        x: &[Value],
        y: &[Value],
        depth: usize,
        walk: &mut EqualWalk,
    ) -> Hashed<bool> {
        if x.len() != y.len() {
            return Ok(false);
        }
        // A chunk at a time, a polled walk asked between.
        for (x, y) in x.chunks(WALK_CHUNK).zip(y.chunks(WALK_CHUNK)) {
            if !same_slots(x, y, |a, b| self.equal_at(a, b, depth + 1, walk))? { return Ok(false); }
            if walk.poll_due(x.len()) && self.own_stop_due() { return Err(HashFault::Stopped); }
        }
        Ok(true)
    }
    /// GNU's `FOR_EACH_TAIL` walk of two lists. Returns the final non-cons
    /// tails to compare, or a verdict. `b_circular` is the
    /// `internal_equal_cycle` mode: a cycle in `a` then proves equality.
    fn equal_spine(
        &self,
        mut a: Value,
        mut b: Value,
        depth: usize,
        walk: &mut EqualWalk,
        b_circular: bool,
    ) -> Hashed<ControlFlow<bool, (Value, Value)>> {
        let mut cycle = TailWalk::new(a);
        let mut steps = 0usize;
        while a.tag_is(3) {
            if !b.tag_is(3) { return Ok(Break(false)); }
            let (x, a_next) = self.cons_pair(a).map_err(HashFault::Internal)?;
            let (y, b_next) = self.cons_pair(b).map_err(HashFault::Internal)?;
            if !self.equal_at(x, y, depth + 1, walk)? { return Ok(Break(false)); }
            (a, b) = (a_next, b_next);
            if a == b { return Ok(Break(true)); }
            if cycle.cycle(a) {
                // GNU `internal_equal_cycle` walks the other spine once.
                if b_circular { return Ok(Break(true)); }
                if !b.tag_is(3) { return Ok(Break(false)); }
                return self.equal_spine(b, a, depth, walk, true);
            }
            steps += 1;
            if steps.is_multiple_of(WALK_CHUNK) && walk.poll_due(WALK_CHUNK) && self.own_stop_due() {
                return Err(HashFault::Stopped);
            }
        }
        // Short spines also count toward the walk's next poll.
        if walk.poll_due(steps % WALK_CHUNK) && self.own_stop_due() { return Err(HashFault::Stopped); }
        Ok(if b_circular { Break(false) } else { Continue((a, b)) })
    }
}

#[cfg(test)]
mod tests {
    use super::{HashFault, Vm};
    use crate::quit::QuitSignal;
    use std::sync::Arc;

    #[test]
    fn equal_including_properties_handles_runs_uninterned_cycles_and_plain_values() {
        let mut vm = Vm::new();
        for (form, expected) in [
            ("(equal-including-properties \"abc\" \"abc\")", "t"),
            ("(equal-including-properties (unibyte-string 255 128) (let ((s (unibyte-string 255 128))) (put-text-property 0 1 'a 1 s) (remove-text-properties 0 1 '(a nil) s) s))", "t"),
            ("(equal-including-properties (unibyte-string 255 128) (let ((s (unibyte-string 255 128))) (put-text-property 0 1 'a 1 s) s))", "nil"),
            // Merged run vs split runs with reordered plist keys and non-eq equal values.
            ("(let ((a (copy-sequence \"abcdef\")) (b (copy-sequence \"abcdef\")))
                (set-text-properties 0 6 (list 'x (list 1 2) 'y 'bold) a)
                (set-text-properties 0 3 (list 'y 'bold 'x (list 1 2)) b)
                (set-text-properties 3 6 (list 'x (list 1 2) 'y 'bold) b)
                (equal-including-properties a b))", "t"),
            // >16 reordered keys (exercises FxHashMap path).
            ("(let ((a (copy-sequence \"ab\")) (b (copy-sequence \"ab\")) (i 0) (pa nil) (pb nil))
                (while (< i 20)
                  (let ((k (intern (format \"k%d\" i))))
                    (setq pa (cons k (cons (list i) pa)))
                    (setq pb (append pb (list k (list i)))))
                  (setq i (1+ i)))
                (set-text-properties 0 2 pa a)
                (set-text-properties 0 2 pb b)
                (equal-including-properties a b))", "t"),
            // GNU: property values compare with plain equal (NOT equal-including-properties).
            ("(let ((a (copy-sequence \"x\")) (b (copy-sequence \"x\")) (pv (copy-sequence \"v\")))
                (put-text-property 0 1 'face 'bold pv)
                (put-text-property 0 1 'p pv a)
                (put-text-property 0 1 'p \"v\" b)
                (equal-including-properties a b))", "t"),
            // Uninterned keys: same symbol matches, distinct symbols with same name differ.
            ("(let ((k1 (make-symbol \"u\")) (k2 (make-symbol \"u\")) (a (copy-sequence \"x\")) (b (copy-sequence \"x\")) (c (copy-sequence \"x\")))
                (put-text-property 0 1 k1 7 a)
                (put-text-property 0 1 k1 7 b)
                (put-text-property 0 1 k2 7 c)
                (list (equal-including-properties a b) (equal-including-properties a c)))", "(t nil)"),
            // Cyclic property values (cyclic list + self-referential string).
            ("(let ((a (copy-sequence \"x\")) (b (copy-sequence \"x\")) (c1 (list 1)) (c2 (list 1)))
                (setcdr c1 c1) (setcdr c2 c2)
                (put-text-property 0 1 'cyc c1 a) (put-text-property 0 1 'cyc c2 b)
                (put-text-property 0 1 'self a a) (put-text-property 0 1 'self b b)
                (equal-including-properties a b))", "t"),
            // Depth budget preserved through string property values.
            ("(let ((a (copy-sequence \"x\")) (b (copy-sequence \"x\")) (v1 1) (v2 1) (i 0))
                (while (< i 210) (setq v1 (vector v1) v2 (vector v2) i (1+ i)))
                (put-text-property 0 1 'deep v1 a) (put-text-property 0 1 'deep v2 b)
                (condition-case nil (equal-including-properties a b) (error 'overflow)))", "overflow"),
            // Cross-mode seen-set isolation (vector): plain-equal property value
            // at depth > 10 must not poison outer equal-including-properties.
            ("(let* ((z1 (copy-sequence \"z\"))
                     (inner1 (progn (put-text-property 0 1 'face 'bold z1) (vector z1)))
                     (inner2 (vector \"z\"))
                     (s1 (copy-sequence \"x\"))
                     (s2 (copy-sequence \"x\"))
                     (a (progn (put-text-property 0 1 'p inner1 s1) (put-text-property 0 1 'p inner2 s2) (vector s1 inner1)))
                     (b (vector s2 inner2))
                     (i 0))
                (while (< i 11) (setq a (vector a) b (vector b) i (1+ i)))
                (equal-including-properties a b))", "nil"),
            // Cross-mode seen-set isolation (list): same repro with nested lists.
            ("(let* ((z1 (copy-sequence \"z\"))
                     (inner1 (progn (put-text-property 0 1 'face 'bold z1) (list z1)))
                     (inner2 (list \"z\"))
                     (s1 (copy-sequence \"x\"))
                     (s2 (copy-sequence \"x\"))
                     (a (progn (put-text-property 0 1 'p inner1 s1) (put-text-property 0 1 'p inner2 s2) (list s1 inner1)))
                     (b (list s2 inner2))
                     (i 0))
                (while (< i 11) (setq a (list a) b (list b) i (1+ i)))
                (equal-including-properties a b))", "nil"),
            // Property values start at depth 0 (matching GNU compare_string_intervals),
            // so 199 outer vectors + 1-deep property value does not falsely overflow.
            ("(let* ((s1 (copy-sequence \"x\"))
                     (s2 (copy-sequence \"x\"))
                     (a (progn (put-text-property 0 1 'p (vector 1) s1) s1))
                     (b (progn (put-text-property 0 1 'p (vector 1) s2) s2))
                     (i 0))
                (while (< i 199) (setq a (vector a) b (vector b) i (1+ i)))
                (equal-including-properties a b))", "t"),
        ] {
            assert_eq!(vm.eval_source(form).unwrap().display().unwrap(), expected, "{form}");
        }
    }

    #[test]
    fn equal_including_properties_quits_on_10k_runs_and_honors_inhibit_and_hash() {
        let mut vm = Vm::new();
        let signal = Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        vm.eval_source("(defvar eip-s1 (make-string 10000 ?a))").unwrap();
        vm.eval_source("(defvar eip-s2 (make-string 10000 ?a))").unwrap();
        vm.eval_source("(let ((i 0)) (while (< i 10000) (let ((f (if (= 0 (% i 2)) 'a 'b))) (put-text-property i (1+ i) 'face f eip-s1) (put-text-property i (1+ i) 'face f eip-s2)) (setq i (1+ i))))").unwrap();
        let s1 = vm.eval_source_raw("eip-s1").unwrap();
        let s2 = vm.eval_source_raw("eip-s2").unwrap();
        let subr = vm.eval_source_raw("(symbol-function 'equal-including-properties)").unwrap();
        let crate::prim::Body::Leaf(f) = crate::prim::generated(subr).unwrap().body else { panic!("leaf") };
        let quit = vm.intern("quit");
        assert!(signal.interrupt());
        assert!(matches!(vm.equal_including_properties_polled(s1, s2), Err(HashFault::Stopped)));
        // Unpolled path (used by hash tables) always completes.
        assert_eq!(vm.equal_including_properties(s1, s2).ok(), Some(true));
        // Primitive quits via Leaf::native_poll.
        let outcome = f(&mut crate::prim::Leaf::new(&mut vm), &[s1, s2]);
        assert!(matches!(outcome, Err(crate::prim::Fault::Signal(cond, _)) if cond == quit));
        assert!(!signal.due());
        // Under inhibit-quit it finishes and keeps the press pending.
        vm.eval_source("(setq inhibit-quit t)").unwrap();
        assert!(signal.interrupt());
        assert_eq!(f(&mut crate::prim::Leaf::new(&mut vm), &[s1, s2]).ok(), Some(crate::Value::TRUE));
        assert!(signal.due());
    }
}
