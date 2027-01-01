//! GNU fileio.c `choose_write_coding_system` (fileio.c:5348) for
//! `write-region`, with the coding.c helpers it uses
//! (`coding_inherit_eol_type`, coding.c:5970; `raw_text_coding_system`,
//! coding.c:5932). GNU calls Lisp in the middle of the choice: a function
//! entry of `file-coding-system-alist` (through
//! `Ffind_operation_coding_system`), `select-safe-coding-system-function`, and
//! the define form of a lazily defined coding system (`CHECK_CODING_SYSTEM` ->
//! `Fcheck_coding_system`). Each is a `Step::Call`; the choice so far waits in
//! the registers below and the walk resumes at its recorded stage.
use super::{Fault, Kind, Leaf, Next, Step, Value, checked_fixnum};
use super::fileio::write_chosen;

// Registers: write-region's arguments as GNU passes them on (START and END
// resolved to positions or the string, FILENAME expanded, LOCKNAME
// defaulted to VISIT-FILE), then VISIT-FILE, the choice VAL, FLAGS, the
// buffer the text is in, and what `lock-file` answered.
pub(super) const START: usize = 0;
pub(super) const END: usize = 1;
pub(super) const FILENAME: usize = 2;
pub(super) const APPEND: usize = 3;
pub(super) const VISIT: usize = 4;
pub(super) const LOCKNAME: usize = 5;
pub(super) const MUSTBENEW: usize = 6;
pub(super) const VISIT_FILE: usize = 7;
pub(super) const VAL: usize = 8;
pub(super) const FLAGS: usize = 9;
const SOURCE: usize = 10;
pub(super) const LOCK: usize = 11;
pub(super) const BEFORE: usize = 12;
pub(super) const REGISTERS: usize = BEFORE + super::write_visit::WIDTH;

// FLAGS: GNU's two locals, two facts about the request and the stage.
// write-region runs this inside its save-restriction extent (fileio.rs),
// widened for a nil START.
const FORCE_RAW_TEXT: i64 = 1;
const USING_DEFAULT: i64 = 2;
/// START was nil: the text is the buffer's, all of it, when it is taken.
const WHOLE: i64 = 4;
/// The caller wants the bytes, not a written file (`write_bytes.rs`).
pub(super) const BYTES: i64 = 8;
const STAGE: i64 = 16;

/// Where the walk resumes.
#[derive(Clone, Copy)]
enum Stage {
    /// VAL holds `find-operation-coding-system`'s answer.
    Alist = 1,
    /// `CHECK_CODING_SYSTEM` (VAL) and the raw-text type test.
    Check,
    /// `select-safe-coding-system-function`.
    Select,
    /// VAL holds that function's answer.
    Selected,
    /// EOL inheritance from the default `buffer-file-coding-system`.
    Inherit,
    /// The final `coding_inherit_eol_type (val, Qnil)` and setup.
    Finish,
}

fn flags(r: &[Value]) -> i64 { r[FLAGS].integer_value().expect("flags register") }
fn set(r: &mut [Value], bits: i64) { r[FLAGS] = Value::integer(flags(r) | bits).unwrap(); }
fn at(r: &mut [Value], stage: Stage) {
    let rest = flags(r) % STAGE;
    r[FLAGS] = Value::integer(rest + stage as i64 * STAGE).unwrap();
}

/// Registers for a write of ARGS, as many as are known, with BITS in FLAGS.
pub(super) fn registers(cx: &mut Leaf<'_>, args: &[Value], bits: i64) -> Result<Vec<Value>, Fault> {
    let mut r = vec![Value::NIL; REGISTERS];
    r[..args.len()].copy_from_slice(args);
    let whole = r[START] == Value::NIL;
    if whole {
        r[START] = Value::expect_fixnum(1);
        r[END] = checked_fixnum(cx.buffer_shape()?.z)?;
    } else if !cx.is_string(r[START]) {
        let (b, e) = (cx.fixnum_or_marker(r[START])?, cx.fixnum_or_marker(r[END])?);
        r[START] = checked_fixnum(b.min(e))?;
        r[END] = checked_fixnum(b.max(e))?;
    }
    r[FLAGS] = Value::expect_fixnum(if whole { bits | WHOLE } else { bits });
    r[SOURCE] = cx.current_buffer()?;
    Ok(r)
}

/// Lisp called since may have left another buffer current, which would be
/// written in place of this one, or have added text to a whole-buffer write.
/// A string needs no buffer, and its write outlives the one it began in.
pub(super) fn return_to_text(cx: &mut Leaf<'_>, r: &mut [Value]) -> Result<(), Fault> {
    if cx.is_string(r[START]) { return Ok(()); }
    cx.select_buffer(r[SOURCE])?;
    if flags(r) & WHOLE != 0 { r[END] = checked_fixnum(cx.buffer_shape()?.z)?; }
    Ok(())
}

pub(super) enum SaveCoding {
    Other,
    Settled { coding: Value, forced: bool },
    Changed { forced: bool },
}

/// Only whole writes of the saving buffer with VISIT t (including the
/// byte check), a visited name (rename), or 'dont (the compression
/// handler's intermediate write) consume its choice. Other handlers
/// must preserve one of those visit modes to reuse the settlement.
pub(super) fn save_coding(cx: &mut Leaf<'_>, r: &[Value]) -> Result<SaveCoding, Fault> {
    if flags(r) & WHOLE == 0 || cx.variable_or_nil("coding-system-for-write")? != Value::NIL {
        return Ok(SaveCoding::Other);
    }
    let record = cx.variable_or_nil("files--save-coding")?;
    let Some((source, tail)) = cx.pair(record) else { return Ok(SaveCoding::Other) };
    if source != r[SOURCE] || !(super::write_visit::visiting(cx, r[VISIT]) || r[VISIT] == cx.intern("dont")) {
        return Ok(SaveCoding::Other);
    }
    let Some((tick, rest)) = cx.pair(tail) else { return Ok(SaveCoding::Other) };
    let Some((coding, forced_tail)) = cx.pair(rest) else { return Ok(SaveCoding::Other) };
    let forced = cx.pair(forced_tail).is_some_and(|(value, _)| value != Value::NIL);
    if tick != Value::NIL && tick.integer_value() != Some(cx.buffer_modification(source)?.chars_modiff.cast_signed()) {
        return Ok(SaveCoding::Changed { forced });
    }
    Ok(SaveCoding::Settled { coding, forced })
}

/// Start the choice for registers R, as `registers` makes them.
pub(super) fn choose(cx: &mut Leaf<'_>, mut r: Vec<Value>) -> Next {
    debug_assert_eq!(r.len(), REGISTERS);
    // fileio.c:5355: an auto-save other than into the visited file writes
    // utf-8-emacs with Unix line ends.
    if super::autosave::auto_saving(cx)?.is_some() && !super::fileio::auto_saving_into_visited(cx)? {
        r[VAL] = cx.intern("utf-8-emacs-unix");
        at(&mut r, Stage::Finish);
        return finish(cx, r);
    }
    match save_coding(cx, &r)? {
        SaveCoding::Settled { coding, forced } => {
            r[VAL] = coding;
            at(&mut r, if forced { Stage::Finish } else { Stage::Inherit });
            return advance(cx, r);
        }
        SaveCoding::Changed { forced } => {
            at(&mut r, if forced { Stage::Finish } else { Stage::Inherit });
            let f = cx.intern("files--refresh-save-coding");
            return Ok(Step::Call { f, args: vec![Value::NIL], then: answered, saved: r });
        }
        SaveCoding::Other => {}
    }
    choose_unsettled(cx, r)
}

fn choose_unsettled(cx: &mut Leaf<'_>, mut r: Vec<Value>) -> Next {
    let csw = cx.variable_or_nil("coding-system-for-write")?;
    if csw != Value::NIL {
        r[VAL] = csw;
        at(&mut r, Stage::Finish);
        if cx.variable_or_nil("coding-system-require-warning")? != Value::NIL && let Some(f) = select_function(cx)? {
            // Confirm that VAL can surely encode the current region.
            let t_val = cx.list(&[Value::TRUE, csw]);
            let args = vec![r[START], r[END], t_val, Value::NIL, r[FILENAME]];
            return Ok(Step::Call { f, args, then: answered, saved: r });
        }
        return finish(cx, r);
    }
    // A local `buffer-file-coding-system' means the file was read with that
    // conversion or the user chose it: keep it even in a unibyte buffer.
    let symbol = cx.intern("buffer-file-coding-system");
    let buffer = cx.current_buffer()?;
    let mut val = cx.variable_or_nil("buffer-file-coding-system")?;
    if val == Value::NIL || !cx.has_buffer_local(symbol, buffer)? {
        val = Value::NIL;
        if cx.buffer_shape()?.unibyte { set(&mut r, FORCE_RAW_TEXT); }
    }
    r[VAL] = val;
    at(&mut r, Stage::Alist);
    if val != Value::NIL {
        // The alist answer is ignored: Stage::Alist sees VAL already chosen.
        at(&mut r, Stage::Check);
        return advance(cx, r);
    }
    let operation = cx.intern("write-region");
    let args = [operation, r[START], r[END], r[FILENAME], r[APPEND], r[VISIT], r[LOCKNAME]];
    match cx.find_operation_coding(&args)? {
        Ok(pair) => { r[VAL] = pair; advance(cx, r) }
        Err(function) => {
            let list = cx.list(&args);
            Ok(Step::Call { f: function, args: vec![list], then: operation_answered, saved: r })
        }
    }
}

fn operation_answered(cx: &mut Leaf<'_>, value: Value, saved: &[Value]) -> Next {
    let mut r = saved.to_vec();
    r[VAL] = cx.operation_coding_pair(value)?;
    advance(cx, r)
}

fn answered(cx: &mut Leaf<'_>, value: Value, saved: &[Value]) -> Next {
    let mut r = saved.to_vec();
    r[VAL] = value;
    advance(cx, r)
}

fn realized(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    advance(cx, saved.to_vec())
}

/// Run the walk from the stage in FLAGS until it calls Lisp or finishes.
fn advance(cx: &mut Leaf<'_>, mut r: Vec<Value>) -> Next {
    return_to_text(cx, &mut r)?;
    loop {
        let flags = flags(&r);
        let stage = flags / STAGE;
        let bits = flags % STAGE;
        let force_raw = bits & FORCE_RAW_TEXT != 0;
        match stage {
            s if s == Stage::Alist as i64 => {
                let pair = r[VAL];
                r[VAL] = match cx.pair(pair) { Some((_, cdr)) => cdr, None => Value::NIL };
                if r[VAL] == Value::NIL {
                    // Not decided: the current buffer's value.
                    r[VAL] = cx.variable_or_nil("buffer-file-coding-system")?;
                    set(&mut r, USING_DEFAULT);
                }
                at(&mut r, Stage::Check);
            }
            s if s == Stage::Check as i64 => {
                if r[VAL] != Value::NIL && !force_raw {
                    let spec = match need(cx, r[VAL])? { Ok(spec) => spec, Err(name) => return realize(cx, name, r) };
                    if coding_type(cx, spec)? == cx.intern("raw-text") { set(&mut r, FORCE_RAW_TEXT); }
                }
                at(&mut r, Stage::Select);
            }
            s if s == Stage::Select as i64 => {
                at(&mut r, Stage::Inherit);
                if !force_raw && let Some(f) = select_function(cx)? {
                    at(&mut r, Stage::Selected);
                    let args = vec![r[START], r[END], r[VAL], Value::NIL, r[FILENAME]];
                    return Ok(Step::Call { f, args, then: answered, saved: r });
                }
            }
            s if s == Stage::Selected as i64 => {
                // The function is out of our control: refuse a bogus value.
                if r[VAL] != Value::NIL && let Err(name) = need(cx, r[VAL])? { return realize(cx, name, r); }
                at(&mut r, Stage::Inherit);
            }
            s if s == Stage::Inherit as i64 => return inherit(cx, r, bits),
            s if s == Stage::Finish as i64 => return finish(cx, r),
            _ => unreachable!("write-region coding stage {stage}"),
        }
    }
}

/// Resolve the default EOL before selecting raw text with the same EOL.
/// Keep the intermediate choice in VAL across lazy coding definitions.
fn inherit(cx: &mut Leaf<'_>, mut r: Vec<Value>, bits: i64) -> Next {
    if bits & USING_DEFAULT == 0 {
        let symbol = cx.intern("buffer-file-coding-system");
        let dflt = super::vars::default_value(cx, symbol)?.unwrap_or(Value::NIL);
        if dflt != Value::NIL {
            r[VAL] = match inherit_eol(cx, r[VAL], dflt)? {
                Ok(val) => val,
                Err(name) => return realize(cx, name, r),
            };
        }
    }
    if bits & FORCE_RAW_TEXT != 0 {
        r[VAL] = match raw_text_coding_system(cx, r[VAL])? {
            Ok(val) => val,
            Err(name) => return realize(cx, name, r),
        };
    }
    at(&mut r, Stage::Finish);
    finish(cx, r)
}

/// `setup_coding_system`: `CHECK_CODING_SYSTEM_GET_ID` on the final choice.
fn finish(cx: &mut Leaf<'_>, mut r: Vec<Value>) -> Next {
    let val = match inherit_eol(cx, r[VAL], Value::NIL)? {
        Ok(val) => val,
        Err(name) => return realize(cx, name, r),
    };
    if let Err(name) = need(cx, val)? { return realize(cx, name, r); }
    r[VAL] = val;
    if flags(&r) & BYTES != 0 { return super::write_bytes::chosen(cx, &r); }
    write_chosen(cx, &r)
}

/// `Ffboundp (Vselect_safe_coding_system_function)`: the function to call,
/// if any. Ffboundp signals for a non-symbol value.
fn select_function(cx: &mut Leaf<'_>) -> std::result::Result<Option<Value>, Fault> {
    let f = cx.variable_or_nil("select-safe-coding-system-function")?;
    if cx.kind(f) != Kind::Symbol { return Err(Fault::Wrong("symbolp", f)); }
    Ok((f != Value::NIL && cx.fboundp(f)).then_some(f))
}

/// Realize NAME's define form (`Fcheck_coding_system`), then rerun the stage.
fn realize(cx: &mut Leaf<'_>, name: Value, r: Vec<Value>) -> Next {
    super::coding::realize(cx, name, r, realized)
}

/// `CHECK_CODING_SYSTEM` (NAME): Ok(spec), or Err(NAME) when its define form
/// must be evaluated first. Otherwise `Fcheck_coding_system`'s signals.
pub(super) fn need(cx: &mut Leaf<'_>, name: Value) -> std::result::Result<std::result::Result<Value, Value>, Fault> {
    if cx.kind(name) != Kind::Symbol { return Err(Fault::Wrong("symbolp", name)); }
    let spec = cx.coding_spec(name)?;
    if spec != Value::NIL { return Ok(Ok(spec)); }
    if name != Value::NIL && cx.coding_define_form(name, false)? != Value::NIL { return Ok(Err(name)); }
    let condition = cx.intern("coding-system-error");
    let data = cx.cons(name, Value::NIL);
    Err(Fault::Signal(condition, data))
}

pub(super) fn coding_type(cx: &mut Leaf<'_>, spec: Value) -> std::result::Result<Value, Fault> {
    let attrs = cx.vector_get(spec, Value::integer(0).unwrap())?;
    cx.vector_get(attrs, Value::integer(3).unwrap())
}

pub(super) fn eol_of(cx: &mut Leaf<'_>, spec: Value) -> std::result::Result<Value, Fault> {
    cx.vector_get(spec, Value::integer(2).unwrap())
}

/// The subsidiary of SPEC's EOL vector for EOL `unix`, `dos` or `mac`.
pub(super) fn subsidiary(cx: &mut Leaf<'_>, eols: Value, eol: Value) -> std::result::Result<Option<Value>, Fault> {
    let index = ["unix", "dos", "mac"].iter().position(|name| eol == cx.intern(name));
    index.map(|i| cx.vector_get(eols, Value::integer(i).unwrap())).transpose()
}

/// `Qraw_text`. Bootstrap regime: before mule-conf.el defines `raw-text`, the
/// registry holds only `syms_of_coding`'s systems, and `no-conversion` (type
/// raw-text, EOL unix) stands in for it: it encodes exactly as raw-text-unix.
fn raw_text(cx: &mut Leaf<'_>) -> std::result::Result<Value, Fault> {
    let raw = cx.intern("raw-text");
    if cx.coding_p(raw)? != Value::NIL { return Ok(raw); }
    Ok(cx.intern("no-conversion"))
}

/// coding.c `coding_inherit_eol_type`: VAL (nil meaning raw-text) when it
/// specifies its EOL, else its subsidiary for PARENT's EOL (unix when
/// PARENT is nil or undecided).
fn inherit_eol(cx: &mut Leaf<'_>, val: Value, parent: Value) -> std::result::Result<std::result::Result<Value, Value>, Fault> {
    let val = if val == Value::NIL { raw_text(cx)? } else { val };
    let spec = match need(cx, val)? { Ok(spec) => spec, Err(name) => return Ok(Err(name)) };
    let eols = eol_of(cx, spec)?;
    if cx.kind(eols) != Kind::Vector { return Ok(Ok(val)); }
    let mut eol = cx.intern("unix");
    if parent != Value::NIL {
        let parent_spec = match need(cx, parent)? { Ok(spec) => spec, Err(name) => return Ok(Err(name)) };
        let parent_eol = eol_of(cx, parent_spec)?;
        if cx.kind(parent_eol) != Kind::Vector { eol = parent_eol; }
    }
    Ok(Ok(subsidiary(cx, eols, eol)?.unwrap_or(val)))
}

/// coding.c `raw_text_coding_system`: VAL when it is of type raw-text, else
/// the raw-text subsidiary with VAL's EOL (raw-text itself when VAL's is
/// undecided). GNU reads VAL's spec without `CHECK_CODING_SYSTEM`; a lazy one
/// is realized rather than read as missing.
pub(crate) fn raw_text_coding_system(cx: &mut Leaf<'_>, val: Value) -> std::result::Result<std::result::Result<Value, Value>, Fault> {
    let raw = raw_text(cx)?;
    if val == Value::NIL { return Ok(Ok(raw)); }
    let spec = match need(cx, val)? { Ok(spec) => spec, Err(name) => return Ok(Err(name)) };
    if coding_type(cx, spec)? == cx.intern("raw-text") { return Ok(Ok(val)); }
    let eol = eol_of(cx, spec)?;
    if cx.kind(eol) == Kind::Vector { return Ok(Ok(raw)); }
    let raw_spec = match need(cx, raw)? { Ok(spec) => spec, Err(name) => return Ok(Err(name)) };
    let raw_eols = eol_of(cx, raw_spec)?;
    if cx.kind(raw_eols) != Kind::Vector { return Ok(Ok(raw)); }
    // EQ (eol_type, Qunix) / Qdos / otherwise mac.
    let eol = if eol == cx.intern("unix") || eol == cx.intern("dos") { eol } else { cx.intern("mac") };
    Ok(Ok(subsidiary(cx, raw_eols, eol)?.unwrap_or(raw)))
}
