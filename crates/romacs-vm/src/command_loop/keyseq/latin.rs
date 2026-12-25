//! A key typed under a layout that writes no Latin, tried as the Latin
//! letter it carries when nothing takes the key itself: `C-χ β` is `C-x b`.
//!
//! The key's own binding or prefix wins, its translations and lower case
//! included. Then the sequence is replayed once with the Latin event in its
//! place, the prefix kept. When that is bound the sequence, and the macro
//! being defined, have the Latin event; the raw record keeps the key. When
//! it is not, the key comes back as if never tried.
//!
//! Alone and without a modifier a letter is text, so it is tried only where
//! a command refuses it: `undefined`, which `suppress-keymap` makes of
//! inserting, or one with the property `romacs-refuses-key`. A letter bound
//! to nothing at all is some reader's own (`read-key`).
use super::frame::Cursor;
use super::{KEYTRAN, help_event_p, unshifted};
use super::super::{Done, Known, M, keyremap, read_char, step, store, var};
use crate::brand::Gc;
use crate::prim::{Kind, Leaf};
use crate::{Value, Vm};

/// The modifier bits of a character event.
const MODIFIERS: i64 = 0xfc0_0000;

pub(super) struct Latin {
    event: Value,
    /// The key's place in the sequence and the cursor before it came.
    at: usize,
    before: Cursor,
    /// What the key itself came to, while its Latin event is tried.
    own: Option<(Cursor, Vec<Value>)>,
}

impl Latin {
    pub(super) fn visit_values(&mut self, visit: &mut impl FnMut(&mut Value)) {
        visit(&mut self.event);
        self.before.visit_values(visit);
        if let Some((cursor, keys)) = &mut self.own {
            cursor.visit_values(visit);
            keys.iter_mut().for_each(visit);
        }
    }
    pub(super) fn tried(&self) -> bool { self.own.is_some() }
}

/// KEY, just read as event AT of its sequence with the cursor BEFORE it:
/// its Latin event.
pub(super) fn of(vm: &mut Vm, key: Value, at: usize, before: Cursor) -> Option<Box<Latin>> {
    let event = event(vm, key)?;
    Some(Box::new(Latin { event, at, before, own: None }))
}

/// The Latin event of the key that typed EVENT, if the last key the host
/// delivered typed it: requeued, it is still that key. A running macro's
/// keys are what was meant already.
pub(crate) fn event(vm: &mut Vm, event: Value) -> Option<Value> {
    let (typed, latin) = vm.reads.foreign.as_deref()?;
    if event.integer_value() != Some(*typed) { return None; }
    let latin = latin.clone();
    if var(vm, Known::ExecutingKbdMacro) != Value::NIL { return None; }
    let latin = latin.key_value(vm)?.ok()?;
    Some(read_char::keyboard_translate(vm, latin))
}

#[derive(Clone, Copy)]
enum Verdict { Keep, Try, Take, Return }

/// The last key read has been looked up and translated: whether to replay
/// the sequence, with its Latin event or with the key again.
pub(super) fn settle<'b>(m: &mut M<'_, 'b>, mut gc: Gc<'_, 'b>, depth: usize) -> Done<bool> {
    if !m.leaf(depth, |vm, depth| vm.reads.sequence(depth).latin.is_some()) { return Ok(false); }
    let refused = refused(m, gc.by_ref(), depth)?;
    let (replay, taken) = m.leaf((depth, refused), |vm, (depth, refused)| {
        let verdict = verdict(vm, depth, refused);
        let f = vm.reads.sequence(depth);
        match verdict {
            Verdict::Keep => {}
            Verdict::Try => f.try_latin(),
            Verdict::Return => f.refuse_latin(),
            Verdict::Take => return (false, true),
        }
        (!matches!(verdict, Verdict::Keep), false)
    });
    if taken { take(m, gc, depth)?; }
    Ok(replay)
}

fn verdict(vm: &mut Vm, depth: usize, refused: bool) -> Verdict {
    let f = vm.reads.sequence(depth);
    let Some(latin) = &f.latin else { return Verdict::Keep };
    let (tried, at, c, key) = (latin.tried(), latin.at, f.cursor, f.key);
    if c.n < c.mock { return Verdict::Keep; }
    if c.binding == Value::NIL {
        let settled = c.scans[KEYTRAN].start >= c.n;
        // Its lower case comes first, and the help key ends a prefix.
        if settled && var(vm, Known::TranslateUpperCaseKeyBindings) != Value::NIL
            && unshifted(&mut Leaf::new(vm), key).is_some() { return Verdict::Keep; }
        let (help, events) = (var(vm, Known::HelpChar), var(vm, Known::HelpEventList));
        if c.n > 1 && help_event_p(&Leaf::new(vm), key, help, events) { return if tried { Verdict::Take } else { Verdict::Keep }; }
        let text = at == 0 && key.integer_value().is_none_or(|c| c & MODIFIERS == 0);
        if !tried && (!settled || text) { return Verdict::Keep; }
    }
    match (refused, tried) {
        (true, true) => Verdict::Return,
        (true, false) => Verdict::Try,
        (false, true) => Verdict::Take,
        (false, false) => Verdict::Keep,
    }
}

/// Whether the binding takes no key: none, `undefined`, or a command that
/// says so, by remapping too. Inserting the Latin letter is no command the
/// key could have meant.
fn refused<'b>(m: &mut M<'_, 'b>, gc: Gc<'_, 'b>, depth: usize) -> Done<bool> {
    let known = m.leaf(depth, |vm, depth| {
        let binding = vm.reads.sequence(depth).cursor.binding;
        if binding == Value::NIL { return Some(true); }
        (Leaf::new(vm).kind(binding) != Kind::Symbol).then_some(false)
    });
    if let Some(known) = known { return Ok(known); }
    keyremap::remap(m, gc, depth)?;
    Ok(m.leaf(depth, |vm, depth| {
        let remapped = vm.reads.act(depth).result;
        let f = vm.reads.sequence(depth);
        let tried = f.latin.as_ref().is_some_and(|latin| latin.tried());
        let command = if remapped == Value::NIL { f.cursor.binding } else { remapped };
        let refuses = vm.known_symbol(Known::RomacsRefusesKey);
        command == vm.known_symbol(Known::Undefined)
            || tried && command == vm.known_symbol(Known::SelfInsertCommand)
            || Leaf::new(vm).kind(command) == Kind::Symbol
                && Leaf::new(vm).symbol_property(command, refuses).is_ok_and(|value| value != Value::NIL)
    }))
}

/// The Latin event is the sequence's: the macro being defined, whose last
/// event is the key, has it too, so that it replays under any layout.
fn take<'b>(m: &mut M<'_, 'b>, gc: Gc<'_, 'b>, depth: usize) -> Done<()> {
    step(m, gc, depth, depth, |vm, depth| {
        let f = vm.reads.sequence(depth);
        let (typed, latin) = (f.raw.last().copied(), f.latin.take());
        let Some(latin) = latin else { return Ok(()) };
        if var(vm, Known::DefiningKbdMacro) == Value::NIL { return Ok(()); }
        let events = var(vm, Known::RomacsKbdMacroEvents);
        match Leaf::new(vm).pair(events) {
            Some((last, rest)) if Some(last) == typed => {
                let events = Leaf::new(vm).cons(latin.event, rest);
                store(vm, depth, Known::RomacsKbdMacroEvents, events)
            }
            _ => Ok(()),
        }
    })
}

impl super::KeyseqFrame {
    fn try_latin(&mut self) {
        let Some(latin) = &mut self.latin else { return };
        latin.own = Some((self.cursor, self.keybuf.clone()));
        self.cursor = latin.before;
        self.keybuf.truncate(latin.at);
        self.keybuf.push(latin.event);
        self.cursor.mock = self.keybuf.len();
    }

    fn refuse_latin(&mut self) {
        let Some((cursor, keys)) = self.latin.take().and_then(|latin| latin.own) else { return };
        self.cursor = cursor;
        self.keybuf = keys;
        self.cursor.mock = self.keybuf.len();
    }
}
