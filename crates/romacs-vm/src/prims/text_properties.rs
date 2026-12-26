//! Bulk edits reuse native annotation storage to preserve run ordering.
use super::change::{self, Resume, position};
use super::{Fault, Leaf, Next, Step, Value};
use crate::buffer::PropertyEdit;
use crate::prim::leaf::{PropertyBegin, Retry};

// Saved registers of a property change waiting on its hooks:
//   [KIND, BEG, END, ARG, BUFFER, CHARS, PLIST, START, END-MARKER, POSITION, LENGTH]
// KIND is 0 add, 1 set, 2 remove, 3 put, 4/5 face prepend/append, 6
// remove-list; BEG and END the validated positions (markers the hooks move
// do not move the edit); ARG the plist, the names to remove as a list, or
// the face; then GNU's retry state (Retry).
fn edit_of(cx: &Leaf<'_>, kind: usize, arg: Value) -> PropertyEdit {
    match kind {
        0 | 3 => PropertyEdit::Add(arg),
        1 => PropertyEdit::Set(arg),
        4 | 5 => PropertyEdit::Face { face: arg, append: kind == 5 },
        _ => {
            let mut names = Vec::new();
            let mut tail = arg;
            while let Some((name, rest)) = cx.pair(tail) { names.push(name); tail = rest; }
            PropertyEdit::Remove(names)
        }
    }
}

fn property_change(cx: &mut Leaf<'_>, kind: usize, start: Value, end: Value, arg: Value, object: Value) -> Next {
    let edit = edit_of(cx, kind, arg);
    property_edit(cx, kind, &edit, start, end, |_| arg, object)
}

/// EDIT of kind KIND begun: done at once, or waiting on its hooks with ARG
/// in its registers, which is made only then.
fn property_edit(cx: &mut Leaf<'_>, kind: usize, edit: &PropertyEdit, start: Value, end: Value, arg: impl FnOnce(&mut Leaf<'_>) -> Value, object: Value) -> Next {
    let put = matches!(kind, 3..=5);
    let kind = Value::expect_fixnum(kind);
    match cx.property_begin(edit, start, end, object)? {
        PropertyBegin::Done(value) => Ok(Step::Done(if put { Value::NIL } else { value })),
        PropertyBegin::Hooks { buffer, start: beg, end: stop, prepared, retry } => {
            // The hooks run in the text's buffer (textprop.c:85).
            if buffer != cx.current_buffer()? {
                cx.hold_current_buffer();
                cx.return_to_buffer(buffer)?;
            }
            let caller = [kind, Value::expect_fixnum(beg), Value::expect_fixnum(stop), arg(cx), buffer,
                cx.bigint(retry.chars.into()), retry.plist, retry.start, retry.end,
                Value::expect_fixnum(retry.position), Value::expect_fixnum(retry.length)];
            let next = change::before_then(cx, beg, stop, None, &prepared, Resume::PropertyEdit, &caller);
            change::unbound_if_done(cx, next)
        }
    }
}

/// The before entry's continuation: [PRESERVE, OVERLAYS, REGISTERS..].
pub(super) fn changed(cx: &mut Leaf<'_>, _: Value, resumed: &[Value]) -> Next {
    let (overlays, saved) = (resumed[1], &resumed[2..]);
    let kind = saved[0].saved_index();
    let edit = edit_of(cx, kind, saved[3]);
    let chars = cx.bigint_value(saved[5]).and_then(|n| u64::try_from(n).ok()).expect("chars register");
    let retry = Retry { chars, plist: saved[6], start: saved[7], end: saved[8], position: position(saved[9])?, length: position(saved[10])? };
    let Some((beg, end)) = cx.property_finish(&edit, saved[1], saved[2], saved[4], &retry, kind != 6)? else {
        return Ok(Step::Done(Value::NIL));
    };
    let value = Value::from_bool(!matches!(kind, 3..=5));
    change::after_then(cx, beg, end, end - beg, overlays, Resume::Saved, &[value])
}

defsubr! { name = "add-text-properties", gnu = "textprop.c:1296", effect = Global,
fn add_text_properties(cx, start: Value, end: Value, properties: Value; optional object: Value) -> Next {
    property_change(cx, 0, start, end, properties, object)
}}

defsubr! { name = "set-text-properties", gnu = "textprop.c:1330", effect = Global,
fn set_text_properties(cx, start: Value, end: Value, properties: Value; optional object: Value) -> Next {
    property_change(cx, 1, start, end, properties, object)
}}

// The names are PROPERTIES' keys: every other element, walked by cddr.
defsubr! { name = "remove-text-properties", gnu = "textprop.c:1554", effect = Global,
fn remove_text_properties(cx, start: Value, end: Value, properties: Value; optional object: Value) -> Next {
    let mut names = Vec::new();
    let mut tail = properties;
    for _ in 0..=cx.list_limit() {
        let Some((name, rest)) = cx.pair(tail) else { break };
        names.push(name);
        tail = cx.pair(rest).map_or(Value::NIL, |(_, next)| next);
    }
    let names = cx.list(&names);
    property_change(cx, 2, start, end, names, object)
}}

defsubr! { name = "remove-list-of-text-properties", gnu = "textprop.c:1683", effect = Global,
fn remove_list_of_text_properties(cx, start: Value, end: Value, list_of_properties: Value; optional object: Value) -> Next {
    let mut names = Vec::new();
    let mut tail = list_of_properties;
    for _ in 0..=cx.list_limit() {
        let Some((name, rest)) = cx.pair(tail) else { break };
        names.push(name);
        tail = rest;
    }
    let names = cx.list(&names);
    property_change(cx, 6, start, end, names, object)
}}

defsubr! { name = "get-char-property-and-overlay", gnu = "textprop.c:695", effect = Reads,
fn get_char_property_and_overlay(cx, position: Value, prop: Value; optional object: Value) {
    cx.get_char_property_and_overlay(position, prop, object)
}}

defsubr! { name = "get-pos-property", gnu = "editfns.c:275", effect = Reads,
fn get_pos_property(cx, position: Value, prop: Value; optional object: Value) {
    cx.get_pos_property(position, prop, object)
}}

// Fput_text_property: add_text_properties_1 with (PROPERTY VALUE), always nil.
defsubr! { name = "put-text-property", gnu = "textprop.c:1314", effect = Global,
fn put_text_property(cx, start: Value, end: Value, property: Value, value: Value; optional object: Value) -> Next {
    let plist = |cx: &mut Leaf<'_>| { let tail = cx.cons(value, Value::NIL); cx.cons(property, tail) };
    property_edit(cx, 3, &PropertyEdit::Put(property, value), start, end, plist, object)
}}

// Fadd_face_text_property: FACE prepended (or with APPENDP appended) to each
// character's face, nondestructively; always nil.
defsubr! { name = "add-face-text-property", gnu = "textprop.c:1345", effect = Global,
fn add_face_text_property(cx, start: Value, end: Value, face: Value; optional appendp: Value, object: Value) -> Next {
    property_change(cx, if appendp == Value::NIL { 4 } else { 5 }, start, end, face, object)
}}

defsubr! { name = "next-single-property-change", gnu = "textprop.c:1017", effect = Reads,
fn next_single_property_change(cx, position: Value, prop: Value; optional object: Value, limit: Value) {
    cx.next_single_property_change(position, prop, object, limit)
}}

defsubr! { name = "previous-property-change", gnu = "textprop.c:1066", effect = Reads,
fn previous_property_change(cx, position: Value; optional object: Value, limit: Value) {
    if limit == Value::TRUE {
        return Err(Fault::Error("raw text-property interval boundaries (LIMIT t) are not implemented".into()));
    }
    cx.previous_property_change(position, None, object, limit)
}}

defsubr! { name = "previous-single-property-change", gnu = "textprop.c:1114", effect = Reads,
fn previous_single_property_change(cx, position: Value, prop: Value; optional object: Value, limit: Value) {
    cx.previous_property_change(position, Some(prop), object, limit)
}}
