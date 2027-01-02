//! The reverse keymap lookup: GNU's `Fwhere_is_internal`, `where_is_internal`,
//! `shadow_lookup`, `preferred_sequence_p`, `Faccessible_keymaps` and
//! `get_keyelt` in keymap.c.
//!
//! This file is the walk over the keymaps; `index.rs` keeps what it finds,
//! in place of keymap.c's `where_is_cache`, and `query.rs` decides which of
//! the sequences found run a definition.  The
//! walk calls no Lisp, as GNU's cannot: an autoloaded keymap is not loaded
//! and a menu item's `:filter` is not applied.  Lisp runs only where a found
//! key sequence is looked up again, through `lookup-key`, which applies
//! filters: the query then stops with the filter to run (`Stop::Filter`)
//! and goes on from where it was with its result.
mod index;
mod query;
pub(crate) use query::Query;

use crate::map_keymap::{Advance, Cursor};
use crate::prim::{Fault, Kind, Leaf};
use crate::quit::Steps;
use crate::{HashMap, HashSet, Value};
use std::collections::VecDeque;

/// The internal symbol whose value counts the walks of keymaps for their
/// bindings (`Vm::where_is_walks`), which the index exists to save.
pub(crate) const WALKS: &str = "#:vm2-where-is-walks";
const META: i64 = 1 << 27;
/// `CHAR_MODIFIER_MASK` without `CHAR_META`.
const NON_META_MODIFIERS: i64 = 0x7c0_0000;

/// Why a walk stopped short of its value.
pub(crate) enum Stop {
    Fault(Fault),
    /// A menu item's FILTER must be applied to OBJECT first; WALK, the
    /// lookup that met it, goes on with the result.
    Filter { walk: Box<crate::keymap::KeyWalk>, filter: Value, object: Value },
}
impl From<Fault> for Stop {
    fn from(fault: Fault) -> Self {
        Stop::Fault(fault)
    }
}
type Faulty<T> = std::result::Result<T, Fault>;
type Walk<T> = std::result::Result<T, Stop>;

fn integer(n: i64) -> Faulty<Value> {
    Value::integer(n).map_err(Fault::Error)
}
fn equal(cx: &Leaf<'_>, a: Value, b: Value) -> Faulty<bool> {
    if a == b { return Ok(true); }
    cx.equal(a, b).map_err(|fault| match fault {
        crate::hash::HashFault::Wrong(predicate, value) => Fault::Wrong(predicate, value),
        crate::hash::HashFault::Error(message, _) => Fault::Error(message.into()),
        _ => Fault::Error("equal failed".into()),
    })
}
/// LIST's elements, to its first tail that is no cons.
fn elements(cx: &mut Leaf<'_>, mut list: Value) -> Faulty<Vec<Value>> {
    let (mut items, mut chain, mut steps) = (Vec::new(), Chain::new(list), Steps::default());
    while let Some((item, rest)) = cx.pair(list) {
        cx.map_step(&mut steps)?;
        items.push(item);
        chain.advance(rest).map_err(|_| Fault::Circular(rest))?;
        list = rest;
    }
    Ok(items)
}
/// SEQUENCES onto FOUND, a step of STEPS for each.
fn gather(cx: &mut Leaf<'_>, steps: &mut Steps, found: &mut Vec<Value>, sequences: impl IntoIterator<Item = Value>) -> Faulty<()> {
    for sequence in sequences {
        cx.map_step(steps)?;
        found.push(sequence);
    }
    Ok(())
}
fn variable(cx: &mut Leaf<'_>, name: &str) -> Faulty<Value> {
    let symbol = cx.intern(name);
    Ok(cx.variable_value(symbol)?.unwrap_or(Value::NIL))
}

/// Brent's cycle detection over the wrappers `get_keyelt` takes off and the
/// conses of a list: GNU follows a circular one forever, here it signals,
/// within three times the steps that reach every cons once.
pub(crate) struct Chain { mark: Value, taken: i64, limit: i64 }
impl Chain {
    pub(crate) fn new(first: Value) -> Self {
        Self { mark: first, taken: 0, limit: 1 }
    }
    pub(crate) fn values(&self) -> Faulty<[Value; 3]> {
        Ok([self.mark, integer(self.taken)?, integer(self.limit)?])
    }
    pub(crate) fn from_values(values: &[Value]) -> Self {
        let count = |v: Value| v.integer_value().unwrap_or(1);
        Self { mark: values[0], taken: count(values[1]), limit: count(values[2]) }
    }
    /// Move on to NEXT, which the object before it wrapped.
    pub(crate) fn advance(&mut self, next: Value) -> Faulty<()> {
        if next == self.mark && next.tag() == 3 { return Err(Fault::Error("Circular menu item".into())); }
        self.taken += 1;
        if self.taken == self.limit {
            (self.mark, self.taken, self.limit) = (next, 0, self.limit.saturating_mul(2));
        }
        Ok(())
    }
}
/// The symbols `get_keyelt` compares against, looked up by name once a walk.
#[derive(Clone, Copy)]
pub(crate) struct Wrappers { menu_item: Option<Value>, filter: Option<Value> }
impl Wrappers {
    pub(crate) fn new(cx: &Leaf<'_>) -> Self {
        Self { menu_item: cx.obarray_lookup("menu-item"), filter: cx.obarray_lookup(":filter") }
    }
}
/// Where `get_keyelt` got to.
pub(crate) enum Keyelt {
    Is(Value),
    /// A menu item's FILTER to apply to OBJECT, whose value the walk
    /// continues from with CHAIN.
    Filter { filter: Value, object: Value, chain: Chain },
}
/// What OBJECT wraps, when it is `(STRING . DEFN)` or `(menu-item NAME DEFN
/// . PROPERTIES)`, and the list a menu item's `:filter` is in.
fn unwrapped(cx: &Leaf<'_>, wrappers: Wrappers, object: Value) -> Option<(Value, Value)> {
    let (head, tail) = cx.pair(object)?;
    if Some(head) == wrappers.menu_item {
        let (_, rest) = cx.pair(tail)?;
        Some((cx.pair(rest).map_or(rest, |(definition, _)| definition), rest))
    } else {
        cx.is_string(head).then_some((tail, Value::NIL))
    }
}
/// The `:filter` in PROPERTIES, read a cons at a time as `get_keyelt` does.
fn menu_filter(cx: &Leaf<'_>, wrappers: Wrappers, mut properties: Value) -> Option<Value> {
    for _ in 0..=cx.list_limit() {
        let (key, next) = cx.pair(properties)?;
        let (filter, _) = cx.pair(next)?;
        if Some(key) == wrappers.filter { return Some(filter); }
        properties = next;
    }
    None
}
/// keymap.c `get_keyelt` from OBJECT: the definition under its wrappers,
/// stopping at a `:filter` when AUTOLOAD.
pub(crate) fn keyelt_from(cx: &Leaf<'_>, wrappers: Wrappers, mut object: Value, autoload: bool, mut chain: Chain) -> Faulty<Keyelt> {
    while let Some((inner, properties)) = unwrapped(cx, wrappers, object) {
        object = inner;
        if autoload && let Some(filter) = menu_filter(cx, wrappers, properties) { return Ok(Keyelt::Filter { filter, object, chain }); }
        chain.advance(object)?;
    }
    Ok(Keyelt::Is(object))
}
/// `get_keyelt` without AUTOLOAD, which calls no Lisp.
fn keyelt(cx: &Leaf<'_>, wrappers: Wrappers, object: Value) -> Faulty<Value> {
    if object.tag() != 3 { return Ok(object); }
    match keyelt_from(cx, wrappers, object, false, Chain::new(object))? {
        Keyelt::Is(definition) => Ok(definition),
        Keyelt::Filter { .. } => unreachable!("no filter without AUTOLOAD"),
    }
}

/// `get_keymap` (OBJECT, 0, 0): the keymap OBJECT is or names, OBJECT itself
/// when it names an autoloaded keymap, which is not loaded.
pub(crate) fn keymap_noload(cx: &mut Leaf<'_>, object: Value) -> Option<Value> {
    cx.map_resolve(object, false, None).ok().flatten().map(|(map, _)| map)
}
/// `keymap_noload` in a walk, with a step for each name on the way.
fn keymap_met(cx: &mut Leaf<'_>, steps: &mut Steps, object: Value) -> Faulty<Option<Value>> {
    match cx.map_resolve(object, false, Some(steps)) {
        Ok(found) => Ok(found.map(|(map, _)| map)),
        Err(Fault::CyclicFunctionIndirection(_)) => Ok(None),
        Err(fault) => Err(fault),
    }
}
/// `get_keymap` (OBJECT, 1, 0): OBJECT's keymap, which must be loaded.
fn keymap_loaded(cx: &mut Leaf<'_>, object: Value) -> Faulty<Value> {
    keymap_met(cx, &mut Steps::default(), object)?.filter(|map| map.tag() == 3).ok_or_else(|| Fault::Wrong("keymapp", object))
}

/// `map_keymap` without AUTOLOAD over a keymap and its parents: each event
/// with its binding, a binding of t as nil (`map_keymap_item`).
struct Bindings(Cursor);
impl Bindings {
    fn of(map: Value) -> Self {
        Self(Cursor::new(map, false))
    }
    fn next(&mut self, cx: &mut Leaf<'_>) -> Faulty<Option<(Value, Value)>> {
        let mut steps = Steps::default();
        loop {
            match self.0.next(cx, &mut steps)? {
                Advance::Binding(event, binding) => return Ok(Some((event, if binding == Value::TRUE { Value::NIL } else { binding }))),
                Advance::Load(_, symbol) => if self.0.decline_load() { return Err(Fault::Wrong("keymapp", symbol)); },
                Advance::Done(_) => return Ok(None),
            }
        }
    }
}

/// A keymap, or the symbol of an autoloaded one, and the events that reach it.
pub(crate) struct Reached { pub(crate) keys: Vec<Value>, pub(crate) map: Value }

/// KEYS and EVENT as one sequence: a character after the meta prefix (FOLD)
/// is the meta character.
fn append(keys: &[Value], event: Value, fold: bool) -> Faulty<Vec<Value>> {
    let mut keys = keys.to_vec();
    match event.integer_value() {
        Some(c) if fold => *keys.last_mut().expect("a meta prefix") = integer(c | META)?,
        _ => keys.push(event),
    }
    Ok(keys)
}

/// The bindings a walk collects besides the keymaps it reaches: for each
/// SELECT gives a value, that value and the binding's key sequence, in the
/// order of the walk.  NOMENUS leaves out the keymaps under a mouse or menu
/// prefix.
struct Rows<'a> {
    nomenus: bool,
    select: &'a mut dyn FnMut(&Leaf<'_>, Value) -> Faulty<Option<Value>>,
    found: Vec<(Value, Value)>,
}

/// What `check_ends` knows of an object it met.
#[derive(Clone, Copy)]
enum Met {
    /// A cons: what it leads into is still looked at.
    Open,
    /// A cons: a walk from it ends.
    Ends,
    /// A symbol: the keymap it names, or nil.
    Names(Value),
}
/// The keymap an ELEMENT of a keymap's list is or names, with a step for each
/// name on the way. MET has each name once it is known, so names that lead to
/// one another are followed once in all, in a circle too.
fn embedded(cx: &mut Leaf<'_>, steps: &mut Steps, met: &mut HashMap<u64, Met>, element: Value) -> Faulty<Option<Value>> {
    let (mut value, mut names) = (element, Vec::new());
    let map = loop {
        if value == Value::NIL || cx.kind(value) != Kind::Symbol {
            break if cx.pair(value).is_some_and(|(head, _)| cx.map_is_head(head)) { value } else { Value::NIL };
        }
        if let Some(Met::Names(map)) = met.get(&value.0) { break *map; }
        cx.map_step(steps)?;
        met.insert(value.0, Met::Names(Value::NIL));
        names.push(value);
        value = cx.symbol_function(value)?;
    };
    for name in names {
        cx.map_step(steps)?;
        met.insert(name.0, Met::Names(map));
    }
    Ok((map != Value::NIL).then_some(map))
}
fn circular() -> Fault {
    Fault::Error("circular keymap".into())
}
/// Signal unless a walk of MAP ends: its list may not lead back into itself,
/// as a prefix may. A cons leads into the rest of its list, be it a tail that
/// keymaps share or the keymap this one inherits from, and into a keymap it
/// embeds; its head is an element too, as the symbol `keymap` may itself name
/// a keymap (`Cursor::outer`). MET has each cons looked at, once in all.
fn check_ends(cx: &mut Leaf<'_>, steps: &mut Steps, met: &mut HashMap<u64, Met>, map: Value) -> Faulty<()> {
    let mut pending = vec![(map, false)];
    while let Some((cons, done)) = pending.pop() {
        cx.map_step(steps)?;
        let Some((element, rest)) = cx.pair(cons) else { continue };
        if done { met.insert(cons.0, Met::Ends); continue; }
        match met.get(&cons.0) {
            Some(Met::Open) => return Err(circular()),
            Some(_) => continue,
            None => {}
        }
        met.insert(cons.0, Met::Open);
        pending.push((cons, true));
        // The element is looked at first: one that leads back ends the check
        // before a long rest is read.
        let rest = if cx.pair(rest).is_some() { Some(rest) } else { embedded(cx, steps, met, rest)? };
        let element = embedded(cx, steps, met, element)?;
        pending.extend([rest, element].into_iter().flatten().map(|cons| (cons, false)));
    }
    Ok(())
}

/// `Faccessible_keymaps` from START, the keymap of a prefix of `PREFIX_LENGTH`
/// events: breadth first, each keymap bound under a sequence no prefix of
/// which reached it already.  A meta character's sequence is as long as
/// its ESC prefix's, so it goes right after it, and the keymaps are walked
/// in the order of the value: ROWS, `where_is_internal`'s pass over each of
/// them, is collected by the same walk.
fn accessible_rows(cx: &mut Leaf<'_>, start: Option<Reached>, prefix_length: usize, mut rows: Option<&mut Rows<'_>>) -> Faulty<Vec<Reached>> {
    let (meta_prefix, wrappers) = (variable(cx, "meta-prefix-char")?, Wrappers::new(cx));
    let bits = |keys: &[Value]| -> Vec<u64> { keys.iter().map(|key| key.0).collect() };
    // The sequences that reached each keymap, so a cycle is found without
    // a scan of all that were reached.
    let mut reached_by: HashMap<u64, HashSet<Vec<u64>>> = start.iter().map(|first| (first.map.0, std::iter::once(bits(&first.keys)).collect())).collect();
    // Those still to walk, in order, and those walked.
    let mut queue: VecDeque<Reached> = start.into_iter().collect();
    let (mut reached, mut met, mut steps) = (Vec::new(), HashMap::default(), Steps::default());
    while let Some(Reached { keys, map }) = queue.pop_front() {
        cx.map_step(&mut steps)?;
        let here = bits(&keys);
        // Not the last event of the prefix itself.
        let metized = keys.len() > prefix_length && keys.last() == Some(&meta_prefix);
        // Asked before a fold, which takes the meta prefix, a menu's even.
        let wanted = match &rows {
            Some(rows) => !(rows.nomenus && mouse_prefix(cx, &keys)?),
            None => false,
        };
        // An autoloaded keymap cannot be walked without loading it.
        if map.tag() == 3 { check_ends(cx, &mut steps, &mut met, map)?; }
        let mut bindings = (map.tag() == 3).then(|| Bindings::of(map));
        while let Some((event, binding)) = bindings.as_mut().map_or(Ok(None), |b| b.next(cx))? {
            cx.map_step(&mut steps)?;
            let fold = metized && event.integer_value().is_some();
            if let Some(rows) = rows.as_deref_mut().filter(|_| wanted)
                && let Some(selected) = (rows.select)(cx, binding)?
            {
                let sequence = cx.vector_from(append(&keys, event, fold)?);
                rows.found.push((selected, sequence));
            }
            let Some(child) = keymap_met(cx, &mut steps, keyelt(cx, wrappers, binding)?)? else { continue };
            let sequences = reached_by.entry(child.0).or_default();
            if (0..=here.len()).any(|length| sequences.contains(&here[..length])) { continue; }
            let entry = Reached { keys: append(&keys, event, fold)?, map: child };
            sequences.insert(bits(&entry.keys));
            if fold { queue.push_front(entry) } else { queue.push_back(entry) }
        }
        reached.push(Reached { keys, map });
    }
    Ok(reached)
}
pub(crate) fn accessible(cx: &mut Leaf<'_>, start: Option<Reached>, prefix_length: usize) -> Faulty<Vec<Reached>> {
    accessible_rows(cx, start, prefix_length, None)
}

/// PREFIX's events as `accessible-keymaps` lists them: a string's 8-bit
/// characters are meta characters.
pub(crate) fn prefix_events(cx: &Leaf<'_>, prefix: Value) -> Faulty<Vec<Value>> {
    if !cx.is_string(prefix) { return cx.vector_values(prefix); }
    let (mut events, mut at) = (Vec::new(), 0);
    while let Some((c, width)) = cx.string_char_at(prefix, at) {
        let c = i64::from(c);
        events.push(integer(if c < 256 && c & 0x80 != 0 { (c ^ 0x80) | META } else { c })?);
        at += width;
    }
    Ok(events)
}

/// Whether EVENTS start with a mouse or menu prefix: keymap.c's `Vmouse_events`
/// under any modifiers.
fn mouse_prefix(cx: &Leaf<'_>, events: &[Value]) -> Faulty<bool> {
    const MODIFIERS: [&str; 12] = ["A", "C", "H", "M", "S", "s", "up", "down", "drag", "click", "double", "triple"];
    const EVENTS: [&str; 11] = ["menu-bar", "tab-bar", "tool-bar", "tab-line", "header-line", "mode-line", "mouse-1", "mouse-2", "mouse-3", "mouse-4", "mouse-5"];
    let Some(&first) = events.first().filter(|&&event| cx.kind(event) == Kind::Symbol) else { return Ok(false) };
    let name = cx.symbol_name(first)?;
    let mut base = name.as_str();
    while let Some((modifier, rest)) = base.split_once('-') {
        if !MODIFIERS.contains(&modifier) { break; }
        base = rest;
    }
    Ok(EVENTS.contains(&base))
}

/// `where_is_internal`'s walk: for each binding in the keymaps accessible
/// from MAPS, in order, those SELECT gives a value.  NOMENUS skips the
/// keymaps under a mouse or menu prefix.
fn bound(cx: &mut Leaf<'_>, maps: &[Value], nomenus: bool, mut select: impl FnMut(&Leaf<'_>, Value) -> Faulty<Option<Value>>) -> Faulty<Vec<(Value, Value)>> {
    let walks = cx.hidden_value_if_bound(WALKS).and_then(Value::integer_value).unwrap_or(0);
    cx.set_hidden_value(WALKS, integer(walks + i64::try_from(maps.len()).unwrap_or(0))?);
    let mut rows = Rows { nomenus, select: &mut select, found: Vec::new() };
    for &map in maps {
        cx.map_poll()?;
        let top = Reached { keys: Vec::new(), map: keymap_loaded(cx, map)? };
        accessible_rows(cx, Some(top), 0, Some(&mut rows))?;
    }
    Ok(rows.found)
}

/// A binding as the index's `eql` table tells bindings apart: numbers by
/// value, anything else by identity.
#[derive(PartialEq, Eq, Hash)]
enum Eql { Is(u64), Float(u64), Integer(num_bigint::BigInt) }
fn eql_key(cx: &Leaf<'_>, value: Value) -> Eql {
    // The tag first: only an object can be a float or a bignum.
    if value.tag() != 0 { return Eql::Is(value.0); }
    match cx.kind(value) {
        Kind::Float => cx.float_value(value).map_or(Eql::Is(value.0), |float| Eql::Float(float.to_bits())),
        Kind::Bignum => cx.bigint_value(value).map_or(Eql::Is(value.0), Eql::Integer),
        _ => Eql::Is(value.0),
    }
}

/// `where_is_internal`: the key sequences bound to DEFINITION in MAPS, before
/// shadowing, as a Lisp vector.  NOMENUS leaves out those under a mouse or
/// menu prefix.  They may be an index's own: Lisp gets copies (`query::given`).
///
/// A NOMENUS lookup takes the bindings `eql` to DEFINITION, as keymap.c's
/// cache told them apart.  Any other takes DEFINITION itself, or for a cons
/// one `equal` to it.  The index answers by `eql`: of these it has the
/// symbols and numbers that are their own identity, and a heap object needs
/// a walk.  So does NOINDIRECT, which asks for the binding as it is wrapped,
/// and a keymap of which no index is kept.
fn candidates(cx: &mut Leaf<'_>, maps: &[Value], definition: Value, noindirect: bool, nomenus: bool) -> Faulty<Value> {
    let by_eql = nomenus && !noindirect;
    if (by_eql || !noindirect && !matches!(definition.tag(), 0 | 3))
        && let Some(found) = index::sequences(cx, maps, definition, nomenus)?
    {
        return Ok(found);
    }
    let (structural, positioned, wrappers) = (definition.tag() == 3, cx.symbols_with_pos_enabled(), Wrappers::new(cx));
    let rows = bound(cx, maps, nomenus, |cx, binding| {
        let binding = if noindirect { binding } else { keyelt(cx, wrappers, binding)? };
        let found = binding == definition || if by_eql { cx.eql(binding, definition) } else {
            positioned && cx.eq(binding, definition) || structural && equal(cx, binding, definition)?
        };
        Ok(found.then_some(Value::NIL))
    })?;
    let mut found = Vec::with_capacity(rows.len());
    gather(cx, &mut Steps::default(), &mut found, rows.into_iter().map(|(_, sequence)| sequence))?;
    Ok(cx.vector_from(found))
}
