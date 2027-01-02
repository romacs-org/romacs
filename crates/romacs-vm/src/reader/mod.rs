//! One integer-character grammar for host sources and live Lisp streams.
//! A read is orchestration (`crate::brand`): what it may call Lisp for (a
//! function stream, `\N{NAME}` by name) runs under the permission, and a read
//! without one refuses it. Its entries:
//! - with the permission: `read_next` (the loader), `read_string` and
//!   `read_stream` (`read-from-string' and `read', `prims/read.rs`);
//! - without one, calling no Lisp: `Vm::read_string_unlent`, for leaves
//!   reading Romacs's own constant Lisp;
//! - for callers not yet converted: `Vm::read_source_raw`, a census entry.
use crate::brand::{Gc, Mx, Plain};
use crate::{Form, Result, Value, Vm, data::Object};
mod build;
mod chunk;
mod parse;
pub(crate) use build::numeric_token;
use parse::Input;

/// What a read hands its THEN at once: the datum, with the offsets it began
/// and ended at (None when only whitespace and comments were left); or the
/// error's text, with GNU's `(CONDITION . DATA)` when known.
pub(crate) type Read = std::result::Result<Option<(Value, usize, usize)>, (String, Option<(Value, Value)>)>;

/// The loader's read: the next form of SOURCE, GNU internal text, under the
/// permission (a `\N{NAME}` calls Lisp). THEN consumes it at once; a read
/// that failed says why, and where in SOURCE the form it could not read
/// began.
pub(crate) fn read_next<'b, B: Plain, R: Plain>(m: &mut Mx<'_, 'b, Vm>, gc: Gc<'_, 'b>, source: &[u8], b: B,
    then: impl FnOnce(&mut Vm, B, std::result::Result<Option<(Value, usize, usize)>, (String, usize)>) -> R + Copy + 'static) -> R {
    parse::read_input(m, Some(gc), (Input::Host { text: source, byte: 0 }, None), b,
                      move |vm, b, read: Read, begin| then(vm, b, read.map_err(|(text, _)| (text, begin))))
}

/// Characters START to END of the string rooted at ROOT, read; without the
/// permission, calling no Lisp. THEN consumes it at once.
pub(crate) fn read_string<'b, B: Plain, R: Plain>(m: &mut Mx<'_, 'b, Vm>, gc: Option<Gc<'_, 'b>>, (root, start, end): (usize, usize, usize), b: B,
    then: impl FnOnce(&mut Vm, B, Read) -> R + Copy + 'static) -> R {
    let (byte, unibyte) = m.leaf((root, start), |vm, (root, start)| {
        let stream = vm.mutator.external_roots[root];
        let view = vm.str_view(stream).expect("a string stream");
        let byte = if start == 0 { 0 } else {
            view.bytes.len() - vm.str_view_from(stream, start).expect("a string stream").bytes.len()
        };
        (byte, !view.multibyte)
    });
    parse::read_input(m, gc, (Input::string(root, byte, start..end, unibyte), None), b, move |vm, b, read, _| then(vm, b, read))
}

/// The stream rooted at ROOT read under the permission: a string, a buffer
/// from its point, a marker from its position, or a function called for each
/// character. THEN consumes it at once. With LOCATE, each symbol read is one
/// with position (`read-positioning-symbols`): its offset in the stream, from
/// a buffer's point (lread.c `readchar_offset`).
pub(crate) fn read_stream<'b, B: Plain, R: Plain>(m: &mut Mx<'_, 'b, Vm>, gc: Gc<'_, 'b>, (root, locate): (usize, bool), b: B,
    then: impl FnOnce(&mut Vm, B, Read) -> R + Copy + 'static) -> R {
    let string = m.leaf(root, |vm, root| {
        vm.str_view(vm.mutator.external_roots[root]).map(|view| (view.len(), !view.multibyte))
    });
    let (input, start) = if let Some((end, unibyte)) = string {
        (Input::string(root, 0, 0..end, unibyte), 0)
    } else if let Some((point, unibyte)) = m.leaf((root, locate), build::buffer_stream) {
        (Input::Buffer { root, unibyte, chunk: None }, point)
    } else {
        (Input::Function { root }, 0)
    };
    parse::read_input(m, Some(gc), (input, locate.then_some(start)), b, move |vm, b, read, _| then(vm, b, read))
}

/// A read's datum and condition, rooted for a caller with no permission,
/// which takes them back with `taken` once it holds the VM again.
type Kept = std::result::Result<Option<(usize, usize, usize)>, (String, Option<(usize, usize)>)>;
fn keep(vm: &mut Vm, (): (), read: Read) -> Kept {
    let mut root = |value: Value| { vm.mutator.external_roots.push(value); vm.mutator.external_roots.len() - 1 };
    match read {
        Ok(found) => Ok(found.map(|(value, begin, end)| (root(value), begin, end))),
        Err((text, signal)) => Err((text, signal.map(|(condition, data)| (root(condition), root(data))))),
    }
}
fn taken(vm: &Vm, kept: Kept) -> Read {
    let at = |root: usize| vm.mutator.external_roots[root];
    match kept {
        Ok(found) => Ok(found.map(|(root, begin, end)| (at(root), begin, end))),
        Err((text, signal)) => Err((text, signal.map(|(condition, data)| (at(condition), at(data))))),
    }
}

impl Vm {
    /// One datum of SOURCE, with the UTF-8 byte offset it ended at; None for
    /// only whitespace and comments. For callers not yet converted, each a
    /// census row: it may call Lisp (`\N{NAME}`), which may collect, under the
    /// permission minted here. The value is unrooted: root it to keep it.
    pub(crate) fn read_source_raw(&mut self, source: &str) -> Result<Option<(Value, usize)>> {
        let mark = self.mutator.external_roots.len();
        let kept = crate::threaded::toplevel(self, source, |mut m, gc, source| read_next(&mut m, gc, source.as_bytes(), (), |vm, (), read| {
            read.map_err(|(text, _)| text).map(|found| found.map(|(value, _, end)| { vm.mutator.external_roots.push(value); (vm.mutator.external_roots.len() - 1, end) }))
        }));
        let read = kept.map(|found| found.map(|(root, end)| (self.mutator.external_roots[root], end)));
        self.mutator.external_roots.truncate(mark);
        read
    }
    /// Characters START to END of STRING read without the permission, so
    /// calling no Lisp: no function stream and no `\N{NAME}` by name, which
    /// it refuses. For leaves reading Romacs's own constant Lisp. The values
    /// are unrooted: use them before anything can collect.
    pub(crate) fn read_string_unlent(&mut self, string: Value, start: usize, end: usize) -> Read {
        let mark = self.mutator.external_roots.len();
        self.mutator.external_roots.push(string);
        let kept = crate::brand::without_gc(self, (mark, start, end), |mut m, spec| read_string(&mut m, None, spec, (), keep));
        let read = taken(self, kept);
        self.mutator.external_roots.truncate(mark);
        read
    }

    pub(super) fn source_form(&self, value: Value, depth: usize) -> Result<Form> {
        self.datum_form(value, depth, Datum::Source)
    }
    /// Like `source_form`, but an object with no source spelling becomes
    /// `Form::Object` instead of an error: GNU evaluates the object itself
    /// (src/eval.c `eval_sub`). Object constants own traced roots until every
    /// clone of the form is dropped. These VM-local handles are not persistent.
    pub(super) fn expansion_form(&self, value: Value, depth: usize) -> Result<Form> {
        self.datum_form(value, depth, Datum::Expansion)
    }
    /// Like `expansion_form`, for the datum `eval` evaluates: every
    /// `(quote X)` in it carries X itself, so the form reads and writes the
    /// identical structure (src/eval.c `eval_sub` returns the quoted object).
    pub(super) fn eval_datum_form(&self, value: Value) -> Result<Form> {
        self.datum_form(value, 0, Datum::Eval(0))
    }
    /// VALUE quoted as `eval` quotes it: the identical object.
    pub(super) fn eval_quoted_form(&self, value: Value) -> Form {
        Form::List(vec![Form::Sym("quote".into()), Form::Object(crate::handle::FormObject::new(self, value))])
    }
    fn datum_form(&self, value: Value, depth: usize, mode: Datum) -> Result<Form> {
        self.datum_form_inner(value, depth, mode, Verified::None)
    }

    fn datum_form_inner(&self, value: Value, depth: usize, mode: Datum, verified: Verified) -> Result<Form> {
        // eval.c's SYMBOLP: a symbol with position is a variable or function
        // name while the flag is set, else an object evaluating to itself.
        let value = self.sympos_bare(value);
        // GNU's eval has no nesting limit of its own, only the C stack: a
        // macro's expansion may nest deeper than any source does.
        if depth > SPELLABLE_MAX_DEPTH && !crate::eval_depth::native_stack_room() {
            return Err("source nesting limit exceeded".into());
        }
        if value.tag() == 0 && value != Value::NIL {
            let object = self.object(value)?;
            let Object::Vector(items) = object else { return self.datum_literal(value, object, mode) };
            return self.datum_vector(value, items, depth, mode, verified);
        }
        if value.tag() != 3 {
            return self.datum_atom(value, mode);
        }
        let head = self.cons_pair(value).map_or(Value::NIL, |(head, _)| self.sympos_bare(head));
        if let Some(quoted) = self.eval_object_quote(value, head, mode) {
            return Ok(self.eval_quoted_form(quoted));
        }
        if verified == Verified::None && let Some(datum) = self.quote_datum(value, head) {
            return self.datum_quote(head, datum, depth, mode);
        }
        let mut mode = self.datum_list_mode(head, mode);
        let mut values = vec![];
        let mut tail = value;
        let mut walk = crate::tails::TailWalk::new(value);
        while tail.tag() == 3 {
            let (car, cdr) = self.cons_pair(tail)?;
            values.push(self.datum_form_inner(car, depth + 1, mode, verified)?);
            // `(a . ,x)' reads as (a \, x): what follows is the operand.
            if let Datum::Eval(level) = mode && level > 0 && values.len() > 1 && self.datum_comma(car) {
                mode = Datum::Eval(level - 1);
            }
            tail = cdr;
            if walk.cycle(tail) { return Err("circular source list".into()); }
        }
        if tail == Value::NIL {
            Ok(Form::List(values))
        } else {
            // A dotted vector tail shifts element depth by +1 relative to `spellable`,
            // so re-verify any non-nil tail at its own depth.
            let tail = self.datum_form_inner(tail, depth + 1, mode, Verified::None)?;
            Ok(Form::Dotted(values, Box::new(tail)))
        }
    }

    fn datum_quote(&self, head: Value, datum: Value, depth: usize, mode: Datum) -> Result<Form> {
        let head_form = self.datum_form_inner(head, depth + 1, mode, Verified::None)?;
        let body_form = if self.spellable(datum, depth + 1, false) {
            self.datum_form_inner(datum, depth + 1, mode, Verified::Tree)?
        } else {
            Form::Object(crate::handle::FormObject::new(self, datum))
        };
        Ok(Form::List(vec![head_form, body_form]))
    }

    fn datum_vector(&self, value: Value, items: &[Value], depth: usize, mode: Datum, verified: Verified) -> Result<Form> {
        let child_verified = if mode == Datum::Eval(0) {
            // Self-evaluating, `eval' returns the vector itself, positions kept.
            if verified != Verified::TreeAndPositions && !self.spellable(value, depth, true) {
                return Ok(Form::Object(crate::handle::FormObject::new(self, value)));
            }
            Verified::TreeAndPositions
        } else {
            verified
        };
        items.iter().map(|v| self.datum_form_inner(*v, depth + 1, mode, child_verified)).collect::<Result<_>>().map(Form::Vector)
    }

    fn datum_atom(&self, value: Value, mode: Datum) -> Result<Form> {
        if value == Value::NIL || value == Value::TRUE {
            return Ok(Form::Sym(if value == Value::NIL { "nil" } else { "t" }.into()));
        }
        match value.tag() {
            1 => Ok(Form::Int(value.as_integer()?)),
            7 => {
                let slot = value.index(7)? - 1;
                Ok(if let Some(id) = self.slots.identity(slot) {
                    Form::Generated(id)
                } else {
                    Form::Sym(self.symbol_names[slot].clone())
                })
            }
            // Closures and primitives: function objects with no spelling.
            4 | 6 if mode != Datum::Source => Ok(Form::Object(crate::handle::FormObject::new(self, value))),
            _ => Err("source datum required".into()),
        }
    }

    /// A non-vector heap literal. Only source strings can become constants
    /// by content: evaluation and expansion must retain mutable objects.
    fn datum_literal(&self, value: Value, object: &Object, mode: Datum) -> Result<Form> {
        let retained = || Form::Object(crate::handle::FormObject::new(self, value));
        match object {
            Object::Float(n) => Ok(Form::Float(*n)),
            _ if mode != Datum::Source => Ok(retained()),
            Object::Bignum(_)
            | Object::Record(_)
            | Object::BoolVector(_)
            | Object::HashTable(_)
            | Object::CharTable(_)
            | Object::SubCharTable(_)
            | Object::RawString(_) => Ok(retained()),
            Object::Bytes(bytes) => Ok(Form::Bytes(bytes.clone())),
            Object::String(s) if !s.properties.is_empty() => Ok(retained()),
            Object::String(s) if !s.is_multibyte() && s.bytes().is_ascii() => {
                Ok(Form::Bytes(s.bytes().to_vec()))
            }
            Object::String(s) if !s.is_multibyte() => Ok(retained()),
            Object::String(_) => Ok(Form::String(
                String::from_utf8(self.string_bytes(value)?).map_err(|e| e.to_string())?,
            )),
            _ => Err("source datum required".into()),
        }
    }

    fn datum_symbol_is(&self, name: &str, value: Value) -> bool {
        self.names.get(name).is_some_and(|&slot| value == Value::reference(slot + 1, 7))
    }

    fn datum_comma(&self, value: Value) -> bool {
        self.datum_symbol_is(",", value) || self.datum_symbol_is(",@", value)
    }

    /// Inside a backquote template a quote may hold its commas.
    /// A comma's operand is evaluated again.
    fn datum_list_mode(&self, head: Value, mode: Datum) -> Datum {
        match mode {
            Datum::Eval(level) if self.datum_symbol_is("`", head) => Datum::Eval(level + 1),
            Datum::Eval(level) if level > 0 && self.datum_comma(head) => Datum::Eval(level - 1),
            mode => mode,
        }
    }

    /// Outside a backquote template, `eval` preserves a quoted object's identity.
    fn eval_object_quote(&self, value: Value, head: Value, mode: Datum) -> Option<Value> {
        if mode == Datum::Eval(0)
            && self.datum_symbol_is("quote", head)
            && let Ok((_, rest)) = self.cons_pair(value)
            && let Ok((quoted, Value::NIL)) = self.cons_pair(rest)
            && (quoted.tag() == 3 || (quoted.tag() == 0 && quoted != Value::NIL))
        {
            Some(quoted)
        } else {
            None
        }
    }

    /// A proper `(quote DATUM)` form whose head is the interned `quote` symbol.
    fn quote_datum(&self, value: Value, head: Value) -> Option<Value> {
        let (_, rest) = self.cons_pair(value).ok()?;
        let slot = head.index_if(7)?.checked_sub(1)?;
        if self.symbol_names[slot] == "quote"
            && self.slots.identity(slot).is_none()
            && !self.reclaimable(slot)
            && let Ok((datum, Value::NIL)) = self.cons_pair(rest)
        {
            Some(datum)
        } else {
            None
        }
    }

    /// Whether VALUE has a tree spelling for `datum_form`: no cons or vector
    /// within it contains itself, nesting stays in its limit and, with
    /// POSITIONS, it holds no symbol with position.
    fn spellable(&self, value: Value, depth: usize, positions: bool) -> bool {
        let mut state = SpellState {
            nodes: crate::HashMap::default(),
            reopened: crate::HashSet::default(),
            reopened_log: Vec::new(),
            reopened_safe: crate::HashSet::default(),
            positions,
        };
        self.spell_node(value, depth, &mut state).is_some()
    }

    fn spell_cached(&self, value: Value, depth: usize, state: &mut SpellState) -> CachedHeight {
        let Some(&entry) = state.nodes.get(&value.0) else { return CachedHeight::Miss };
        if entry == SPELL_OPEN || depth + usize::from(entry) > SPELLABLE_MAX_DEPTH {
            return CachedHeight::Unspellable;
        }
        if !state.reopened.is_empty() && self.reaches_reopened(value, state) {
            return CachedHeight::Unspellable;
        }
        CachedHeight::Height(entry)
    }

    fn spell_node(&self, value: Value, depth: usize, state: &mut SpellState) -> Option<u16> {
        if depth > SPELLABLE_MAX_DEPTH || (state.positions && self.symbol_with_pos(value).is_some()) {
            return None;
        }
        if value.tag() == 3 {
            return self.spell_cons(value, depth, state);
        }
        if let Some(Object::Vector(items)) = self.object_if(value) {
            return self.spell_vector(value, items, depth, state);
        }
        Some(0)
    }

    fn spell_vector(&self, value: Value, items: &[Value], depth: usize, state: &mut SpellState) -> Option<u16> {
        match self.spell_cached(value, depth, state) {
            CachedHeight::Height(h) => return Some(h),
            CachedHeight::Unspellable => return None,
            CachedHeight::Miss => {}
        }
        state.nodes.insert(value.0, SPELL_OPEN);
        let mut height = 0u16;
        for &item in items {
            let child = self.spell_node(item, depth + 1, state)?;
            height = height.max(child + 1);
        }
        state.nodes.insert(value.0, height);
        Some(height)
    }

    fn open_spine_key(key: u64, depth: usize, state: &mut SpellState) -> bool {
        let prev = state.nodes.insert(key, SPELL_OPEN);
        if prev.is_some_and(|h| h == SPELL_OPEN || depth + usize::from(h) > SPELLABLE_MAX_DEPTH) {
            return false;
        }
        if prev.is_some() {
            state.reopened.insert(key);
            state.reopened_log.push(key);
        }
        true
    }

    fn spell_cons(&self, value: Value, depth: usize, state: &mut SpellState) -> Option<u16> {
        match self.spell_cached(value, depth, state) {
            CachedHeight::Height(h) => return Some(h),
            CachedHeight::Unspellable => return None,
            CachedHeight::Miss => {}
        }
        let reopened_mark = state.reopened_log.len();
        let mut spine = Vec::new();
        let mut cars = Vec::new();
        let mut tail = value;
        while tail.tag() == 3 {
            if !Self::open_spine_key(tail.0, depth, state) {
                return None;
            }
            spine.push(tail.0);
            let Ok((car, cdr)) = self.cons_pair(tail) else { break };
            cars.push(car);
            tail = cdr;
        }
        let tail_vec = if let Some(Object::Vector(items)) = self.object_if(tail) {
            if !Self::open_spine_key(tail.0, depth, state) {
                return None;
            }
            Some((tail.0, items.as_slice()))
        } else {
            None
        };
        if state.reopened_log.len() > reopened_mark && !state.reopened_safe.is_empty() {
            state.reopened_safe = crate::HashSet::default();
        }
        let parts = ConsSpine { spine, cars, tail, tail_vec };
        let height = self.finish_spell_cons(value, depth, state, &parts)?;
        for key in state.reopened_log.drain(reopened_mark..) {
            state.reopened.remove(&key);
        }
        Some(height)
    }

    fn finish_spell_cons(&self, value: Value, depth: usize, state: &mut SpellState, parts: &ConsSpine<'_>) -> Option<u16> {
        let mut car_heights = Vec::with_capacity(parts.cars.len());
        for &car in &parts.cars {
            car_heights.push(self.spell_node(car, depth + 1, state)?);
        }
        let mut height = if let Some((vec_key, items)) = parts.tail_vec {
            let mut vec_h = 0u16;
            for &item in items {
                vec_h = vec_h.max(self.spell_node(item, depth + 1, state)? + 1);
            }
            state.nodes.insert(vec_key, vec_h);
            vec_h
        } else if parts.tail != value {
            self.spell_node(parts.tail, depth + 1, state)? + 1
        } else {
            0
        };
        if let Some(&broken) = parts.spine.get(car_heights.len()) {
            state.nodes.insert(broken, 0);
        }
        for (&key, &car_h) in parts.spine[..car_heights.len()].iter().rev().zip(car_heights.iter().rev()) {
            height = height.max(car_h + 1);
            state.nodes.insert(key, height);
        }
        Some(height)
    }

    /// Whether memoized ROOT can reach any currently reopened spine key.
    fn reaches_reopened(&self, root: Value, state: &mut SpellState) -> bool {
        if state.reopened_safe.contains(&root.0) {
            return false;
        }
        let mut pending = vec![root];
        while let Some(v) = pending.pop() {
            if state.reopened.contains(&v.0) {
                return true;
            }
            if !state.reopened_safe.insert(v.0) {
                continue;
            }
            if v.tag() == 3 {
                if let Ok((car, cdr)) = self.cons_pair(v) {
                    pending.push(car);
                    pending.push(cdr);
                }
            } else if let Some(Object::Vector(items)) = self.object_if(v) {
                pending.extend_from_slice(items);
            }
        }
        false
    }
    /// Compile source as one progn for readable IR inspection, without executing.
    /// Source-file eval still executes top-level forms sequentially.
    ///
    /// # Errors
    ///
    /// Returns the reader or compiler error if a form cannot be read or compiled.
    pub fn compile_source(&mut self, source: &str) -> Result<usize> {
        let form = self.source_progn(source)?;
        // REENTRY(compile, held): an open compiler builder holds collection
        self.compile(&form)
    }
    pub(super) fn request_source_ir(&mut self, source: &str) -> Result<String> {
        let outcome = (|| {
            let form = self.source_progn(source)?;
            // REENTRY(compile_request, held): an open compiler builder holds collection
            let (id, _) = self.compile_request(&form)?;
            self.dump_ir(id)
        })();
        // REENTRY(finish_request, collector): no Values outstanding
        self.finish_request(outcome.as_ref().map(|_| Value::NIL).map_err(Clone::clone))?;
        outcome
    }
    fn source_progn(&mut self, mut source: &str) -> Result<Form> {
        let mut forms = vec![Form::Sym("progn".into())];
        // REENTRY(read_source_raw, clean): only the source text, which is plain
        while let Some((value, used)) = self.read_source_raw(source)? {
            forms.push(self.source_form(value, 0)?);
            source = &source[used..];
        }
        Ok(Form::List(forms))
    }
    /// Evaluate a UTF-8 source file sequentially in this persistent strand. No
    /// reader Values survive an executor safepoint: the compiler roots literals.
    ///
    /// This call may mark/compact even after a short request or error.
    /// Only the returned `Value` is rewritten for the caller. Other raw heap
    /// `Value`s held by the caller must not be reused after this call. Short
    /// requests previously rarely collected; that was not a lifetime guarantee.
    /// Use `compile` and `execute_rooted` with mutable roots to retain such values.
    pub(crate) fn eval_source_raw(&mut self, source: &str) -> Result<Value> {
        let outcome = self.eval_source_inner(source);
        // REENTRY(finish_request, collector): the request's result is its root
        self.finish_request(outcome)
    }
    fn eval_source_inner(&mut self, source: &str) -> Result<Value> {
        if let Some(f) = self.cached_submission(source) {
            // REENTRY(execute_raw, clean): a cached submission, nothing held
            return self.execute_raw(f);
        }
        // The last form's value is rooted across reading the next one, which
        // can call Lisp (a `\N{NAME}' character).
        let last = self.root_frame(&[Value::NIL]);
        let outcome = self.eval_source_forms(source, &last);
        let [value] = self.release_frame(last);
        outcome.map(|()| value)
    }
    fn eval_source_forms(&mut self, mut source: &str, last: &crate::gc::RootFrame) -> Result<()> {
        // REENTRY(read_source_raw, rooted): the last value is a frame; the source is plain text
        while let Some((value, used)) = self.read_source_raw(source)? {
            let form = self.source_form(value, 0)?;
            // REENTRY(cached_source_form, held): an open compiler builder holds collection
            let function = self.cached_source_form(&source[..used], &form)?;
            // REENTRY(execute_raw, rooted): the last value is a frame; the form's objects are rooted
            let result = self.execute_raw(function)?;
            self.set_rooted(last, 0, result);
            source = &source[used..];
        }
        Ok(())
    }
}

const SPELLABLE_MAX_DEPTH: usize = 256;
const SPELL_OPEN: u16 = u16::MAX;

/// What a datum becomes source for: compiler source, a macro expansion
/// (objects with no spelling carried as themselves) or `eval`'s datum
/// (quoted structure carried as itself too, outside backquote templates;
/// the level is the backquote nesting).
#[derive(Clone, Copy, PartialEq, Eq)]
enum Datum { Source, Expansion, Eval(u32) }

/// Subtree spellability already established by an enclosing `spellable` pass.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Verified {
    None,
    Tree,
    TreeAndPositions,
}

#[derive(Clone, Copy)]
enum CachedHeight {
    Miss,
    Unspellable,
    Height(u16),
}

struct SpellState {
    /// `SPELL_OPEN` while on the active DFS stack; finished nodes hold their
    /// max subtree height (`<= SPELLABLE_MAX_DEPTH`).
    nodes: crate::HashMap<u64, u16>,
    /// Currently open spine/tail keys that were previously finished in `nodes`.
    reopened: crate::HashSet<u64>,
    /// Insertion log for LIFO removal from `reopened` when a spine finishes.
    reopened_log: Vec<u64>,
    /// Nodes already proved not to reach any key in `reopened`; cleared only
    /// when a new key is inserted into `reopened`.
    reopened_safe: crate::HashSet<u64>,
    positions: bool,
}

struct ConsSpine<'a> {
    spine: Vec<u64>,
    cars: Vec<Value>,
    tail: Value,
    tail_vec: Option<(u64, &'a [Value])>,
}
