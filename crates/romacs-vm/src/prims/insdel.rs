//! GNU insdel.c through editfns.c, buffer.c and cmds.c: insert and its
//! variants, delete-region, delete-and-extract-region, erase-buffer,
//! delete-char and self-insert-command. Each change is GNU's: prepare (its
//! checks, prim/leaf/insdel.rs), the native before entry (prims/change.rs),
//! the edit with its undo records, then the native after entry.
//!
//! The Lisp half (lisp/vm/insdel.el) is installed by one `Step::Call` of
//! `eval` the first time a change needs it, as minibuf.rs installs its own:
//! a bare `Vm::new()` stays bare.
use super::{Fault, Kind, Leaf, Next, Step, Then, Value};
use crate::coordinates::text_count;
use crate::known::Known;
use super::change::{self, Entered, Resume, position};
use super::compareseq;

/// Whether the Lisp half must be installed before a change runs Lisp.
pub(crate) fn half_missing(cx: &mut Leaf<'_>) -> std::result::Result<bool, Fault> {
    let helper = cx.known_symbol(Known::ChangeLock);
    Ok(cx.symbol_function(helper)? == Value::NIL)
}

/// Install the Lisp half, then continue with THEN and SAVED.
pub(crate) fn install_half(cx: &mut Leaf<'_>, then: Then, saved: Vec<Value>) -> Next {
    let form = super::lisp_half(cx, "vm/insdel.el")?;
    Ok(Step::Call { f: cx.intern("eval"), args: vec![form, Value::TRUE], then, saved })
}

/// Enter a Lisp operation now or resume it with its arguments after
/// installation. Resolve its symbol only once the Lisp half is present.
pub(super) fn with_half(cx: &mut Leaf<'_>, args: &[Value], operation: Then) -> Next {
    if half_missing(cx)? {
        let saved = cx.step_vec(args);
        install_half(cx, operation, saved)
    } else {
        operation(cx, Value::NIL, args)
    }
}

fn lisp_operation(cx: &mut Leaf<'_>, name: &str, args: &[Value], then: Then) -> Step {
    Step::Call { f: cx.intern(name), args: args.to_vec(), then, saved: vec![] }
}

// Registers of an insertion between its steps:
//   [KIND, NEXT, OPOINT, BEHIND, IN-FRONT, ARGS...]
// KIND bit 0 is inherit, bit 1 before-markers and bit 2 printed output;
// NEXT indexes the argument being inserted, each one a change of its own as
// general_insert_function makes it; OPOINT is point before its hooks, where
// insert_from_string's after-change starts (a character's, as insdel.c
// insert's, and printed output's, as print_finish's, start at point less
// the inserted length after the edit); BEHIND and IN-FRONT the text's
// insert hooks prepare met. The registers are traced across the Lisp calls.
const ARGS: usize = 5;

/// Charge short strings and integers together. The repeated chunks of
/// insert-char share a string until the first hook can run.
fn check_byte_arguments(cx: &mut Leaf<'_>, args: &[Value]) -> std::result::Result<(), Fault> {
    let mut previous = None;
    let mut work = 0;
    for &arg in args {
        work += std::mem::size_of::<Value>();
        if let Some(code) = super::str::char_code(arg) {
            crate::insdel::integer_octet(code).map_err(Fault::Error)?;
        } else if let Some(view) = cx.string_ref(arg) {
            work += view.bytes().len();
            if previous != Some(arg) {
                cx.check_byte_text(arg)?;
                previous = Some(arg);
            }
        } else {
            return Err(Fault::Wrong("char-or-string-p", arg));
        }
        if work >= crate::quit::KERNEL_CHUNK {
            cx.quittable(Leaf::native_poll)?;
            work = 0;
        }
    }
    Ok(())
}

fn insert_family(cx: &mut Leaf<'_>, kind: i64, args: &[Value]) -> Next {
    if !args.is_empty() && !cx.buffer_multibyte()? {
        check_byte_arguments(cx, args)?;
    }
    let mut saved = cx.step_vec(&[Value::expect_fixnum(kind), Value::expect_fixnum(0), Value::NIL, Value::NIL, Value::NIL]);
    saved.extend_from_slice(args);
    insert_from(cx, saved)
}

/// Insert the arguments from NEXT on, each prepared, edited and signalled.
/// SAVED, a `step_vec`, goes back to the pool unless a step took a copy.
fn insert_from(cx: &mut Leaf<'_>, mut saved: Vec<Value>) -> Next {
    loop {
        let next = saved[1].saved_index();
        let Some(&arg) = saved.get(ARGS + next) else {
            let kind = saved[0].integer_value().unwrap_or(0);
            cx.give_step_vec(saved);
            return insert_finished(cx, kind);
        };
        // A plain string where no Lisp runs goes in quietly, as the `insert'
        // op puts it: before markers or not, with no bracket.
        let kind = saved[0].integer_value().unwrap_or(0);
        if kind & !2 == 0 && cx.quiet_insert_value(arg, kind & 2 != 0)? {
            saved[1] = Value::expect_fixnum(next + 1);
            continue;
        }
        let character = arg.integer_value().is_some_and(|c| (0..=i64::from(crate::lstring::MAX_CHAR)).contains(&c));
        if !character {
            match cx.string_chars(arg) {
                Some(0) => { saved[1] = Value::expect_fixnum(next + 1); continue; }
                Some(_) => {}
                None => return Err(Fault::Wrong("char-or-string-p", arg)),
            }
        }
        let point = cx.point_char()?;
        let prepared = cx.prepare_change(point, point)?;
        saved[2..ARGS].copy_from_slice(&[Value::expect_fixnum(point), prepared.behind, prepared.in_front]);
        let overlays = match change::before(cx, point, point, None, &prepared, Resume::InsertEdit, &saved)? {
            Entered::Called(step) => { cx.give_step_vec(saved); return Ok(step) }
            Entered::Done(_, overlays) => overlays,
        };
        if let Entered::Called(step) = insert_one(cx, &mut saved, overlays)? { cx.give_step_vec(saved); return Ok(step); }
    }
}

/// The insertion itself, then its after entry.
fn insert_one(cx: &mut Leaf<'_>, saved: &mut [Value], overlays: Value) -> std::result::Result<Entered, Fault> {
    let kind = saved[0].integer_value().expect("insert kind");
    let next = saved[1].saved_index();
    let arg = saved[ARGS + next];
    if !cx.insert_plain(arg, kind & 1 != 0, kind & 2 != 0)? { cx.insert_change(arg, kind & 1 != 0, kind & 2 != 0)?; }
    saved[1] = Value::expect_fixnum(next + 1);
    let point = cx.point_char()?;
    let start = match cx.string_chars(arg) {
        Some(_) if kind & 4 == 0 => position(saved[2])?,
        length => point - text_count(length.unwrap_or(1)),
    };
    // The last argument of an insertion that runs nothing after it.
    let last = ARGS + next + 1 == saved.len() && kind & SELF_INSERT == 0;
    let resume = if last { Resume::Nil } else { Resume::InsertNext };
    change::after(cx, start, point, 0, saved[3], saved[4], overlays, resume, saved)
}

/// The before entry's continuation: [PRESERVE, OVERLAYS, REGISTERS..].
pub(super) fn insert_edit(cx: &mut Leaf<'_>, _: Value, resumed: &[Value]) -> Next {
    let mut saved = cx.step_vec(&resumed[2..]);
    match insert_one(cx, &mut saved, resumed[1])? {
        Entered::Called(step) => { cx.give_step_vec(saved); Ok(step) }
        Entered::Done(..) => insert_from(cx, saved),
    }
}

/// The after entry's continuation.
pub(super) fn insert_next(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    let saved = cx.step_vec(saved);
    insert_from(cx, saved)
}

defsubr! { name = "insert", gnu = "editfns.c:1354", effect = Global,
fn insert(cx; rest args) -> Next {
    insert_family(cx, 0, args)
}}

defsubr! { name = "insert-and-inherit", gnu = "editfns.c:1377", effect = Global,
fn insert_and_inherit(cx; rest args) -> Next {
    insert_family(cx, 1, args)
}}

defsubr! { name = "insert-before-markers", gnu = "editfns.c:1397", effect = Global,
fn insert_before_markers(cx; rest args) -> Next {
    insert_family(cx, 2, args)
}}

defsubr! { name = "insert-before-markers-and-inherit", gnu = "editfns.c:1422", effect = Global,
fn insert_before_markers_and_inherit(cx; rest args) -> Next {
    insert_family(cx, 3, args)
}}

defsubr! { name = "romacs--insert-printed", gnu = "print.c:202", effect = Global,
fn insert_printed(cx, text: Value) -> Next {
    insert_family(cx, 4, &[text])
}}

// Registers of a deletion: [EXTRACT, LENGTH] until its edit, then
// [RESULT]. The before entry relocates FROM, as GNU's preserve_ptr; the
// deletion is then LENGTH characters from there, cut at ZV.

/// `del_range_1` for FROM..TO (FROM < TO, validated): prepare, the before
/// entry, the deletion, the after entry. EXTRACT returns the text.
fn delete_steps(cx: &mut Leaf<'_>, extract: bool, from: i64, to: i64) -> Next {
    let prepared = cx.prepare_change(from, to)?;
    let caller = [Value::from_bool(extract), Value::expect_fixnum(to - from)];
    match change::before(cx, from, to, Some(from), &prepared, Resume::DeleteEdit, &caller)? {
        Entered::Called(step) => Ok(step),
        Entered::Done(preserve, overlays) => delete_one(cx, &caller, preserve, overlays),
    }
}

/// The before entry's continuation: [PRESERVE, OVERLAYS, EXTRACT, LENGTH].
pub(super) fn delete_edit(cx: &mut Leaf<'_>, _: Value, resumed: &[Value]) -> Next {
    delete_one(cx, &resumed[2..], resumed[0], resumed[1])
}

fn delete_one(cx: &mut Leaf<'_>, caller: &[Value], preserve: Value, overlays: Value) -> Next {
    let extract = caller[0] != Value::NIL;
    let from = position(preserve)?;
    let (_, _, zv) = cx.point_extent()?;
    let to = zv.min(from + position(caller[1])?);
    let text = cx.delete_change(from, to, extract)?;
    let result = if extract { text } else { Value::NIL };
    match change::after(cx, from, from, to - from, Value::NIL, Value::NIL, overlays, Resume::Saved, &[result])? {
        Entered::Called(step) => Ok(step),
        Entered::Done(..) => Ok(Step::Done(result)),
    }
}

defsubr! { name = "delete-region", gnu = "editfns.c:2681", effect = Global,
fn delete_region(cx, start: Value, end: Value) -> Next {
    let (from, to) = cx.validate_region(start, end)?;
    if from == to { return Ok(Step::Done(Value::NIL)); }
    delete_steps(cx, false, from, to)
}}

defsubr! { name = "delete-and-extract-region", gnu = "editfns.c:2692", effect = Global,
fn delete_and_extract_region(cx, start: Value, end: Value) -> Next {
    let (from, to) = cx.validate_region(start, end)?;
    if from == to { return Ok(Step::Done(cx.byte_string(&[]))); }
    delete_steps(cx, true, from, to)
}}

// A storage change claims the text but does not run ordinary edit hooks.
defsubr! { name = "set-buffer-multibyte", gnu = "buffer.c:2743", effect = Global,
fn set_buffer_multibyte(cx, flag: Value) -> Next {
    let vm = cx.vm_mut();
    let index = vm.buffer_index().map_err(Fault::Error)?;
    if vm.buffer_text_p() != (flag != Value::NIL) {
        vm.claim_write(index, "text")?;
    }
    Ok(Step::Done(cx.buffer_kernel(crate::Primitive::SetMultibyte, &[flag])?))
}}

// Ferase_buffer: widen, then del_range (BEG, Z).
defsubr! { name = "erase-buffer", gnu = "buffer.c:2484", effect = Global,
fn erase_buffer(cx) -> Next {
    // A later refusal in delete_steps would leave the writer widened.
    claim_text(cx)?;
    cx.widen_current()?;
    let (_, begv, zv) = cx.point_extent()?;
    if begv == zv { return Ok(Step::Done(Value::NIL)); }
    delete_steps(cx, false, begv, zv)
}}

// Fcombine_after_change_execute: only the Lisp half defers changes, so
// without it none are pending.
defsubr! { name = "combine-after-change-execute", gnu = "insdel.c:2475", effect = Global,
fn combine_after_change_execute(cx) -> Next {
    if half_missing(cx)? { return Ok(Step::Done(Value::NIL)); }
    Ok(Step::Call { f: cx.intern("romacs--combine-after-change-execute"), args: vec![], then: super::RETURN_NIL, saved: vec![] })
}}

// Fdelete_char: undo-auto-amalgamate for a single character, then
// del_range from point, or kill-forward-chars with KILLFLAG.
defsubr! { name = "delete-char", gnu = "cmds.c:221", effect = Global,
fn delete_char(cx, n: Value; optional killflag: Value) -> Next {
    let count = n.integer_value().ok_or_else(|| Fault::Wrong("fixnump", n))?;
    // After calling Lisp the deletion resumes in a non-parking continuation.
    if count.abs() == 1 { claim_text(cx)?; }
    if count.abs() < 2 && !amalgamate(cx)? {
        return Ok(Step::Call { f: cx.known_symbol(Known::UndoAutoAmalgamate), args: vec![], then: delete_chars, saved: vec![n, killflag] });
    }
    delete_chars(cx, Value::NIL, &[n, killflag])
}}

fn delete_chars(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    let n = saved[0].integer_value().expect("checked count");
    if saved[1] != Value::NIL {
        return Ok(Step::Call { f: cx.intern("kill-forward-chars"), args: vec![saved[0]], then: super::RETURN_NIL, saved: vec![] });
    }
    let (point, begv, zv) = cx.point_extent()?;
    let pos = point + n;
    if pos < begv { return Err(Fault::Signal(cx.intern("beginning-of-buffer"), Value::NIL)); }
    if pos > zv { return Err(Fault::Signal(cx.intern("end-of-buffer"), Value::NIL)); }
    if pos == point { return Ok(Step::Done(Value::NIL)); }
    delete_steps(cx, false, pos.min(point), pos.max(point))
}

// simple.el's command for a VM without it; simple.el's own definition
// replaces this one when it loads.
defsubr! { name = "delete-backward-char", gnu = "simple.el:1478", effect = Global,
fn delete_backward_char(cx, n: Value; optional killflag: Value) -> Next {
    let count = n.integer_value().ok_or_else(|| Fault::Wrong("fixnump", n))?;
    let n = Value::integer(-count).map_err(Fault::Error)?;
    Ok(Step::Call { f: cx.intern("delete-char"), args: vec![n, killflag], then: super::RETURN_NIL, saved: vec![] })
}}

fn claim_text(cx: &mut Leaf<'_>) -> std::result::Result<(), Fault> {
    let index = cx.vm_mut().buffer_index().map_err(Fault::Error)?;
    cx.vm_mut().claim_write(index, "text")
}

/// `insert_family`'s KIND bit for self-insert-command: once inserted, run
/// `post-self-insert-hook` when it is non-nil.
const SELF_INSERT: i64 = 8;

// Fself_insert_command (cmds.c:263). One character, untranslated, is
// inserted here: `undo-auto-amalgamate', then internal_self_insert's
// insertion with inheritance and `post-self-insert-hook', when nothing in
// between is a choice Lisp makes (`plain_self_insert'). Repetition counts
// other than 1, a translation table, non-characters and a selection of
// bytes to replace take the Lisp half's `romacs--self-insert'. An omitted C
// is the character typed: text, where an integer C can name a byte.
defsubr! { name = "self-insert-command", gnu = "cmds.c:263", effect = Global,
fn self_insert_command(cx, n: Value; optional c: Value) -> Next {
    let count = n.integer_value().ok_or_else(|| Fault::Wrong("fixnump", n))?;
    // The claim of the text before the undo amalgamation writes anything.
    claim_text(cx)?;
    let event = cx.known_symbol(Known::LastCommandEvent);
    let typed = c == Value::NIL;
    let c = if typed { cx.variable_value(event)?.unwrap_or(Value::NIL) } else { cx.store_variable(event, c)?; c };
    if count < 0 { return Err(Fault::Error(format!("Negative repetition argument {count}"))); }
    let character = super::str::char_code(c);
    let table = cx.known_symbol(Known::TranslationTableForInput);
    if count == 1 && let Some(code) = character && !selection_claimed(cx)?
        && cx.variable_value(table)?.unwrap_or(Value::NIL) == Value::NIL {
        if typed { typed_character(cx, code)?; } else { insertion_character(cx, code)?; }
        if !amalgamate(cx)? {
            return Ok(Step::Call { f: cx.known_symbol(Known::UndoAutoAmalgamate), args: vec![], then: self_insert_char, saved: vec![c] });
        }
        return self_insert_char(cx, Value::NIL, &[c]);
    }
    let typed = if typed { Value::TRUE } else { Value::NIL };
    with_half(cx, &[n, c, typed], |cx, _, args| {
        Ok(lisp_operation(cx, "romacs--self-insert", args, super::RETURN_NIL))
    })
}}

/// Whether the command being run may have a selection of bytes to replace
/// here (simple.el `romacs--selection-claim'), which the Lisp then settles.
pub(super) fn selection_claimed(cx: &mut Leaf<'_>) -> std::result::Result<bool, Fault> {
    Ok(!super::command_twins::nil(cx, Known::SelectionClaim)? && !cx.buffer_multibyte()?)
}

/// Refuse a typed character that the current buffer cannot hold as text.
fn typed_character(cx: &mut Leaf<'_>, code: u32) -> std::result::Result<(), Fault> {
    if code >= 128 && !cx.buffer_multibyte()? { crate::insdel::text_octet(code).map_err(Fault::Error)?; }
    Ok(())
}

/// Keep the integer's byte meaning when make-string or insert-char
/// packs repetitions into a multibyte string.
pub(super) fn insertion_character(cx: &mut Leaf<'_>, code: u32) -> std::result::Result<u32, Fault> {
    if code < 128 || cx.buffer_multibyte()? { return Ok(code); }
    let byte = crate::insdel::integer_octet(code).map_err(Fault::Error)?;
    Ok(romacs_regex::emacs_char::unibyte_to_char(byte))
}

// Return the character to use for CHARACTER in an insertion string.
// In a unibyte buffer, map integers 128 through 255 to raw-byte
// characters and signal an error for characters that cannot fit.
defsubr! { name = "romacs--insertion-character", gnu = "romacs:insdel", effect = Reads,
fn checked_insertion_character(cx, character: Value) {
    Ok(Value::expect_fixnum(insertion_character(cx, super::str::character(character)?)?))
}}

/// cmds.c's call of `undo-auto-amalgamate', done here while it and its
/// helper are simple.el's own (`romacs--written-p'): true when done or
/// unbound, false for the Lisp call. It decides before it writes, so a
/// case it leaves to Lisp has changed nothing.
fn amalgamate(cx: &mut Leaf<'_>) -> std::result::Result<bool, Fault> {
    let function = cx.known_symbol(Known::UndoAutoAmalgamate);
    if cx.symbol_function(function)? == Value::NIL { return Ok(true); }
    for name in [Known::UndoAutoAmalgamate, Known::UndoAutoLastBoundaryAmalgamatingNumber] {
        if !cx.original_function(name) { return Ok(false); }
    }
    let cause_symbol = cx.known_symbol(Known::UndoAutoLastBoundaryCause);
    let Some(cause) = cx.variable_value(cause_symbol)? else { return Ok(false) };
    let (count, buffers) = cx.pair(cause).unwrap_or((Value::NIL, Value::NIL));
    let Some(plan) = amalgamation_plan(cx, count, buffers)? else { return Ok(false) };
    // A watched variable among those written is left to the Lisp, whose
    // setqs its watchers hear in order: decided before anything is written.
    if !cx.plain_variable(Known::UndoAutoThisCommandAmalgamating)
        || (plan == Amalgamation::Pop && !cx.plain_variable(Known::BufferUndoList))
        || (plan == Amalgamation::Reset && !cx.plain_variable(Known::UndoAutoLastBoundaryCause)) {
        return Ok(false);
    }
    let flag = cx.known_symbol(Known::UndoAutoThisCommandAmalgamating);
    cx.variable_set(flag, Value::TRUE)?;
    match plan {
        Amalgamation::Pop => {
            let mut tail = buffers;
            while let Some((buffer, rest)) = cx.pair(tail) {
                if let Some(list) = cx.buffer_undo_list(buffer)
                    && let Some((head, after)) = cx.pair(list)
                    && head == Value::NIL {
                    cx.set_buffer_undo_list(buffer, after);
                }
                tail = rest;
            }
        }
        Amalgamation::Reset => cx.variable_set(cause_symbol, Value::expect_fixnum(0))?,
        Amalgamation::Flag => {}
    }
    Ok(true)
}

/// What `undo-auto-amalgamate` does after setting its flag.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Amalgamation { Flag, Pop, Reset }

/// The amalgamation for a cause of COUNT amalgamating commands and the
/// changed BUFFERS: pop each one's leading boundary while under the limit
/// and the command repeats, else reset the cause; None for the Lisp.
fn amalgamation_plan(cx: &mut Leaf<'_>, count: Value, buffers: Value) -> std::result::Result<Option<Amalgamation>, Fault> {
    if count == Value::NIL { return Ok(Some(Amalgamation::Flag)); }
    let value = |cx: &mut Leaf<'_>, name: Known| -> std::result::Result<Option<Value>, Fault> {
        let symbol = cx.known_symbol(name);
        cx.variable_value(symbol)
    };
    let limit = value(cx, Known::AmalgamatingUndoLimit)?.and_then(Value::integer_value);
    let (Some(count), Some(limit)) = (count.integer_value(), limit) else { return Ok(None) };
    let (Some(this), Some(last)) = (value(cx, Known::ThisCommand)?, value(cx, Known::LastCommand)?) else {
        return Ok(None);
    };
    if !(count < limit && this == last) { return Ok(Some(Amalgamation::Reset)); }
    let mut tail = buffers;
    for _ in 0..4096 {
        let Some((_, rest)) = cx.pair(tail) else { break };
        tail = rest;
    }
    Ok((tail == Value::NIL).then_some(Amalgamation::Pop))
}

/// `internal_self_insert` of character SAVED[0] once: natively when
/// `plain_self_insert`, else the Lisp half's `romacs--internal-self-insert`.
fn self_insert_char(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    let c = saved[0];
    if plain_self_insert(cx, c)? {
        // With no intervals around, inheriting is a plain insertion.
        let code = c.integer_value().and_then(|n| u32::try_from(n).ok()).and_then(char::from_u32);
        if let Some(ch) = code && cx.quiet_insert_str(ch.encode_utf8(&mut [0; 4]))? {
            return insert_finished(cx, SELF_INSERT);
        }
        return insert_family(cx, 1 | SELF_INSERT, &[c]);
    }
    if half_missing(cx)? { return install_half(cx, self_insert_char, saved.to_vec()); }
    let args = cx.step_vec(&[c, Value::expect_fixnum(1)]);
    Ok(Step::Call { f: cx.intern("romacs--internal-self-insert"), args, then: self_inserted, saved: Vec::new() })
}

/// `Fself_insert_command` after `internal_self_insert`'s value: 2 ends the
/// command's undo amalgamation.
fn self_inserted(cx: &mut Leaf<'_>, value: Value, _: &[Value]) -> Next {
    if value.integer_value() == Some(2) {
        let amalgamating = cx.known_symbol(Known::UndoAutoThisCommandAmalgamating);
        cx.variable_set(amalgamating, Value::NIL)?;
    }
    Ok(Step::Done(Value::NIL))
}

/// Whether `internal_self_insert` of C once calls no Lisp but its hooks: no
/// overwriting, no abbrev to expand and no auto-fill after C.
fn plain_self_insert(cx: &mut Leaf<'_>, c: Value) -> std::result::Result<bool, Fault> {
    let value = |cx: &mut Leaf<'_>, name: Known| -> std::result::Result<Value, Fault> {
        let symbol = cx.known_symbol(name);
        Ok(cx.variable_value(symbol)?.unwrap_or(Value::NIL))
    };
    if value(cx, Known::OverwriteMode)? != Value::NIL {
        let (point, _, zv) = cx.point_extent()?;
        if point < zv { return Ok(false); }
    }
    if value(cx, Known::AbbrevMode)? != Value::NIL { return Ok(false); }
    if value(cx, Known::AutoFillFunction)? == Value::NIL { return Ok(true); }
    let chars = value(cx, Known::AutoFillChars)?;
    let Some(code) = c.index_value() else { return Ok(false) };
    let fills = if cx.kind(chars) == Kind::CharTable {
        cx.char_table_element(chars, code)? != Value::NIL
    } else {
        code == usize::from(b' ') || code == usize::from(b'\n')
    };
    Ok(!fills)
}

/// The end of an insertion: self-insert-command's `post-self-insert-hook`.
fn insert_finished(cx: &mut Leaf<'_>, kind: i64) -> Next {
    if kind & SELF_INSERT != 0 {
        let hook = cx.known_symbol(Known::PostSelfInsertHook);
        return super::hook_walk::run_hook(cx, hook);
    }
    Ok(Step::Done(Value::NIL))
}

// Freplace_region_contents's region check; the rest is the Lisp half's
// `romacs--replace-region-contents', over the substrate below: GNU's
// comparison (`romacs--replace-runs'), one replace_range
// (`romacs--replace-range') per change run with modification hooks bound
// off, and one prepare (`romacs--prepare-change') and after-change for the
// whole region.
defsubr! { name = "replace-region-contents", gnu = "editfns.c:1922", effect = Global,
fn replace_region_contents(cx, beg: Value, end: Value, source: Value; optional max_secs: Value, max_costs: Value, inherit: Value) -> Next {
    let (from, to) = cx.validate_region(beg, end)?;
    let args = [Value::expect_fixnum(from), Value::expect_fixnum(to), source, max_secs, max_costs, inherit];
    with_half(cx, &args, |cx, _, args| {
        Ok(lisp_operation(cx, "romacs--replace-region-contents", args, super::RETURNED))
    })
}}

// validate_region for the Lisp half: (FROM . TO) of the current buffer.
defsubr! { name = "romacs--validate-region", gnu = "buffer.c:2504", effect = Reads,
fn validate_region_pair(cx, beg: Value, end: Value) {
    let (from, to) = cx.validate_region(beg, end)?;
    Ok(cx.cons(Value::expect_fixnum(from), Value::expect_fixnum(to)))
}}

// prepare_to_modify_buffer for BEG..END, for a change Lisp makes: its checks
// and its before entry. The value is the overlay hooks found, for
// `romacs--signal-change'.
defsubr! { name = "romacs--prepare-change", gnu = "insdel.c:2196", effect = Global,
fn prepare_change(cx, beg: Value, end: Value) -> Next {
    let (from, to) = (position(beg)?, position(end)?);
    let prepared = cx.prepare_change(from, to)?;
    change::before_then(cx, from, to, None, &prepared, Resume::Overlays, &[])
}}

pub(super) fn overlays_found(_: &mut Leaf<'_>, _: Value, resumed: &[Value]) -> Next { Ok(Step::Done(resumed[1])) }

// signal_after_change for BEG..END in place of LENGTH characters, a change
// Lisp made: BEHIND and IN-FRONT the insert hooks its insertion met and
// OVERLAYS the overlay hooks its before entry found.
defsubr! { name = "romacs--signal-change", gnu = "insdel.c:2381", effect = Global,
fn signal_change(cx, beg: Value, end: Value, length: Value; optional behind: Value, in_front: Value, overlays: Value) -> Next {
    match change::after(cx, position(beg)?, position(end)?, position(length)?, behind, in_front, overlays, Resume::Nil, &[])? {
        Entered::Called(step) => Ok(step),
        Entered::Done(..) => Ok(Step::Done(Value::NIL)),
    }
}}

// Registers of a replacement between its steps:
//   [LENGTH, SOURCE, ADJUST, BEHIND, IN-FRONT]
// SOURCE is a string or [BUFFER BEG END]; ADJUST moves the match data
// with the change. The before entry relocates FROM, and the replaced text
// is LENGTH characters from there.
//
// replace_range (insdel.c:1463) with its hooks, inheriting no properties.
defsubr! { name = "romacs--replace-range", gnu = "insdel.c:1463", effect = Global,
fn replace_range(cx, from: Value, to: Value, source: Value, adjust: Value) -> Next {
    let (start, end) = (position(from)?, position(to)?);
    check_replacement(cx, source)?;
    let prepared = cx.prepare_change(start, end)?;
    let caller = [Value::expect_fixnum(end - start), source, adjust, prepared.behind, prepared.in_front];
    change::before_then(cx, start, end, Some(start), &prepared, Resume::ReplaceEdit, &caller)
}}

fn replacement_region(cx: &Leaf<'_>, source: Value) -> std::result::Result<(Value, i64, i64), Fault> {
    let field = |i: i64| cx.vector_get(source, Value::expect_fixnum(i));
    Ok((field(0)?, position(field(1)?)?, position(field(2)?)?))
}

fn check_replacement(cx: &mut Leaf<'_>, source: Value) -> std::result::Result<(), Fault> {
    if cx.buffer_multibyte()? { return Ok(()); }
    if cx.is_readable_string(source) { return cx.check_byte_text(source); }
    let (buffer, from, to) = replacement_region(cx, source)?;
    cx.check_byte_region(buffer, from, to)
}

// Return SOURCE, a string or [BUFFER BEG END] replacement, unchanged.
// Signal an error if its text needs encoding in the current byte buffer.
defsubr! { name = "romacs--check-replacement", gnu = "romacs:insdel", effect = Reads,
fn validate_replacement(cx, source: Value) {
    check_replacement(cx, source)?;
    Ok(source)
}}

/// The text a replacement inserts: SOURCE itself, or BUFFER's BEG..END.
fn replacement_text(cx: &mut Leaf<'_>, source: Value) -> std::result::Result<Value, Fault> {
    if cx.string_chars(source).is_some() { return Ok(source); }
    let (buffer, beg, end) = replacement_region(cx, source)?;
    cx.buffer_region_text(buffer, beg, end)
}

/// The before entry's continuation: [PRESERVE, OVERLAYS, REGISTERS..].
pub(super) fn replace_edit(cx: &mut Leaf<'_>, _: Value, resumed: &[Value]) -> Next {
    let (from, overlays) = (position(resumed[0])?, resumed[1]);
    let to = from + position(resumed[2])?;
    let text = replacement_text(cx, resumed[3])?;
    let Some((from, to, inserted)) = cx.replace_change(from, to, text)? else { return Ok(Step::Done(Value::NIL)) };
    let end = from + inserted;
    if resumed[4] != Value::NIL { cx.update_search_regs(from, to, end); }
    match change::after(cx, from, end, to - from, resumed[5], resumed[6], overlays, Resume::Nil, &[])? {
        Entered::Called(step) => Ok(step),
        Entered::Done(..) => Ok(Step::Done(Value::NIL)),
    }
}

/// Character codes as GNU compares them: a unibyte string's bytes above
/// 127 as raw-byte characters (`BUF_FETCH_CHAR_AS_MULTIBYTE`).
fn char_codes(cx: &Leaf<'_>, text: Value) -> std::result::Result<Vec<u32>, Fault> {
    let view = cx.string_view(text)?;
    Ok(if view.is_multibyte() {
        view.chars().collect()
    } else {
        view.bytes().iter().map(|&b| if b < 128 { u32::from(b) } else { u32::from(b) + crate::lstring::BYTE8_OFFSET }).collect()
    })
}

// editfns.c's comparison of BEG..END with SOURCE, a string or
// [BUFFER SBEG SEND]: the change runs, last first, as
// (BEG-A END-A BEG-B END-B) (B positions index a string from 0), or t
// when it took longer than MAX-SECS seconds (nil for no limit) or more
// memory than there is.
defsubr! { name = "romacs--replace-runs", gnu = "editfns.c:2148", effect = Reads,
fn replace_runs(cx, beg: Value, end: Value, source: Value, too_expensive: Value, max_secs: Value) {
    let (min_a, end_a) = (position(beg)?, position(end)?);
    let text = cx.region_text(min_a, end_a)?;
    let a = char_codes(cx, text)?;
    let (min_b, text) = if cx.string_chars(source).is_some() {
        (0, source)
    } else {
        let (buffer, sbeg, send) = replacement_region(cx, source)?;
        (sbeg, cx.buffer_region_text(buffer, sbeg, send)?)
    };
    let b = char_codes(cx, text)?;
    let deadline = if max_secs == Value::NIL { None } else {
        let secs = cx.float_value(max_secs)?;
        // A limit past what a time_t holds is no limit.
        (secs < 9.2e18).then(|| crate::host::monotonic() + std::time::Duration::from_secs_f64(secs.max(0.0)))
    };
    let expensive = isize::try_from(position(too_expensive)?)
        .map_err(|_| Fault::Error("comparison limit out of range".into()))?;
    let compared = cx.quittable(|cx| cx.unless_stopped(|stop| {
        match compareseq::compare(&a, &b, expensive, deadline, &mut || stop.due()) {
            Err(compareseq::Abandoned::Stopped) => None,
            compared => Some(compared),
        }
    }))?;
    let Ok((deletions, insertions)) = compared else { return Ok(Value::TRUE) };
    let runs: Vec<Value> = compareseq::runs(&deletions, &insertions).into_iter().map(|(i, i_end, j, j_end)| {
        let run = [min_a + text_count(i), min_a + text_count(i_end), min_b + text_count(j), min_b + text_count(j_end)]
            .map(Value::expect_fixnum);
        cx.list(&run)
    }).collect();
    Ok(cx.list(&runs))
}}
