//! Text property lookup, range validation, hooks, undo and installation.
mod face_prop;

use super::{plan::{Change, Region}, PropertyEdit, PropertyPlan};
use face_prop::{FaceInstall, PreparedInstall};
use crate::{
    annotations::{Place, PropertyText, key_boundary}, coordinates::{ByteOffset, CharOffset}, data::{self, Conses, Object}, prim::{Fault, Out},
    properties::{Key, Plist}, store_val::StorePool, tails::TailWalk, HashSet, Known, Value, Vm,
};
use std::ops::Range;

impl PropertyText<'_> {
    fn first_unlike(self, pool: &StorePool, range: Range<ByteOffset>, key: Key, value: Option<Value>) -> Option<ByteOffset> {
        if range.is_empty() { return None; }
        let Some(runs) = self.runs().filter(|r| !r.is_empty()) else { return value.is_some().then_some(range.start); };
        let sk = crate::store_val::store_key(key);
        runs.prop_unlike_by(romacs_store::Dir::Forward, range.start.0..range.end.0, sk, |p| p.map(|x| pool.resolve(&x.value)) == value).map(ByteOffset)
    }
}

impl Object {
    fn apply_prop_set(
        &mut self,
        bytes: Range<usize>,
        set: romacs_store::PropSet<crate::store_val::StoreVal>,
        uninterned: bool,
    ) {
        match self {
            Self::Buffer(b) => { b.prop_set(bytes, set, uninterned); }
            Self::ByteBuffer(b) => b.prop_set(bytes, set, uninterned),
            Self::String(s) | Self::RawString(s) => {
                let len = s.bytes().len();
                s.properties.set_props(len, bytes, set, uninterned);
            }
            _ => unreachable!(),
        }
    }

    fn apply_prop_remove(&mut self, bytes: Range<usize>, keys: &[Key]) {
        use crate::store_val::store_key;
        let many;
        let slice: &[_] = match keys {
            [key] => &[store_key(*key)],
            keys => {
                many = keys.iter().copied().map(store_key).collect::<Vec<_>>();
                &many
            }
        };
        match self {
            Self::Buffer(b) => { b.prop_remove(bytes, slice); }
            Self::ByteBuffer(b) => b.prop_remove(bytes, slice),
            Self::String(s) | Self::RawString(s) => s.properties.remove_keys(bytes, slice),
            _ => unreachable!(),
        }
    }

    fn apply_prop_put(
        &mut self,
        bytes: Range<usize>,
        pairs: &[(romacs_store::Key, crate::store_val::StoreVal, romacs_store::Typed)],
        uninterned: bool,
    ) {
        match self {
            Self::Buffer(b) => { b.prop_put(bytes, pairs, uninterned); }
            Self::ByteBuffer(b) => b.prop_put(bytes, pairs, uninterned),
            Self::String(s) | Self::RawString(s) => {
                let len = s.bytes().len();
                s.properties.put_pairs(len, bytes, pairs, uninterned);
            }
            _ => unreachable!(),
        }
    }
}

impl PropertyEdit {
    /// Add and Set validate pairs before the range and keys. A lone atom
    /// means (ATOM nil). A dotted tail after a complete pair is ignored.
    fn plist_pairs(&self, conses: Conses<'_>) -> Result<Vec<(Value, Value)>, Fault> {
        let plist = match *self {
            Self::Add(list) | Self::Set(list) => list,
            Self::Put(..) | Self::Remove(_) | Self::Face { .. } => return Ok(Vec::new()),
        };
        let mut pairs = Vec::new();
        let mut seen = HashSet::default();
        let mut tail = plist;
        while let Some((key, rest)) = conses.pair_if(tail) {
            if !seen.insert(tail.0) { return Err(Fault::Circular(plist)); }
            let (value, next) = conses.pair_if(rest)
                .ok_or_else(|| Fault::Error("Odd length text property list".into()))?;
            pairs.push((key, value));
            tail = next;
        }
        if pairs.is_empty() && plist != Value::NIL {
            pairs.push((plist, Value::NIL));
        }
        Ok(pairs)
    }
}

impl Conses<'_> {
    /// Edit-time textget skips non-pair entries and stops at the first
    /// matching entry. Its aliases allow a dotted end and report a cycle
    /// at the detecting tail, unless a hit already ended the walk.
    fn visit_text_aliases(
        self, alist: Value, property: Key, mut visit: impl FnMut(Key) -> Option<Value>,
    ) -> Result<Option<Value>, Fault> {
        let entry = self.find_in_list(alist, |entry| {
            self.pair_if(entry).is_some_and(|(key, _)| key == property.symbol())
        })?;
        let Some(entry) = entry else { return Ok(None) };
        let (_, mut tail) = self.pair(entry).map_err(Fault::Error)?;
        let mut walk = TailWalk::new(tail);
        while let Some((alias, next)) = self.pair_if(tail) {
            if let Some(hit) = Key::of(alias).and_then(&mut visit) { return Ok(Some(hit)); }
            walk.checked_step(next)?;
            tail = next;
        }
        Ok(None)
    }

    /// Keep every run boundary on malformed input so textget can report
    /// the fault if it needs the aliases.
    fn textget_keys(self, aliases: Value, properties: &[Key]) -> Option<Vec<Key>> {
        let mut keys = vec![Key::CATEGORY];
        for &property in properties {
            keys.push(property);
            self.visit_text_aliases(aliases, property, |alias| {
                keys.push(alias);
                None
            }).ok()?;
        }
        Some(keys)
    }
}

impl Vm {
    pub(super) fn runs_get_property(&self, object: Value, at: ByteOffset, key: Key) -> Option<Value> {
        Place::at(self.object_prop_runs(object), &self.store_pool, at).property(key)
    }

    /// The pending change of a property primitive: what textprop.c's
    /// `add_text_properties_1` (Add, Put), `set_text_properties` (Set) and
    /// `Fremove_text_properties` / `Fremove_list_of_text_properties` (Remove)
    /// would do to OBJECT's START..END, or None when GNU returns nil before
    /// touching the buffer. With FORCE, the change hooks have already run
    /// and the plan stands even when nothing differs any more.
    pub(crate) fn property_plan(
        &mut self,
        edit: &PropertyEdit,
        start: Value,
        end: Value,
        object: Value,
        force: bool,
    ) -> Result<Option<PropertyPlan>, Fault> {
        let object = self.property_query_object(object)?;
        // validate_plist comes before the range.
        let plist = edit.plist_pairs(self.conses())?;
        let nothing = match edit {
            PropertyEdit::Add(_) => plist.is_empty(),
            PropertyEdit::Remove(names) => names.is_empty(),
            _ => false,
        };
        if nothing && !force { return Ok(None); }
        let Some(region) = self.text_property_region(start, end, object)? else { return Ok(None) };
        let text = self.property_text(object)?;
        region.plan(object, edit, &plist, force, |range, key, value| {
            text.first_unlike(&self.store_pool, range, key, value)
        })
    }

    /// EDIT over BYTES of BUFFER whatever its restriction, with no change
    /// hooks: how a buffer's owner (a terminal) decorates its own text, as
    /// it edits that text in full-buffer coordinates.
    pub(crate) fn property_plan_whole(
        &mut self,
        edit: &PropertyEdit,
        buffer: Value,
        bytes: Range<ByteOffset>,
    ) -> Result<Option<PropertyPlan>, Fault> {
        let plist = edit.plist_pairs(self.conses())?;
        let Some(Object::Buffer(text)) = self.object_if(buffer) else { return Err(Fault::Wrong("bufferp", buffer)) };
        if bytes.is_empty() || bytes.end > ByteOffset(text.len_bytes()) {
            return Ok(None);
        }
        let char_of = |at| text.char_of_byte(at).map(CharOffset::position).map_err(Fault::Error);
        let chars = (char_of(bytes.start)?, char_of(bytes.end)?);
        let region = Region::buffer(bytes, chars, text.has_intervals());
        let text = PropertyText::Buffer(crate::text_access::TextRef::Multibyte(text));
        region.plan(buffer, edit, &plist, false, |range, key, value| {
            text.first_unlike(&self.store_pool, range, key, value)
        })
    }

    /// `modify_text_properties`' tail for BUFFER, after its hooks: with HOOKS
    /// (modification hooks not inhibited) deactivate-mark is set; then the
    /// first-change entry and the modification count.
    pub(crate) fn property_modify_tail(&mut self, buffer: Value, hooks: bool) -> Result<(), Fault> {
        let current = self.buffer_cell();
        self.set_buffer_cell(buffer);
        let result = (|| -> Result<(), Fault> {
            if hooks {
                self.mark_deactivated()?;
            }
            if !self.buffer_state(buffer).map_err(Fault::Error)?.modified() {
                self.record_first_change().map_err(Fault::Error)?;
            }
            self.buffer_state_mut(buffer).map_err(Fault::Error)?.record_change(false);
            Ok(())
        })();
        self.set_buffer_cell(current);
        result
    }

    /// Whether BUFFER keeps undo: its undo list is not t.
    pub(crate) fn keeps_undo(&mut self, buffer: Value) -> Result<bool, Fault> {
        let index = buffer.object_index().map_err(Fault::Error)?;
        Ok(self.undo_list_of(index) != Value::TRUE)
    }

    /// Prepare any interruptible payloads (bulk face runs and streamed undo
    /// records) before MODIFF, first-change undo, or text-property mutation.
    fn prepare_property_install(&mut self, plan: &PropertyPlan, undo: bool) -> Result<PreparedInstall, Fault> {
        if Self::image_value(plan.object) {
            let (condition, data) = self.read_only_signal(plan.object);
            return Err(Fault::Signal(condition, data));
        }
        self.inside_quit_scope(|vm| {
            let faces = match plan.change {
                Change::Face { face, append } => vm.prepare_face_install(plan.object, plan.range.clone(), face, append)?,
                _ => FaceInstall::None,
            };
            let undo = if undo {
                vm.property_undo_streamed(plan.object, plan.range.clone(), &plan.change)?
            } else {
                Vec::new()
            };
            Ok(PreparedInstall { faces, undo })
        })
    }

    /// Commit a prepared property change (non-interruptible): records undo
    /// entries, promotes unibyte `Bytes` if needed, and installs the runs.
    fn commit_property_install(&mut self, plan: PropertyPlan, prepared: PreparedInstall) -> Result<(), Fault> {
        let index = plan.object.object_index().map_err(Fault::Error)?;
        if !prepared.undo.is_empty() {
            let current = self.buffer_cell();
            self.set_buffer_cell(plan.object);
            let result = prepared.undo.iter().try_for_each(|(beg, end, prop, value)| {
                self.record_property_change(*beg, *end, *prop, *value).map_err(Fault::Error)
            });
            self.set_buffer_cell(current);
            result?;
        }
        let (change, range) = (plan.change, plan.range);
        if let Object::Bytes(bytes) = self.objects.entry_mut(index) {
            let string = Box::new(data::LispString::from_bytes(bytes.clone(), false));
            *self.objects.entry_mut(index) = if string.is_utf8() { Object::String(string) } else { Object::RawString(string) };
        }
        let is_buffer = self.buffer_state_if(plan.object).is_some();
        self.install_property_change(index, change, range, prepared.faces);
        if is_buffer {
            self.display_state.version += 1;
        } else {
            self.display_state.string_written(plan.object);
        }
        Ok(())
    }

    /// Install PLAN, recording no undo.
    pub(crate) fn property_install(&mut self, plan: PropertyPlan) -> Result<(), Fault> {
        let prepared = self.prepare_property_install(&plan, false)?;
        self.commit_property_install(plan, prepared)
    }

    fn install_property_change(
        &mut self,
        index: usize,
        change: Change,
        range: Range<ByteOffset>,
        faces: FaceInstall,
    ) {
        use crate::store_val::store_key;
        use romacs_store::{PropSet, Typed};
        let bytes = range.start.0..range.end.0;
        match change {
            Change::Reset => match self.objects.entry_mut(index) {
                Object::Buffer(b) => b.prop_reset(),
                Object::ByteBuffer(b) => b.store_mut().reset_props(),
                Object::String(s) | Object::RawString(s) => s.properties.reset(),
                _ => unreachable!(),
            },
            Change::Add(ref pairs) | Change::Set(ref pairs) => {
                let uninterned = pairs.iter().any(|&(k, _)| self.is_uninterned_key(k));
                let mut encode = |&(k, v): &(Key, Value)| (store_key(k), self.intern_store_val(v), Typed::None);
                let many;
                let stored: &[_] = match &**pairs {
                    [pair] => &[encode(pair)],
                    pairs => {
                        many = pairs.iter().map(encode).collect::<Vec<_>>();
                        &many
                    }
                };
                if matches!(change, Change::Add(_)) {
                    self.objects.entry_mut(index).apply_prop_put(bytes, stored, uninterned);
                } else {
                    self.objects.entry_mut(index).apply_prop_set(bytes, PropSet::from_pairs(stored), uninterned);
                }
            }
            Change::Remove(keys) => self.objects.entry_mut(index).apply_prop_remove(bytes, &keys),
            Change::Face { .. } => match faces {
                FaceInstall::None => {}
                FaceInstall::Single(f) => {
                    let sv = self.intern_store_val(f);
                    self.objects.entry_mut(index).apply_prop_put(bytes, &[(store_key(Key::FACE), sv, Typed::None)], false);
                }
                FaceInstall::Bulk(runs) => self.apply_prop_splice(index, bytes, runs),
            },
        }
    }

    /// The whole of a property change that runs no Lisp: HOOKS says whether
    /// modification hooks were not inhibited (none being set), UNDO whether
    /// a buffer keeps undo. Interruptible preparation runs before MODIFF or
    /// first-change undo so a mid-build quit leaves the buffer untouched.
    pub(crate) fn property_apply(&mut self, plan: PropertyPlan, hooks: bool, undo: bool) -> Result<(), Fault> {
        let prepared = self.prepare_property_install(&plan, undo)?;
        if self.buffer_state_if(plan.object).is_some() { self.property_modify_tail(plan.object, hooks)?; }
        self.commit_property_install(plan, prepared)
    }

    /// A property edit on a string, which has no change hooks.
    pub(crate) fn property_edit_now(&mut self, edit: &PropertyEdit, start: Value, end: Value, object: Value) -> Out {
        match self.property_plan(edit, start, end, object, false)? {
            Some(plan) => {
                let undo = self.buffer_state_if(plan.object).is_some() && self.keeps_undo(plan.object)?;
                self.property_apply(plan, false, undo)?;
                Ok(Value::TRUE)
            }
            None => Ok(Value::NIL),
        }
    }

    /// The run of BUFFER's properties at AT: where it ends, and its
    /// properties as a plist (symbols and values, traced once returned).
    pub(crate) fn property_run_at(&mut self, buffer: Value, at: ByteOffset) -> Result<(ByteOffset, Value), Fault> {
        let text = self.text(buffer).map_err(Fault::Error)?;
        let runs = text.prop_store().props();
        let run_end = ByteOffset(runs.next_change(at.0, text.len_bytes()));
        let items: Vec<_> = Place::at(Some(runs), &self.store_pool, at).iter()
            .flat_map(|(key, value)| [key.symbol(), value]).collect();
        Ok((run_end, self.list_value(&items)))
    }

    /// `add_properties`' face combination: a list (other than an anonymous
    /// face, which starts with a keyword) gains FACE in front or, copied, at
    /// the end; a single face becomes a two-element list.
    fn combined_face(&mut self, old: Value, face: Value, append: bool) -> Value {
        let cons = |vm: &mut Self, car, cdr| vm.alloc_cons(car, cdr);
        if let Some((head, _)) = self.cons_pair_if(old) {
            let anonymous = head.index_if(7)
                .and_then(|n| n.checked_sub(1))
                .and_then(|n| self.symbol_names.get(n))
                .is_some_and(|n| n.starts_with(':'));
            if !anonymous {
                if !append { return cons(self, face, old); }
                let items = self.list_values(old).unwrap_or_default();
                let tail = cons(self, face, Value::NIL);
                return items.into_iter().rev().fold(tail, |rest, item| cons(self, item, rest));
            }
        }
        let tail = cons(self, if append { face } else { old }, Value::NIL);
        cons(self, if append { old } else { face }, tail)
    }

    /// Collect non-nil `modification-hooks` values in order, suppressing
    /// consecutive duplicates.
    pub(crate) fn modification_hooks_in(&mut self, buffer: Value, range: Range<ByteOffset>) -> Result<Vec<Value>, Fault> {
        if self.textget_nowhere(buffer, &[Key::MODIFICATION_HOOKS]) { return Ok(Vec::new()); }
        let keys = self.conses().textget_keys(self.textget_variables().0, &[Key::MODIFICATION_HOOKS]);
        let current = self.buffer_cell();
        self.set_buffer_cell(buffer);
        let mut hooks = Vec::new();
        let result = self.visit_property_runs(buffer, range, keys.as_deref(), |vm, plist| {
            let value = vm.text_property_in(plist, Key::MODIFICATION_HOOKS)?;
            if value != Value::NIL && hooks.last() != Some(&value) { hooks.push(value); }
            Ok(())
        });
        self.set_buffer_cell(current);
        result.map(|()| hooks)
    }

    /// The name of KEY's symbol when the initial obarray holds it: what a
    /// format that writes keys by name can read back as the same key.
    pub(crate) fn property_key_name(&self, key: Key) -> Option<&str> {
        let symbol = key.symbol();
        if symbol == Value::NIL {
            return Some("nil");
        }
        if symbol == Value::TRUE {
            return Some("t");
        }
        let slot = symbol.index_if(7)?.checked_sub(1)?;
        let name = self.symbol_names.get(slot)?;
        (self.names.get(name) == Some(&slot)).then_some(name.as_str())
    }

    /// The key of the initial obarray's symbol NAME, if there is one: no
    /// text has a property under a name never interned.
    pub(crate) fn property_key(&self, name: &str) -> Option<Key> {
        match name {
            "nil" => Key::of(Value::NIL),
            "t" => Key::of(Value::TRUE),
            _ => self.names.get(name).and_then(|&slot| Key::of(Value::reference(slot + 1, 7))),
        }
    }

    /// The key of the symbol NAME, interned if need be.
    pub(crate) fn intern_property_key(&mut self, name: &str) -> Key {
        Key::of(self.property_key_symbol(name)).expect("a symbol")
    }

    pub(crate) fn text_property_position(
        &self,
        value: Value,
    ) -> Result<i64, Fault> {
        if let Some(number) = value.integer_value() {
            return Ok(number);
        }
        if let Some(Object::Bignum(number)) = self.object_if(value) {
            return Ok(if number.sign() == num_bigint::Sign::Minus {
                Value::MIN_FIXNUM
            } else {
                Value::MAX_FIXNUM
            });
        }
        if matches!(self.object_if(value), Some(Object::Marker(_))) {
            return self
                .marker_position_value(value)
                .map_err(Fault::Error)?
                .integer_value()
                .ok_or_else(|| Fault::Error("Marker does not point anywhere".into()));
        }
        Err(Fault::Wrong("integer-or-marker-p", value))
    }

    fn text_property_region(&self, start: Value, end: Value, object: Value) -> Result<Option<Region>, Fault> {
        // CHECK_STRING_OR_BUFFER comes before the positions.
        let string = if self.buffer_state_if(object).is_some() {
            None
        } else {
            Some(self.str_view(object).ok_or_else(|| Fault::Wrong("buffer-or-string-p", object))?)
        };
        let a = self.text_property_position(start)?;
        let z = self.text_property_position(end)?;
        if a == z { return Ok(None); }
        let (a, z) = (a.min(z), a.max(z));
        let range_error = || Fault::Range(start, end);
        let region = if let Some(string) = string {
            let a = usize::try_from(a).map_err(|_| range_error())?;
            let z = usize::try_from(z).map_err(|_| range_error())?;
            if z > string.len() { return Err(range_error()); }
            let obj = self.object_if(object);
            let offset = |index| match obj {
                Some(Object::String(s) | Object::RawString(s)) => {
                    s.byte_offset(CharOffset(index)).map(ByteOffset).ok_or_else(range_error)
                }
                _ => Ok(ByteOffset(index)),
            };
            let range = offset(a)?..offset(z)?;
            let whole = range.start.0 == 0 && range.end.0 == string.bytes().len();
            let has = matches!(obj, Some(Object::String(s) | Object::RawString(s)) if s.properties.has_intervals());
            Region::string(range, whole, has)
        } else {
            if a < 1 { return Err(range_error()); }
            let text = self.text(object).map_err(Fault::Error)?;
            let offset = |pos| {
                let at = CharOffset::from_position(pos).ok_or_else(range_error)?;
                text.byte_of_char(at).map_err(|_| range_error())
            };
            let range = offset(a)?..offset(z)?;
            let accessible = text.accessible();
            if range.start < accessible.start || range.end > accessible.end { return Err(range_error()); }
            Region::buffer(range, (a, z), self.buffer_has_intervals(object))
        };
        Ok(Some(region))
    }

    /// textget over one character's properties PLIST (`char_properties`):
    /// the property itself, else its category's, an alias's, or the default.
    pub(crate) fn text_property_in(
        &mut self,
        plist: &[(Key, Value)],
        key: Key,
    ) -> Result<Value, Fault> {
        if let Some(value) = plist.property(key) {
            return Ok(value);
        }
        let symbol = key.symbol();
        if let Some(category) = plist.property(Key::CATEGORY)
            && Key::of(category).is_some()
        {
            let value = self.get_property(category, symbol)?;
            if value != Value::NIL {
                return Ok(value);
            }
        }
        let (aliases, defaults) = self.textget_variables();
        // GNU aliases consult the direct plist, never the category.
        if let Some(value) = self.conses().visit_text_aliases(aliases, key, |alias| {
            plist.property(alias).filter(|&v| v != Value::NIL)
        })? {
            return Ok(value);
        }
        Ok(self.plist_lookup(defaults, symbol))
    }

    /// The properties of BUFFER's character at AT, newest first.
    pub(crate) fn char_properties(&self, buffer: Value, at: ByteOffset) -> Vec<(Key, Value)> {
        let runs = self.object_prop_runs(buffer);
        Place::at(runs, &self.store_pool, at).pairs()
    }

    /// Whether textget reads nil for each of PROPERTIES at every character
    /// of BUFFER: the text has none of them, nor `category`, nor one of
    /// their aliases, and no default gives one.  One look at the text's
    /// keys, whatever its runs; false when in doubt.
    fn textget_nowhere(&self, buffer: Value, properties: &[Key]) -> bool {
        let (aliases, defaults) = self.textget_variables();
        let runs = self.object_prop_runs(buffer);
        let has_key = |k: Key| runs.is_some_and(|r| r.has_prop_key(crate::store_val::store_key(k)));
        if has_key(Key::CATEGORY) || properties.iter().any(|&property| has_key(property)) { return false; }
        // Without an alias or a default, the text's own keys were all there
        // is to ask.
        if aliases == Value::NIL && defaults == Value::NIL { return true; }
        properties.iter().all(|&property| {
            if self.plist_lookup(defaults, property.symbol()) != Value::NIL { return false; }
            matches!(self.conses().visit_text_aliases(aliases, property, |alias| {
                has_key(alias).then_some(alias.symbol())
            }), Ok(None))
        })
    }

    /// Whether BUFFER's text has an interval tree (`verify_interval_modification`
    /// checks nothing without one).
    pub(crate) fn buffer_has_intervals(&self, buffer: Value) -> bool {
        match self.object_if(buffer) {
            Some(Object::Buffer(b)) => b.has_intervals(),
            Some(Object::ByteBuffer(b)) => b.has_intervals(),
            _ => false,
        }
    }

    pub(crate) fn text_property_signal(&mut self, name: &str, data: &[Value]) -> Fault {
        let symbol = Value::reference(self.slot(name) + 1, 7);
        Fault::Signal(symbol, self.list_value(data))
    }

    /// `prepare_to_modify_buffer`'s read-only checks over RANGE of buffer
    /// OBJECT (`verify_interval_modification`'s text-read-only, and
    /// buffer-read-only).
    pub(crate) fn check_text_property_edit(
        &mut self,
        object: Value,
        range: Range<ByteOffset>,
    ) -> Result<(), Fault> {
        let slot = self.known_slot(Known::BufferReadOnly);
        let read_only = self.change_value(slot)?;
        self.check_text_edit(object, range, read_only)
    }

    /// Whether `text_property_in` for `read-only` and `inhibit-read-only` is
    /// guaranteed error-free across RANGE of OBJECT: no `category` property
    /// appears in RANGE, and `char-property-alias-alist` has no malformed or
    /// circular list on either key's lookup path.
    fn read_only_resolution_infallible(&self, object: Value, range: Range<ByteOffset>) -> bool {
        let has_category = self.object_prop_runs(object).is_some_and(|runs| {
            let key = crate::store_val::store_key(Key::CATEGORY);
            runs.has_prop_key(key)
                && runs
                    .prop_unlike_by(romacs_store::Dir::Forward, range.start.0..range.end.0, key, |p| p.is_none())
                    .is_some()
        });
        if has_category {
            return false;
        }
        let aliases = self.textget_variables().0;
        if aliases == Value::NIL {
            return true;
        }
        let conses = self.conses();
        conses.visit_text_aliases(aliases, Key::READ_ONLY, |_| None).is_ok()
            && conses.visit_text_aliases(aliases, Key::INHIBIT_READ_ONLY, |_| None).is_ok()
    }

    /// Visit each run of the deciding keys, or every physical run when
    /// malformed aliases prevent narrowing the lookup.
    fn visit_property_runs(
        &mut self,
        object: Value,
        range: Range<ByteOffset>,
        keys: Option<&[Key]>,
        mut visit: impl FnMut(&mut Self, &[(Key, Value)]) -> Result<(), Fault>,
    ) -> Result<(), Fault> {
        let mut at = range.start;
        let mut plist = Vec::new();
        while let Some(next) = self.next_property_run(object, at, range.end, keys, &mut plist) {
            visit(self, &plist)?;
            if next >= range.end { break; }
            at = next;
        }
        Ok(())
    }

    /// Populate PLIST with the deciding properties at AT and return the next
    /// run boundary within END, or None when no run exists at AT.
    fn next_property_run(
        &self,
        object: Value,
        at: ByteOffset,
        end: ByteOffset,
        keys: Option<&[Key]>,
        plist: &mut Vec<(Key, Value)>,
    ) -> Option<ByteOffset> {
        let runs = self.object_prop_runs(object)?;
        plist.clear();
        if let Some(keys) = keys {
            if at >= end { return None; }
            let place = Place::at(Some(runs), &self.store_pool, at);
            plist.extend(keys.iter().filter_map(|&k| place.property(k).map(|v| (k, v))));
            Some(key_boundary(runs, romacs_store::Dir::Forward, at, end, Some(keys)))
        } else {
            let (set, run) = runs.at(at.0)?;
            // Like `Runs::iter`, an empty range meets a physical run only
            // when it starts strictly inside that run.
            if run.start >= end.0 { return None; }
            plist.extend(Place::store(Some(set), &self.store_pool).iter());
            Some(ByteOffset(run.end.min(end.0)))
        }
    }

    fn check_text_edit_run(
        &mut self,
        object: Value,
        plist: &[(Key, Value)],
        policy: EditInhibit,
    ) -> Result<(), Fault> {
        let value = self.text_property_in(plist, Key::READ_ONLY)?;
        let inhibit_prop = self.text_property_in(plist, Key::INHIBIT_READ_ONLY)? != Value::NIL;
        let express = inhibit_prop
            || match policy {
                EditInhibit::Selective(list) if value != Value::NIL => {
                    self.conses().find_in_list(list, |item| item == value)?.is_some()
                }
                _ => false,
            };
        if value != Value::NIL && !matches!(policy, EditInhibit::All) && !express {
            let data = if self.str_view(value).is_some() { vec![value] } else { vec![] };
            return Err(self.text_property_signal("text-read-only", &data));
        }
        if matches!(policy, EditInhibit::None { buffer_read_only: true }) && !express {
            return Err(self.text_property_signal("buffer-read-only", &[object]));
        }
        Ok(())
    }

    /// `check_text_property_edit' given `buffer-read-only', which the
    /// caller has read.
    pub(crate) fn check_text_edit(
        &mut self,
        object: Value,
        range: Range<ByteOffset>,
        read_only: Value,
    ) -> Result<(), Fault> {
        // No character reads either property: the buffer's own state decides.
        let nowhere = self.textget_nowhere(object, &[Key::READ_ONLY, Key::INHIBIT_READ_ONLY]);
        if nowhere && read_only == Value::NIL { return Ok(()); }
        let slot = self.known_slot(Known::InhibitReadOnly);
        let inhibit = self.change_value(slot)?;
        let buffer_read_only = read_only != Value::NIL && inhibit == Value::NIL;
        if nowhere {
            return if buffer_read_only { Err(self.text_property_signal("buffer-read-only", &[object])) } else { Ok(()) };
        }
        let policy = if inhibit == Value::NIL {
            EditInhibit::None { buffer_read_only }
        } else if self.cons_pair(inhibit).is_ok() {
            EditInhibit::Selective(inhibit)
        } else {
            EditInhibit::All
        };
        if matches!(policy, EditInhibit::All)
            && self.read_only_resolution_infallible(object, range.clone())
        {
            return Ok(());
        }
        if buffer_read_only {
            let first = self.char_properties(object, range.start);
            if self.text_property_in(&first, Key::INHIBIT_READ_ONLY)? == Value::NIL {
                return Err(self.text_property_signal("buffer-read-only", &[object]));
            }
        }
        let keys = self.conses().textget_keys(self.textget_variables().0, &[Key::READ_ONLY, Key::INHIBIT_READ_ONLY]);
        self.visit_property_runs(object, range, keys.as_deref(), |vm, plist| {
            vm.check_text_edit_run(object, plist, policy)
        })
    }
}

#[derive(Clone, Copy)]
enum EditInhibit {
    None { buffer_read_only: bool },
    Selective(Value),
    All,
}

#[cfg(test)]
mod tests {
    use crate::Vm;

    fn eval_str(vm: &mut Vm, src: &str) -> String {
        vm.eval_source(src).unwrap().display().unwrap()
    }

    #[test]
    fn modification_hooks_check_empty_range_inside_run_with_circular_aliases() {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        assert_eq!(
            eval_str(&mut vm, r#"(with-temp-buffer
                (insert "abcd")
                (put-text-property 1 5 'face 'bold)
                (let ((c (list 'alias-a)))
                  (setcdr c c)
                  (let ((char-property-alias-alist (list (cons 'modification-hooks c))))
                    (list
                      (condition-case e (romacs--line-events-check [2 2 2] 0 t) (circular-list (car e)))
                      (romacs--line-events-check [1 1 1] 0 t)))))"#),
            "(circular-list nil)"
        );
    }

    #[test]
    fn modification_hooks_deduplicate_only_consecutive_values() {
        use super::ByteOffset;

        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.eval_source(r#"(save-current-buffer
            (setq char-property-alias-alist '((modification-hooks hook-alias)))
            (set-buffer (get-buffer-create "*hooks*"))
            (insert "abcd")
            (let ((hooks (list 'ignore)))
              (put-text-property 1 2 'modification-hooks hooks)
              (put 'hook-cat 'modification-hooks hooks)
              (put-text-property 2 3 'category 'hook-cat)
              (put-text-property 4 5 'hook-alias hooks))
            (set (make-local-variable 'default-text-properties) '(modification-hooks (fallback))))"#).unwrap();
        let current = vm.buffer_cell();
        let target = vm.named_buffer("*hooks*").unwrap();
        let Ok(hooks) = vm.modification_hooks_in(target, ByteOffset(0)..ByteOffset(4)) else {
            panic!("hook lookup failed");
        };
        assert_eq!(vm.buffer_cell(), current);
        let list = vm.list_value(&hooks);
        assert_eq!(vm.display(list).unwrap(), "((ignore) (fallback) (ignore))");
    }

    #[test]
    fn check_text_edit_preserves_malformed_alias_errors_under_inhibit_read_only_t() {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        // Circular alias chain for `read-only` must still signal when a run lacks direct `read-only`.
        assert_eq!(
            eval_str(&mut vm, r#"(with-temp-buffer
                (insert "abcd")
                (put-text-property 2 3 'read-only t)
                (let ((c (list 'alias-a)))
                  (setcdr c c)
                  (let ((char-property-alias-alist (list (cons 'read-only c)))
                        (inhibit-read-only t)
                        (inhibit-modification-hooks t))
                    (condition-case e (delete-region 1 5) (circular-list (car e))))))"#),
            "circular-list"
        );
        // Empty range strictly inside a physical run must still signal on circular alias chain
        // (matching `Runs::iter`'s containing-run yield), while a run-boundary empty range clears.
        assert_eq!(
            eval_str(&mut vm, r#"(with-temp-buffer
                (insert "abcd")
                (put-text-property 1 5 'face 'bold)
                (let ((c (list 'alias-a)))
                  (setcdr c c)
                  (let ((char-property-alias-alist (list (cons 'read-only c)))
                        (inhibit-read-only t)
                        (inhibit-modification-hooks t))
                    (list
                      (condition-case e (romacs--line-events-check [2 2 2] 0 t) (circular-list (car e)))
                      (romacs--line-events-check [1 1 1] 0 t)))))"#),
            "(circular-list nil)"
        );
        // Circular outer alist must still signal when a run falls through to aliases
        // (with modification-hooks inhibited so only `check_text_edit` can signal).
        assert_eq!(
            eval_str(&mut vm, r#"(with-temp-buffer
                (insert "abcd")
                (put-text-property 2 3 'read-only t)
                (let ((a (list (cons 'other '(x)))))
                  (setcdr a a)
                  (let ((char-property-alias-alist a)
                        (inhibit-read-only t)
                        (inhibit-modification-hooks t))
                    (condition-case e (delete-region 1 5) (circular-list (car e))))))"#),
            "circular-list"
        );
        // Improper dotted outer alist must still signal wrong-type-argument listp.
        assert_eq!(
            eval_str(&mut vm, r#"(with-temp-buffer
                (insert "abcd")
                (put-text-property 2 3 'read-only t)
                (let ((char-property-alias-alist (cons (cons 'other '(x)) 'bad-tail))
                      (inhibit-read-only t)
                      (inhibit-modification-hooks t))
                  (condition-case e (delete-region 1 5) (wrong-type-argument (list (car e) (nth 1 e))))))"#),
            "(wrong-type-argument listp)"
        );
        // When every character in range has both direct `read-only` and direct `inhibit-read-only`,
        // lookup short-circuits before hitting the circular alias chain.
        assert_eq!(
            eval_str(&mut vm, r#"(with-temp-buffer
                (insert "abcd")
                (put-text-property 1 5 'inhibit-read-only t)
                (put-text-property 1 5 'read-only t)
                (let ((c (list 'alias-a)))
                  (setcdr c c)
                  (let ((char-property-alias-alist (list (cons 'read-only c)))
                        (inhibit-read-only t)
                        (inhibit-modification-hooks t))
                    (delete-region 1 5)
                    (buffer-string))))"#),
            "\"\""
        );
    }

    #[test]
    fn check_text_edit_preserves_category_errors_and_bypasses_when_safe() {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        // Category inside range with circular overriding-plist-environment must still signal
        // (with modification-hooks inhibited so `modification_hooks_in` cannot mask `check_text_edit`).
        assert_eq!(
            eval_str(&mut vm, r#"(with-temp-buffer
                (insert "abcd")
                (put-text-property 2 3 'category 'cat-a)
                (let ((env (list (cons 'other nil))))
                  (setcdr env env)
                  (let ((overriding-plist-environment env)
                        (inhibit-read-only t)
                        (inhibit-modification-hooks t))
                    (condition-case e (delete-region 1 5) (circular-list (car e))))))"#),
            "circular-list"
        );
        // Category strictly outside range does not prevent inhibit-read-only t deletion.
        assert_eq!(
            eval_str(&mut vm, r#"(with-temp-buffer
                (insert "abcd")
                (put-text-property 1 3 'read-only t)
                (put-text-property 4 5 'category 'cat-a)
                (let ((env (list (cons 'other nil))))
                  (setcdr env env)
                  (let ((overriding-plist-environment env)
                        (inhibit-read-only t)
                        (inhibit-modification-hooks t))
                    (delete-region 1 3)
                    (buffer-string))))"#),
            "\"cd\""
        );
    }

    #[test]
    fn check_text_edit_preserves_selective_first_char_default_and_earliest_payload() {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        // Selective list allows matching read-only value and refuses earliest non-matching with exact payload.
        assert_eq!(
            eval_str(&mut vm, r#"(with-temp-buffer
                (insert "abcdef")
                (put-text-property 1 3 'read-only 'ok)
                (put-text-property 3 5 'read-only "first-msg")
                (put-text-property 5 7 'read-only "second-msg")
                (let ((inhibit-read-only '(ok)))
                  (list
                    (condition-case e (delete-region 1 7) (text-read-only e))
                    (progn (delete-region 1 3) (buffer-string)))))"#),
            "((text-read-only \"first-msg\") \"cdef\")"
        );
        // First-character inhibit-read-only check under buffer-read-only t, and later run failure.
        assert_eq!(
            eval_str(&mut vm, r#"(with-temp-buffer
                (insert "abcdef")
                (put-text-property 1 4 'inhibit-read-only t)
                (setq buffer-read-only t)
                (list
                  (condition-case e (delete-region 1 6) (buffer-read-only (car e)))
                  (condition-case e (delete-region 5 6) (buffer-read-only (car e)))
                  (progn (delete-region 1 4) (buffer-string))))"#),
            "(buffer-read-only buffer-read-only \"def\")"
        );
        // Empty range still checks `first` when buffer-read-only is t.
        vm.eval_source(r#"(progn
            (set-buffer (get-buffer-create "*ro-empty*"))
            (erase-buffer)
            (insert "abcd")
            (put-text-property 1 2 'inhibit-read-only t)
            (setq buffer-read-only t))"#).unwrap();
        let buf = vm.buffer_cell();
        assert!(vm.check_text_edit(buf, crate::coordinates::ByteOffset(0)..crate::coordinates::ByteOffset(0), crate::Value::TRUE).is_ok());
        assert!(vm.check_text_edit(buf, crate::coordinates::ByteOffset(2)..crate::coordinates::ByteOffset(2), crate::Value::TRUE).is_err());
        // default-text-properties read-only is enforced without inhibition and allowed under inhibit-read-only t.
        assert_eq!(
            eval_str(&mut vm, r#"(with-temp-buffer
                (insert "abcd")
                (put-text-property 1 2 'face 'bold)
                (let ((default-text-properties '(read-only "from-default")))
                  (list
                    (condition-case e (delete-region 1 3) (text-read-only e))
                    (let ((inhibit-read-only t)) (delete-region 1 3) (buffer-string)))))"#),
            "((text-read-only \"from-default\") \"cd\")"
        );
        // Malformed selective inhibit-read-only list still signals when a non-matching read-only run is reached.
        assert_eq!(
            eval_str(&mut vm, r#"(with-temp-buffer
                (insert "abcd")
                (put-text-property 1 3 'read-only 'other)
                (let ((inhibit-read-only (cons 'ok 'bad-tail)))
                  (condition-case e (delete-region 1 3) (wrong-type-argument (list (car e) (nth 1 e))))))"#),
            "(wrong-type-argument listp)"
        );
        // Category providing read-only string payload refuses with that payload.
        assert_eq!(
            eval_str(&mut vm, r#"(with-temp-buffer
                (insert "abcd")
                (put 'ro-cat 'read-only "cat-msg")
                (put-text-property 2 4 'category 'ro-cat)
                (condition-case e (delete-region 1 5) (text-read-only e)))"#),
            "(text-read-only \"cat-msg\")"
        );
    }
}
