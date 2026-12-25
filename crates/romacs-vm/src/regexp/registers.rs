//! Match registers, Lisp match data and string or buffer slices.
use super::{Fault, MatchState, SearchResult, fixnum, search};
use crate::{HashSet, Value, Vm, data::Object, prim, tails::TailEnd, text_access::TextRef};

/// How the byte offsets of a match, from 0, become Lisp's positions.
#[derive(Clone, Copy)]
pub(super) enum Offsets {
    /// Each byte is a character, the first at this position.
    Bytes(usize),
    /// Counted in this string, from a byte by the match and its character.
    String(Value, (usize, usize)),
    /// Counted in the buffer at this index.
    Buffer(usize),
}

impl Offsets {
    /// Those in TEXT, the buffer at INDEX.
    #[inline]
    pub(super) fn of_buffer(index: usize, text: TextRef<'_>) -> Self {
        if !text.multibyte() || text.store_text().is_ascii() { Self::Bytes(1) } else { Self::Buffer(index) }
    }
}

/// `set-match-data` can store a negative end in a native register.
/// Recover the signed Lisp position before arithmetic or clipping.
pub(crate) fn register_position(register: usize) -> i64 {
    (register as u64).cast_signed()
}

/// A match position is signed even where an error reports it verbatim.
pub(crate) fn register_value(word: usize) -> crate::Result<Value> {
    Value::integer(register_position(word))
}

fn position_word(position: i64) -> usize {
    let bits = position.cast_unsigned();
    // On a narrow host each register carries one native word.
    usize::try_from(bits).unwrap_or_else(|_| crate::repr::low_word(bits) as usize)
}

impl MatchState {
    fn move_positions(&mut self, move_pair: impl Fn(i64, i64) -> (i64, i64)) {
        for (start, end) in self.groups.iter_mut().flatten() {
            let (a, b) = move_pair(register_position(*start), register_position(*end));
            (*start, *end) = (position_word(a), position_word(b));
        }
    }

    /// search.c `update_search_regs`: OLDSTART..OLDEND became OLDSTART..NEWEND.
    /// Registers inside the old text go to OLDSTART, those after it shift
    /// with it, whatever the last match searched. A start at OLDSTART stays
    /// and an end at OLDEND moves, so a group the change touches encloses
    /// the new text (an empty change is an insertion at both).
    pub(crate) fn update_search_regs(&mut self, oldstart: i64, oldend: i64, newend: i64) {
        let change = newend - oldend;
        let start_moved = |at: i64| if at <= oldstart { at } else if at >= oldend { at + change } else { oldstart };
        let end_moved = |at: i64| if at >= oldend { at + change } else if at > oldstart { oldstart } else { at };
        self.move_positions(|start, end| (start_moved(start), end_moved(end)));
    }

    pub(crate) fn translate(&mut self, delta: i64) {
        if self.succeeded {
            let shifted = |at: i64| at.wrapping_add(delta).max(0);
            self.move_positions(|start, end| (shifted(start), shifted(end)));
        }
    }

    pub(crate) fn group(&self, n: usize) -> Option<(usize, usize)> {
        self.groups.get(n).copied().flatten()
    }

    /// `match-beginning' (or with END `match-end') of N on the threaded
    /// path: a fixnum N >= 0 after a successful search reads its register;
    /// anything else is UNBOUND, for the primitive and its errors.
    pub(crate) fn limit_kernel(&self, n: Value, end: bool) -> Value {
        let Some(n) = n.index_value() else { return Value::UNBOUND };
        if !self.succeeded {
            return Value::UNBOUND;
        }
        match self.group(n) {
            Some((start, stop)) => Value::fixnum(register_position(if end { stop } else { start })).unwrap_or(Value::UNBOUND),
            None => Value::NIL,
        }
    }
    pub(super) fn checked_group(&self, v: Value) -> SearchResult<Option<(usize, usize)>> {
        let n = fixnum(v)?;
        if n < 0 {
            return Err(Fault::Signal(
                "args-out-of-range",
                vec![v, Value::integer(0)?],
            ));
        }
        if !self.succeeded {
            return Err(Fault::Text(
                "error",
                "No match data, because no search succeeded".into(),
            ));
        }
        Ok(self.group(position_word(n)))
    }
}

impl Vm {
    pub(crate) fn regexp_set_match_data(&mut self, list: Value, reseat: Value) -> std::result::Result<Value, prim::Fault> {
        use prim::Fault;
        if list != Value::NIL && list.tag() != 3 {
            return Err(Fault::Wrong("listp", list));
        }
        let buffer_slot = self.names["#:vm2-match-buffer"];
        self.set_var(buffer_slot, Value::NIL);
        // Validate the entire list before updating any registers. No Lisp
        // runs while we read pairs and detach their markers in order.
        let pairs = match self.gnu_tails(list) {
            TailEnd::Proper(n) => n / 2,
            TailEnd::Dotted(tail) => return Err(Fault::Wrong("listp", tail)),
            TailEnd::Circular(_) => return Err(Fault::Circular(list)),
        };
        let state = &mut self.mutator.regexp;
        state.succeeded = true;
        state.groups.resize(state.groups.len().max(pairs), None);
        let mut tail = list;
        let mut i = 0;
        while tail != Value::NIL {
            let (from, next) = self.cons_pair(tail).map_err(Fault::Error)?;
            if matches!(self.object_if(from), Some(Object::Buffer(_) | Object::ByteBuffer(_))) {
                self.set_var(buffer_slot, from);
                break;
            }
            if next == Value::NIL { break; }
            let (end, rest) = self.cons_pair(next).map_err(Fault::Error)?;
            if from == Value::NIL {
                self.mutator.regexp.groups[i] = None;
            } else {
                if let Some(Object::Marker(m)) = self.object_if(from)
                    && m.buffer != Value::NIL { self.set_var(buffer_slot, m.buffer); }
                let a = self.regexp_match_position(from)?;
                self.regexp_reseat(tail, from, reseat)?;
                let b = self.regexp_match_position(end)?;
                self.mutator.regexp.groups[i] = (a >= 0).then_some((position_word(a), position_word(b)));
                self.regexp_reseat(next, end, reseat)?;
            }
            tail = rest;
            i += 1;
        }
        self.mutator.regexp.groups[i..].fill(None);
        Ok(Value::NIL)
    }
    fn regexp_match_position(&self, value: Value) -> std::result::Result<i64, prim::Fault> {
        if let Some(Object::Marker(marker)) = self.object_if(value) {
            return Ok(self.attached_position(marker).map_err(prim::Fault::Error)?.unwrap_or(0));
        }
        value.integer_value().ok_or_else(|| prim::Fault::Wrong("integer-or-marker-p", value))
    }
    fn regexp_reseat(&mut self, cell: Value, value: Value, reseat: Value) -> std::result::Result<(), prim::Fault> {
        if reseat != Value::NIL && matches!(self.object_if(value), Some(Object::Marker(_))) {
            if Self::image_value(cell) { return Err(prim::Fault::Error("Attempt to modify read-only object".into())); }
            self.set_marker_object(value, Value::NIL, Value::NIL).map_err(prim::Fault::Error)?;
            self.conses.set_car(cell.index(3).map_err(prim::Fault::Error)?, Value::NIL);
        }
        Ok(())
    }
    /// Publish the match with GROUPS, byte offsets that OFFSETS places, and
    /// its rooted BUFFER, nil for a string, together.
    #[inline]
    pub(super) fn regexp_publish(&mut self, buffer: Value, offsets: Offsets, groups: impl Iterator<Item = Option<(usize, usize)>>) -> SearchResult<()> {
        let first = if let Offsets::Bytes(first) = offsets { first } else { 0 };
        let state = &mut self.mutator.regexp;
        state.succeeded = true;
        state.groups.clear();
        // Most often one: a loop costs less than `extend`.
        for group in groups { state.groups.push(group.map(|(start, end)| (start + first, end + first))); }
        let slot = self.search_slots().match_buffer;
        // Most matches are in the buffer of the last.
        if self.var(slot) != buffer { self.set_var(slot, buffer); }
        if let Offsets::Bytes(_) = offsets { Ok(()) } else { self.place_match(offsets) }
    }
    /// The byte offsets published, as positions.
    #[inline(never)]
    fn place_match(&mut self, offsets: Offsets) -> SearchResult<()> {
        match offsets {
            Offsets::Bytes(_) => Ok(()),
            Offsets::Buffer(index) => search::place_buffer_registers(TextRef::of(&self.objects[index])?, &mut self.mutator.regexp.groups),
            Offsets::String(string, near) => {
                let mut groups = std::mem::take(&mut self.mutator.regexp.groups);
                search::place_registers(&mut groups, search::string_positions(self.regexp_subject(string)?, near));
                self.mutator.regexp.groups = groups;
                Ok(())
            }
        }
    }

    pub(super) fn regexp_match_string(&mut self, group: Value, string: Value) -> SearchResult<Value> {
        let Some((a, b)) = self.mutator.regexp.checked_group(group)? else {
            return Ok(Value::NIL);
        };
        // Copy the complete outgoing object (including annotations) before any
        // allocation. Never retain a borrowed string or a movable object index.
        let object = if string == Value::NIL {
            self.matched_buffer_text(a, b)?
        } else {
            let source = self.array_source(string).ok_or_else(|| Fault::Wrong("arrayp", string))?;
            let bound = |word| search::string_offset(register_position(word), source.len());
            let span = bound(a).zip(bound(b)).filter(|&(start, end)| start <= end);
            let Some((start, end)) = span else {
                return Err(Fault::Signal(
                    "args-out-of-range",
                    vec![string, register_value(a)?, register_value(b)?],
                ));
            };
            let copied = source.copy(start..end);
            self.copied(copied)
        };
        Ok(self.allocate_object(object))
    }

    fn matched_buffer_text(&mut self, a: usize, b: usize) -> SearchResult<Object> {
        let index = self.buffer_index()?;
        let fail = || {
            Fault::Signal(
                "args-out-of-range",
                vec![
                    self.buffer_cell(),
                    Value::expect_fixnum(register_position(a)),
                    Value::expect_fixnum(register_position(b)),
                ],
            )
        };
        let range = self.text_at(index)?.accessible_span(register_position(a), register_position(b))
            .map_err(|_| fail())?;
        self.text_substring_object(index, range, true).map_err(Fault::from)
    }

    /// `Fmatch_data (Qnil, Qnil, Qnil)` for `save_match_data_load` (autoload.rs).
    pub(crate) fn regexp_match_data_saved(&mut self) -> Option<Value> {
        self.regexp_match_data(Value::NIL, Value::NIL, Value::NIL).ok()
    }
    pub(super) fn regexp_match_data(
        &mut self,
        integers: Value,
        reuse: Value,
        reseat: Value,
    ) -> SearchResult<Value> {
        if !self.mutator.regexp.succeeded {
            return Ok(Value::NIL);
        }
        let groups = &self.mutator.regexp.groups;
        let len = groups.iter().rposition(Option::is_some).map_or(0, |i| i + 1);
        let buffer_slot = self.names["#:vm2-match-buffer"];
        let buffer = self.var(buffer_slot);
        let markers = integers == Value::NIL && buffer != Value::NIL
            && !matches!(self.object_if(buffer), Some(Object::ByteBuffer(_)));
        let include_buffer = buffer != Value::NIL && integers != Value::NIL;
        let mut values = Vec::with_capacity(len * 2 + usize::from(include_buffer));
        // Creating a marker allocates, but runs no Lisp. Read each register
        // by value and fetch the buffer from its root after allocating.
        for index in 0..len {
            let group = self.mutator.regexp.groups[index];
            for position in [group.map(|p| p.0), group.map(|p| p.1)] {
                values.push(match position {
                    None => Value::NIL,
                    Some(p) if markers => self.match_marker(p, buffer_slot)?,
                    Some(p) => register_value(p)?,
                });
            }
        }
        if include_buffer {
            values.push(self.var(buffer_slot));
        }
        if reuse.tag() == 3 {
            self.reuse_match_list(reuse, reseat, &values)
        } else {
            Ok(self.list_value(&values))
        }
    }

    fn match_marker(&mut self, position: usize, buffer_slot: usize) -> SearchResult<Value> {
        let marker = self.allocate_object(crate::buffer::detached_marker(romacs_store::Bias::Left));
        Ok(self.set_marker_object(marker, register_value(position)?, self.var(buffer_slot))?)
    }

    /// Overwrite a nonempty reuse list, checking and reseating each cell
    /// before touching the next. GNU retains any excess cells with nil cars.
    fn reuse_match_list(&mut self, reuse: Value, reseat: Value, values: &[Value]) -> SearchResult<Value> {
        let mut tail = reuse;
        let mut i = 0;
        let mut seen = HashSet::default();
        let last = loop {
            if !seen.insert(tail.0) {
                return Err(Fault::Text(
                    "error",
                    "Circular match-data reuse list".into(),
                ));
            }
            if Self::image_value(tail) {
                return Err(Fault::Text(
                    "error",
                    "Attempt to modify read-only object".into(),
                ));
            }
            let index = tail.index(3)?;
            let (old, next) = self.conses[index];
            if reseat != Value::NIL && matches!(self.object_if(old), Some(Object::Marker(_))) {
                self.set_marker_object(old, Value::NIL, Value::NIL)?;
            }
            self.conses.set_car(index, values.get(i).copied().unwrap_or(Value::NIL));
            i += 1;
            if next.tag() != 3 { break index; }
            tail = next;
        };
        if i < values.len() {
            let rest = self.list_value(&values[i..]);
            self.conses.set_cdr(last, rest);
        }
        Ok(reuse)
    }
}
