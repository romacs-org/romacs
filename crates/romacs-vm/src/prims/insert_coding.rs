//! GNU fileio.c `insert-file-contents` (fileio.c:4057) from the coding
//! decision on: `coding-system-for-read`, `set-auto-coding-function` (on a
//! work buffer when the buffer has text, fileio.c:4323; on the file's bytes
//! made the buffer's unibyte text otherwise, fileio.c:5044, undone by
//! `decide_coding_unwind`), `file-coding-system-alist` through
//! `find-operation-coding-system`, `CHECK_CODING_SYSTEM` and
//! `raw_text_coding_system`; then `decode_coding_gap` (coding.c `detect_coding`
//! and the native string decoder), the visit bookkeeping, and the Lisp tail:
//! `after-insert-file-set-coding` (fileio.c:5174), `format-decode` and
//! `after-insert-file-functions` (5186-5306).
//!
//! Every Lisp call is a `Step::Call`; the state waits in the registers
//! below. GNU's unwind and binding extents are static `lambda` forms,
//! evaluated once per VM into internal function symbols and then called
//! directly with the live objects (`cached_closure_then`): `unwind-protect`
//! around the empty-buffer decision, `save-current-buffer` around the work
//! buffer, and `let` of the two inhibit variables around `format-decode`.
use super::change::{self, Entered, Resume};
use super::{Fault, Leaf, Next, Step, Value, checked_fixnum};
use super::file_representation::{Representation, byte_attributes, notice, resolve_visit, target};
use super::insert_coding_visit::visited;
use super::insert_replace::{replace, switch, unvisited, unvisited_call};
use super::write_coding::{need, raw_text_coding_system};
use crate::forwarded::VisitedModtime;

// Registers. ORIG is the expanded file name; VISIT..REPLACE the arguments;
// BYTES the file's bytes as a unibyte string (nil when it was not found);
// CODING the decision; INSERTED a fixnum (bytes read, then characters
// inserted); MODTIME the visited modtime (see `modtime_value'); ERRNO the
// open error of a visited missing file, else 0; DATA decide_coding_unwind's
// cons; FLAGS the bits and stage below; PREPARED nil until a modifying read
// prepares its change, then where the read resumes (RESUME_*); BEHIND,
// IN_FRONT and OVERLAYS the hooks the change found for its after-change.
pub(super) const ORIG: usize = 0;
pub(super) const VISIT: usize = 1;
const BEG: usize = 2;
const END: usize = 3;
pub(super) const REPLACE: usize = 4;
pub(super) const BYTES: usize = 5;
pub(super) const CODING: usize = 6;
pub(super) const INSERTED: usize = 7;
pub(super) const MODTIME: usize = 8;
pub(super) const ERRNO: usize = 9;
const DATA: usize = 10;
const FLAGS: usize = 11;
/// Where the 3 KiB tail `set-auto-coding-function` sees starts in BYTES.
const TAIL: usize = 12;
pub(super) const PREPARED: usize = 13;
const BEHIND: usize = 14;
const IN_FRONT: usize = 15;
const OVERLAYS: usize = 16;
/// REPLACE: (MARKER OLDPOS OLDEND), point as a marker (`restore_point_unwind`)
/// restored at the end, where point was and where the replaced text ended.
pub(super) const POINT: usize = 17;
/// REPLACE: (FROM . TEXT), the decoded middle that replaces the buffer's
/// differing text at FROM.
pub(super) const MIDDLE: usize = 18;
/// The file name handler that inserted (nil: the native read), and its value.
pub(super) const HANDLER: usize = 19;
pub(super) const VAL: usize = 20;
/// What the user is told once the read is done: why it gave bytes.
pub(super) const REASON: usize = 21;
const REGISTERS: usize = 22;

/// A read of an empty buffer prepares before its coding decision.
const RESUME_UNDECIDED: i64 = 1;
/// A read whose decision came first prepares after it.
const RESUME_DECIDED: i64 = 2;
/// A REPLACE prepares the middle's insertion after deleting the old one.
pub(super) const RESUME_REPLACE: i64 = 3;

/// `empty_undo_list_p` (fileio.c:4126).
pub(super) const EMPTY_UNDO: i64 = 1;
/// BEG < Z when the call began: the decision precedes the read.
const HAD_TEXT: i64 = 2;
/// The insertion is visible to change hooks: !VISIT and a non-empty range.
const MODIFYING: i64 = 4;
/// The decision preceded the read, so `deactivate-mark` is set after it.
const DECIDED_FIRST: i64 = 8;
/// `coding-system-for-read` was set when the read began.
const OVERRIDDEN: i64 = 16;
/// The read leaves the buffer in its other representation.
pub(super) const SWITCH: i64 = 32;
/// The bytes are a file name handler's (`romacs--insert-file-bytes`).
pub(super) const SUPPLIED: i64 = 64;
const STAGE: i64 = 128;

#[derive(Clone, Copy)]
enum Stage {
    /// CODING holds a candidate (nil: undecided); `CHECK_CODING_SYSTEM` it.
    Check = 1,
    /// A visited file's bytes settle what its names left open.
    Resolve,
    /// Text or bytes, and `raw_text_coding_system` for bytes.
    Unibyte,
    /// The decision is made: decode and insert.
    Decided,
    /// A visited missing file: `CHECK_CODING_SYSTEM` (coding-system-for-read).
    MissingCheck,
}

fn flags(r: &[Value]) -> i64 { r[FLAGS].integer_value().expect("flags register") }
pub(super) fn has(r: &[Value], bit: i64) -> bool { flags(r) & bit != 0 }
fn at(r: &mut [Value], stage: Stage) {
    let bits = flags(r) % STAGE;
    r[FLAGS] = Value::expect_fixnum(bits + stage as i64 * STAGE);
}
pub(super) fn count(r: &[Value]) -> i64 { r[INSERTED].integer_value().expect("inserted register") }

/// Where a read's bytes came from, and what its visit then records.
pub(super) enum Source {
    /// A file of this host, which the buffer then visits.
    File { modtime: VisitedModtime, errno: i32 },
    /// A file name handler, which records the visit itself.
    Handler,
}

/// What `insert-file-contents` read before the decision.
pub(super) struct Read {
    pub orig: Value,
    pub args: [Value; 4],
    /// The file's bytes as a zero-copy unibyte store piece; None for a visited missing file.
    pub bytes: Option<romacs_store::Piece>,
    pub source: Source,
    pub empty_undo: bool,
    pub had_text: bool,
    pub modifying: bool,
    /// fileio.c:4344-4373's tail start, relative to the first byte read;
    /// None when GNU reads no tail (the first 4 KiB read reached END or EOF).
    pub tail: Option<usize>,
}

/// `VisitedModtime` as register data: 0 unknown, -1 missing, else
/// (SECONDS NANOS SIZE).
pub(super) fn modtime_value(cx: &mut Leaf<'_>, modtime: VisitedModtime) -> std::result::Result<Value, Fault> {
    Ok(match modtime {
        VisitedModtime::Unknown => Value::expect_fixnum(0),
        VisitedModtime::Missing => Value::expect_fixnum(-1),
        VisitedModtime::Known { seconds, nanos, size } => {
            let size = checked_fixnum(size.map_or(-1, u64::cast_signed))?;
            let items = [checked_fixnum(seconds)?, checked_fixnum(nanos)?, size];
            cx.list(&items)
        }
    })
}

pub(super) fn modtime_of(cx: &Leaf<'_>, value: Value) -> VisitedModtime {
    match value.integer_value() {
        Some(0) => return VisitedModtime::Unknown,
        Some(_) => return VisitedModtime::Missing,
        None => {}
    }
    let (seconds, rest) = cx.pair(value).expect("modtime register");
    let (nanos, rest) = cx.pair(rest).expect("modtime register");
    let (size, _) = cx.pair(rest).expect("modtime register");
    let size = size.integer_value().filter(|&s| s >= 0).map(i64::cast_unsigned);
    VisitedModtime::Known { seconds: seconds.integer_value().unwrap(), nanos: nanos.integer_value().unwrap(), size }
}

/// The registers of a read. OVERRIDDEN: `coding-system-for-read` is set.
fn registers(
    cx: &mut Leaf<'_>,
    read: Read,
    overridden: bool,
) -> std::result::Result<Vec<Value>, Fault> {
    let mut r = vec![Value::NIL; REGISTERS];
    r[ORIG] = read.orig;
    r[VISIT..=REPLACE].copy_from_slice(&read.args);
    let inserted = read.bytes.as_ref().map_or(0, romacs_store::Piece::len);
    if let Some(piece) = read.bytes { r[BYTES] = cx.make_file_chunks(piece); }
    r[INSERTED] = checked_fixnum(inserted)?;
    let supplied = matches!(read.source, Source::Handler);
    if let Source::File { modtime, errno } = read.source {
        r[MODTIME] = modtime_value(cx, modtime)?;
        r[ERRNO] = checked_fixnum(errno)?;
    }
    r[TAIL] = match read.tail { Some(tail) => checked_fixnum(tail)?, None => Value::NIL };
    let bits = [
        (read.empty_undo, EMPTY_UNDO),
        (read.had_text, HAD_TEXT),
        (read.modifying, MODIFYING),
        (overridden, OVERRIDDEN),
        (supplied, SUPPLIED),
    ]
    .iter()
    .filter(|(on, _)| *on)
    .map(|(_, bit)| bit)
    .sum::<i64>();
    r[FLAGS] = checked_fixnum(bits)?;
    Ok(r)
}

/// Start the decision for what `insert-file-contents` read.
pub(super) fn start(cx: &mut Leaf<'_>, read: Read) -> Next {
    let csr = cx.variable_or_nil("coding-system-for-read")?;
    let mut r = registers(cx, read, csr != Value::NIL)?;
    if r[BYTES] == Value::NIL {
        // fileio.c:4201: a visited missing file keeps coding-system-for-read
        // in buffer-file-coding-system, then decides at notfound.
        if csr != Value::NIL {
            r[CODING] = csr;
            at(&mut r, Stage::MissingCheck);
            return advance(cx, r);
        }
        return decide_empty(cx, r);
    }
    if csr == cx.intern("auto-save-coding") {
        // coding_inherit_eol_type (Qutf_8_emacs, Qunix).
        r[CODING] = cx.intern("utf-8-emacs-unix");
        r[FLAGS] = checked_fixnum(flags(&r) | DECIDED_FIRST)?;
        at(&mut r, Stage::Check);
        return advance(cx, r);
    }
    if has(&r, HAD_TEXT) {
        r[FLAGS] = checked_fixnum(flags(&r) | DECIDED_FIRST)?;
        if csr != Value::NIL {
            r[CODING] = csr;
            at(&mut r, Stage::Check);
            return advance(cx, r);
        }
        if has(&r, SUPPLIED) {
            return decide_beside(cx, r);
        }
        if cx.variable_or_nil("set-auto-coding-function")? != Value::NIL {
            return auto_coding_work(cx, r);
        }
        return alist(cx, r, Value::NIL);
    }
    if has(&r, MODIFYING) && count(&r) > 0 {
        return prepare(cx, r, RESUME_UNDECIDED);
    }
    read_undecided(cx, r)
}

fn read_undecided(cx: &mut Leaf<'_>, r: Vec<Value>) -> Next {
    // fileio.c:5008, after the read and before this decision.
    if count(&r) > 0 {
        let deactivate = cx.intern("deactivate-mark");
        cx.variable_set(deactivate, Value::TRUE)?;
    }
    decide_empty(cx, r)
}

/// fileio.c:4889: `prepare_to_modify_buffer` (PT, PT) for a modifying read,
/// after a decision made first and before one made after the read: its
/// checks and its before entry.
pub(super) fn prepare(cx: &mut Leaf<'_>, mut r: Vec<Value>, resume: i64) -> Next {
    r[PREPARED] = checked_fixnum(resume)?;
    let point = cx.point_char()?;
    let prepared = cx.prepare_change(point, point)?;
    (r[BEHIND], r[IN_FRONT]) = (prepared.behind, prepared.in_front);
    if resume == RESUME_REPLACE && prepared.runs_before() && unvisited(cx, &r)? {
        let call = [cx.intern("romacs--prepare-change"), checked_fixnum(point)?, checked_fixnum(point)?];
        return unvisited_call(cx, &call, |cx, overlays, r| resume_read(cx, with_overlays(r, overlays)), &r);
    }
    change::before_then(cx, point, point, None, &prepared, Resume::ReadPrepared, &r)
}

fn with_overlays(saved: &[Value], overlays: Value) -> Vec<Value> {
    let mut r = saved.to_vec();
    r[OVERLAYS] = overlays;
    r
}

/// The before entry's continuation: [PRESERVE, OVERLAYS, REGISTERS..].
pub(super) fn prepared_read(cx: &mut Leaf<'_>, _: Value, resumed: &[Value]) -> Next {
    resume_read(cx, with_overlays(&resumed[2..], resumed[1]))
}

fn resume_read(cx: &mut Leaf<'_>, r: Vec<Value>) -> Next {
    match r[PREPARED].integer_value() {
        Some(RESUME_UNDECIDED) => read_undecided(cx, r),
        Some(RESUME_REPLACE) => {
            let (_, middle) = cx.pair(r[MIDDLE]).expect("replace middle register");
            let name = r[CODING];
            insert_decoded(cx, r, Some((middle, name)))
        }
        _ => decided(cx, r),
    }
}

/// The name `set-auto-coding-function' receives: ENCODE_FILE (filename),
/// coding.c encode_file_name_1. A multibyte name is encoded by
/// `file-name-coding-system', else `default-file-name-coding-system'
/// (convert_string_nocopy: `last-coding-system-used' is left as it was).
fn encoded_name(cx: &mut Leaf<'_>, name: Value) -> std::result::Result<Value, Fault> {
    if !cx.string_view(name)?.is_multibyte() { return Ok(name); }
    let mut coding = cx.variable_or_nil("file-name-coding-system")?;
    if coding == Value::NIL { coding = cx.variable_or_nil("default-file-name-coding-system")?; }
    if coding == Value::NIL { return Ok(name); }
    let last = cx.intern("last-coding-system-used");
    let recorded = cx.variable_value(last)?.unwrap_or(Value::NIL);
    let encoded = cx.coding_convert_string(name, coding, Value::TRUE, Value::NIL, true)?;
    cx.store_variable(last, recorded)?;
    Ok(encoded)
}

/// Ensure internal symbol NAME holds the compiled closure of static `lambda`
/// form SOURCE (evaluated once per VM via `fset`, and captured in prepared
/// worlds), then pass it to THEN with the live objects as arguments. Romacs's
/// `eval` copies quoted constants, so live data is always passed as arguments.
pub(super) fn cached_closure_then(
    cx: &mut Leaf<'_>,
    name: &str,
    source: &str,
    then: crate::prim::Then,
    saved: Vec<Value>,
) -> Next {
    let sym = cx.intern(name);
    if cx.fboundp(sym) {
        return then(cx, sym, &saved);
    }
    let defun = format!("(fset '{name} {source})");
    let text = cx.string(&defun);
    let read = cx.read_from_string(text, Value::NIL, Value::NIL)?;
    let (form, _) = cx.pair(read).ok_or_else(|| Fault::Error("cached_closure_then read failed".into()))?;
    Ok(Step::Call { f: cx.intern("eval"), args: vec![form, Value::TRUE], then, saved })
}

/// fileio.c:4323-4406: with text in the buffer, `set-auto-coding-function`
/// sees the first 1 KiB and the last 3 KiB of the range (as GNU reads them
/// into a 16 KiB buffer) as the unibyte text of " *code-converting-work*".
fn auto_coding_work(cx: &mut Leaf<'_>, r: Vec<Value>) -> Next {
    let sample = cx.file_chunks_sample(r[BYTES], r[TAIL].index_value())?;
    if sample.is_empty() { return alist(cx, r, Value::NIL); }
    let mut r = r;
    r[DATA] = cx.make_string(sample, false);
    cached_closure_then(
        cx,
        "romacs--insert-file-contents-auto-coding",
        "(lambda (romacs--name romacs--n romacs--directory romacs--sample romacs--visit)
           (save-current-buffer
             (set-buffer (get-buffer-create \" *code-converting-work*\" t))
             (set (make-local-variable 'default-directory) romacs--directory)
             (romacs--code-converting-work romacs--sample)
             (let ((romacs--visit-decides-coding romacs--visit))
               (funcall set-auto-coding-function romacs--name romacs--n))))",
        auto_closure,
        r,
    )
}

fn auto_closure(cx: &mut Leaf<'_>, closure: Value, saved: &[Value]) -> Next {
    let mut r = saved.to_vec();
    let sample = r[DATA];
    r[DATA] = Value::NIL;
    let n = checked_fixnum(cx.string_view(sample)?.bytes().len())?;
    let directory = cx.variable_or_nil("default-directory")?;
    let name = encoded_name(cx, r[ORIG])?;
    let args = vec![name, n, directory, sample, r[VISIT]];
    Ok(Step::Call { f: closure, args, then: auto_answered, saved: r })
}

fn auto_answered(cx: &mut Leaf<'_>, value: Value, saved: &[Value]) -> Next {
    alist(cx, saved.to_vec(), value)
}

/// The decision for a handler's bytes when the buffer has text. No function
/// of `file-coding-system-alist` can read FILENAME itself, so each sees all
/// the bytes, in a buffer of their own.
fn decide_beside(cx: &mut Leaf<'_>, mut r: Vec<Value>) -> Next {
    at(&mut r, Stage::Check);
    cached_closure_then(
        cx,
        "romacs--insert-file-bytes-decide",
        "(lambda (romacs--name romacs--orig romacs--visit romacs--beg romacs--end romacs--replace romacs--bytes)
           (with-temp-buffer
             (set-buffer-multibyte nil)
             (insert romacs--bytes)
             (goto-char (point-min))
             (or (and (> (buffer-size) 0) set-auto-coding-function
                      (let ((romacs--visit-decides-coding romacs--visit))
                        (funcall set-auto-coding-function romacs--name (buffer-size))))
                 (car-safe (find-operation-coding-system
                            'insert-file-contents (cons romacs--orig (current-buffer))
                            romacs--visit romacs--beg romacs--end romacs--replace)))))",
        beside_closure,
        r,
    )
}

fn beside_closure(cx: &mut Leaf<'_>, closure: Value, r: &[Value]) -> Next {
    let bytes = cx.file_chunks_sample(r[BYTES], None)?;
    let bytes = cx.make_string(bytes, false);
    let name = encoded_name(cx, r[ORIG])?;
    let args = vec![name, r[ORIG], r[VISIT], r[BEG], r[END], r[REPLACE], bytes];
    Ok(Step::Call {
        f: closure,
        args,
        then: alist_answered,
        saved: r.to_vec(),
    })
}

/// If VALUE (the auto-coding answer) is nil, `file-coding-system-alist`
/// through `Ffind_operation_coding_system` with REPLACE as given.
fn alist(cx: &mut Leaf<'_>, mut r: Vec<Value>, value: Value) -> Next {
    r[CODING] = value;
    at(&mut r, Stage::Check);
    if value != Value::NIL { return advance(cx, r); }
    let operation = cx.intern("insert-file-contents");
    let args = [operation, r[ORIG], r[VISIT], r[BEG], r[END], r[REPLACE]];
    match cx.find_operation_coding(&args)? {
        Ok(pair) => alist_answered(cx, pair, &r),
        Err(function) => {
            let list = cx.list(&args);
            Ok(Step::Call { f: function, args: vec![list], then: alist_function_answered, saved: r })
        }
    }
}

fn alist_function_answered(cx: &mut Leaf<'_>, value: Value, saved: &[Value]) -> Next {
    let pair = cx.operation_coding_pair(value)?;
    alist_answered(cx, pair, saved)
}

fn alist_answered(cx: &mut Leaf<'_>, pair: Value, saved: &[Value]) -> Next {
    let mut r = saved.to_vec();
    r[CODING] = cx.pair(pair).map_or(pair, |(car, _)| car);
    advance(cx, r)
}

/// fileio.c:5016-5085, an empty buffer: unless `coding-system-for-read`
/// decides, the read bytes become the buffer's unibyte text with undo off
/// while `set-auto-coding-function` and the alist decide, and
/// `decide_coding_unwind` takes them back on every exit (`decide_closure`).
fn decide_empty(cx: &mut Leaf<'_>, mut r: Vec<Value>) -> Next {
    let csr = cx.variable_or_nil("coding-system-for-read")?;
    if csr != Value::NIL {
        r[CODING] = csr;
        at(&mut r, Stage::Check);
        return advance(cx, r);
    }
    // The name the function sees, encoded before the buffer changes.
    r[DATA] = r[ORIG];
    if r[INSERTED] != Value::expect_fixnum(0) && cx.variable_or_nil("set-auto-coding-function")? != Value::NIL {
        r[DATA] = encoded_name(cx, r[ORIG])?;
    }
    cached_closure_then(
        cx,
        "romacs--insert-file-contents-decide-empty",
        "(lambda (romacs--name romacs--n romacs--orig romacs--visit romacs--beg romacs--end romacs--buffer romacs--data)
           (unwind-protect
               (or (and (> romacs--n 0) set-auto-coding-function
                        (let ((romacs--visit-decides-coding romacs--visit))
                          (funcall set-auto-coding-function romacs--name romacs--n)))
                   (car-safe (find-operation-coding-system 'insert-file-contents romacs--orig
                                                           romacs--visit romacs--beg romacs--end nil)))
             (set-buffer romacs--buffer)
             (romacs--insert-file-contents-undecide romacs--data)))",
        decide_closure,
        r,
    )
}

/// Enter the decision's extent: DATA = (MULTIBYTE UNDO . BUFFER), then the
/// bytes as unibyte text with undo off, then the protected call. A change
/// hook run since the read began may have left text in the buffer: it
/// joins the file's bytes (`fileio_fill_decision`), as in GNU.
fn decide_closure(cx: &mut Leaf<'_>, closure: Value, saved: &[Value]) -> Next {
    cx.fileio_refuse_shared()?;
    let mut r = saved.to_vec();
    let name = r[DATA];
    let buffer = cx.current_buffer()?;
    let multibyte = if cx.buffer_shape()?.unibyte { Value::NIL } else { Value::TRUE };
    let undo = cx.variable_or_nil("buffer-undo-list")?;
    let tail = cx.cons(undo, buffer);
    r[DATA] = cx.cons(multibyte, tail);
    cx.bset("buffer-undo-list", Value::TRUE)?;
    cx.fileio_fill_decision(r[BYTES])?;
    // No function of the alist can read a handler's file: it finds the bytes here.
    let target = if has(&r, SUPPLIED) {
        cx.cons(r[ORIG], buffer)
    } else {
        r[ORIG]
    };
    let args = vec![
        name,
        r[INSERTED],
        target,
        r[VISIT],
        r[BEG],
        r[END],
        buffer,
        r[DATA],
    ];
    Ok(Step::Call { f: closure, args, then: empty_decided, saved: r })
}

fn empty_decided(cx: &mut Leaf<'_>, value: Value, saved: &[Value]) -> Next {
    let mut r = saved.to_vec();
    // decide_coding_unwind left the bytes, possibly edited, in DATA's car.
    let (bytes, _) = cx.pair(r[DATA]).expect("decide data");
    let n = cx.file_bytes_len(bytes)?;
    if r[BYTES] != Value::NIL { r[BYTES] = bytes; }
    r[INSERTED] = checked_fixnum(n)?;
    r[DATA] = Value::NIL;
    r[CODING] = value;
    at(&mut r, Stage::Check);
    advance(cx, r)
}

/// `decide_coding_unwind` (fileio.c:3857) for DATA = (MULTIBYTE UNDO . BUFFER)
/// in the current buffer: take its bytes back, restore its multibyteness
/// and undo list, and leave the bytes in DATA's car.
fn undecide_now(cx: &mut Leaf<'_>, data: Value) -> std::result::Result<(), Fault> {
    let (multibyte, rest) = cx.pair(data).ok_or_else(|| Fault::Wrong("consp", data))?;
    let (undo, _) = cx.pair(rest).ok_or_else(|| Fault::Wrong("consp", rest))?;
    let bytes = match cx.fileio_take_piece()? {
        crate::text_access::TakenBufferText::Multibyte(bytes) => cx.make_string(bytes, true),
        crate::text_access::TakenBufferText::Unibyte(piece) => cx.make_file_chunks(piece),
    };
    cx.fileio_set_multibyte_flag(multibyte != Value::NIL)?;
    cx.bset("buffer-undo-list", undo)?;
    cx.setcar(data, bytes)?;
    Ok(())
}

// Internal: decide_coding_unwind's work, called from the unwind forms of
// `decide_empty' after (set-buffer BUFFER).
defsubr! { name = "romacs--insert-file-contents-undecide", gnu = "fileio.c:3857", effect = Global,
fn insert_file_contents_undecide(cx, data: Value) {
    undecide_now(cx, data)?;
    Ok(Value::NIL)
}}

// Internal: fileio.c:4378-4400, the work buffer made current (its
// directory set by the caller): writable, no file, no undo, and SAMPLE as
// its unibyte text with point at its beginning. GNU deletes the buffer's
// overlays; Romacs refuses a work buffer holding any (fileio_set_multibyte_flag).
defsubr! { name = "romacs--code-converting-work", gnu = "fileio.c:4378", effect = Global,
fn code_converting_work(cx, sample: Value) {
    cx.bset("buffer-read-only", Value::NIL)?;
    cx.bset("buffer-file-name", Value::NIL)?;
    cx.bset("buffer-undo-list", Value::TRUE)?;
    cx.fileio_clear()?;
    cx.fileio_set_multibyte_flag(false)?;
    let bytes = cx.string_view(sample)?.bytes().to_vec();
    cx.fileio_fill_raw(&bytes)?;
    Ok(Value::NIL)
}}

fn realized(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    advance(cx, saved.to_vec())
}

fn realize(cx: &mut Leaf<'_>, name: Value, r: Vec<Value>) -> Next {
    super::coding::realize(cx, name, r, realized)
}

/// Run the coding checks from the stage in FLAGS.
fn advance(cx: &mut Leaf<'_>, mut r: Vec<Value>) -> Next {
    loop {
        let stage = flags(&r) / STAGE;
        match stage {
            s if s == Stage::MissingCheck as i64 => {
                if let Err(name) = need(cx, r[CODING])? { return realize(cx, name, r); }
                // Fset (Qbuffer_file_coding_system, Vcoding_system_for_read).
                let symbol = cx.intern("buffer-file-coding-system");
                cx.variable_set(symbol, r[CODING])?;
                r[CODING] = Value::NIL;
                return decide_empty(cx, r);
            }
            s if s == Stage::Check as i64 => {
                if r[CODING] == Value::NIL {
                    r[CODING] = cx.intern("undecided");
                } else if let Err(name) = need(cx, r[CODING])? {
                    return realize(cx, name, r);
                }
                at(&mut r, Stage::Resolve);
            }
            s if s == Stage::Resolve as i64 => {
                if let Err(name) = resolve(cx, &mut r)? { return realize(cx, name, r); }
                at(&mut r, Stage::Unibyte);
            }
            s if s == Stage::Unibyte as i64 => {
                if let Err(name) = represent(cx, &mut r)? { return realize(cx, name, r); }
                at(&mut r, Stage::Decided);
            }
            s if s == Stage::Decided as i64 => return decided(cx, r),
            _ => unreachable!("insert-file-contents coding stage {stage}"),
        }
    }
}

/// Settle a visit's CODING by the file's bytes, or Err with a coding system
/// to realize first. Other reads keep their detection.
fn resolve(cx: &mut Leaf<'_>, r: &mut [Value]) -> std::result::Result<std::result::Result<(), Value>, Fault> {
    if r[VISIT] == Value::NIL { return Ok(Ok(())); }
    let resolved = match resolve_visit(cx, r[BYTES], r[CODING], has(r, OVERRIDDEN))? {
        Ok(resolved) => resolved,
        Err(name) => return Ok(Err(name)),
    };
    r[CODING] = resolved.coding;
    r[REASON] = resolved.reason.map_or(Value::NIL, |reason| cx.string(notice(reason)));
    Ok(Ok(()))
}

/// Settle what the buffer will hold, and for bytes suppress all conversion
/// but end-of-line conversion. Err as `resolve`. A reread that leaves bytes
/// as bytes has nothing to tell.
fn represent(cx: &mut Leaf<'_>, r: &mut [Value]) -> std::result::Result<std::result::Result<(), Value>, Fault> {
    let current = if cx.buffer_shape()?.unibyte { Representation::Bytes } else { Representation::Text };
    let (for_unibyte, raw_type) = byte_attributes(cx, r[CODING])?;
    let target = target(r[VISIT] != Value::NIL, r[REPLACE] != Value::NIL, current, for_unibyte, raw_type);
    if target == Representation::Bytes {
        match raw_text_coding_system(cx, r[CODING])? {
            Ok(coding) => r[CODING] = coding,
            Err(name) => return Ok(Err(name)),
        }
    }
    if target != current {
        r[FLAGS] = checked_fixnum(flags(r) | SWITCH)?;
    } else if r[REPLACE] != Value::NIL {
        r[REASON] = Value::NIL;
    }
    Ok(Ok(()))
}

/// fileio.c:5086-5101: visiting by a for-unibyte coding makes the buffer
/// unibyte, through `Fset_buffer_multibyte` when nothing was read.
fn decided(cx: &mut Leaf<'_>, mut r: Vec<Value>) -> Next {
    if r[REPLACE] != Value::NIL && has(&r, SWITCH) { return switch(cx, r); }
    if r[REPLACE] != Value::NIL && r[PREPARED] == Value::NIL && { let (_, begv, zv) = cx.point_extent()?; begv < zv } {
        return replace(cx, r);
    }
    if has(&r, DECIDED_FIRST) && has(&r, MODIFYING) && count(&r) > 0 && r[PREPARED] == Value::NIL {
        return prepare(cx, r, RESUME_DECIDED);
    }
    // fileio.c:5008, after the read that followed this decision.
    if has(&r, DECIDED_FIRST) && count(&r) > 0 {
        let deactivate = cx.intern("deactivate-mark");
        cx.variable_set(deactivate, Value::TRUE)?;
    }
    // A REPLACE that switches is done above, so this one starts from text.
    let make_unibyte = has(&r, SWITCH);
    if make_unibyte && count(&r) == 0 {
        let f = cx.intern("set-buffer-multibyte");
        return Ok(Step::Call { f, args: vec![Value::NIL], then: made_unibyte, saved: r });
    }
    let (mut bytes, mut coding) = (r[BYTES], r[CODING]);
    let streamed = super::fileio_stream::try_stream_insert(cx, &mut bytes, &mut coding, count(&r), make_unibyte)?;
    (r[BYTES], r[CODING]) = (bytes, coding);
    if let Some(inserted) = streamed { return after_inserted(cx, r, inserted); }
    let decoded = decode(cx, &r)?;
    if make_unibyte { cx.fileio_commit_unibyte()?; }
    insert_decoded(cx, r, decoded)
}

fn made_unibyte(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    let r = saved.to_vec();
    let decoded = decode(cx, &r)?;
    insert_decoded(cx, r, decoded)
}

/// `decode_coding_gap`'s result for the read bytes: the decoded string and
/// the coding system that decoded it, or None when nothing was read.
pub(super) fn decode(cx: &mut Leaf<'_>, r: &[Value]) -> std::result::Result<Option<(Value, Value)>, Fault> {
    if r[BYTES] == Value::NIL || count(r) == 0 { return Ok(None); }
    let coding = r[CODING];
    super::fileio::input_coding(cx, coding)?;
    let bytes = cx.file_chunks_into_string(r[BYTES]);
    cx.quittable(|cx| cx.coding_decode_file(bytes, coding)).map(Some)
}

/// Insert DECODED at point (fileio.c:5105-5137) and signal the change of
/// a modifying read, then the visit bookkeeping (5141-5169) and
/// `last-coding-system-used`.
pub(super) fn insert_decoded(cx: &mut Leaf<'_>, mut r: Vec<Value>, decoded: Option<(Value, Value)>) -> Next {
    let mut inserted = 0;
    if let Some((text, name)) = decoded {
        let view = cx.string_view(text)?;
        let (bytes, multibyte) = (view.bytes().to_vec(), view.is_multibyte());
        inserted = cx.insert_before_point(&bytes, multibyte)?;
        if multibyte { cx.fileio_copy_string_properties(text)?; }
        r[CODING] = name;
    }
    after_inserted(cx, r, inserted)
}

fn after_inserted(cx: &mut Leaf<'_>, mut r: Vec<Value>, inserted: usize) -> Next {
    r[INSERTED] = checked_fixnum(inserted)?;
    // fileio.c:5132: signal_after_change (PT, 0, INSERTED), point before the
    // text; a REPLACE's insert_from_buffer (4859) signals with point after
    // it, then puts point back before it.
    let replacing = replacing(&r);
    if replacing && inserted > 0 { let point = cx.point_char()?; cx.goto_char_position(point + count(&r))?; }
    if (has(&r, MODIFYING) || replacing) && inserted > 0 { return signal_inserted(cx, &r); }
    signalled(cx, Value::NIL, &r)
}

fn replacing(r: &[Value]) -> bool { r[PREPARED].integer_value() == Some(RESUME_REPLACE) }

fn signal_inserted(cx: &mut Leaf<'_>, r: &[Value]) -> Next {
    let point = cx.point_char()?;
    let start = if replacing(r) { point - count(r) } else { point };
    let end = start + count(r);
    if replacing(r) && cx.after_change_runs(r[OVERLAYS] != Value::NIL, r[BEHIND] != Value::NIL || r[IN_FRONT] != Value::NIL)? && unvisited(cx, r)? {
        let signal = cx.intern("romacs--signal-change");
        let call = [signal, checked_fixnum(start)?, checked_fixnum(end)?, Value::expect_fixnum(0), r[BEHIND], r[IN_FRONT], r[OVERLAYS]];
        return unvisited_call(cx, &call, signalled, r);
    }
    match change::after(cx, start, end, 0, r[BEHIND], r[IN_FRONT], r[OVERLAYS], Resume::ReadSignalled, r)? {
        Entered::Called(step) => Ok(step),
        Entered::Done(..) => signalled(cx, Value::NIL, r),
    }
}

/// The after entry's continuation.
pub(super) fn signalled(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    if replacing(saved) && count(saved) > 0 && let Some((from, _)) = cx.pair(saved[MIDDLE]) {
        cx.goto_char_position(from.integer_value().expect("replace position"))?;
    }
    visited(cx, saved.to_vec())
}

/// fileio.c:4160-4167: HANDLER inserted for the expanded ORIG (SAVED:
/// ORIG VISIT BEG END REPLACE EMPTY-UNDO HANDLER) and returned VAL; its
/// count, when VAL is (NAME COUNT) with COUNT in range, goes on to
/// `handled:' (fileio.c:5141), which neither records the visit's modtime
/// nor unlocks, nor sets `last-coding-system-used'. The text is at FROM
/// after a REPLACE that said so, else at point.
pub(super) fn handled(cx: &mut Leaf<'_>, returned: Value, saved: &[Value]) -> Next {
    let (val, from) = cx
        .pair(returned)
        .ok_or_else(|| Fault::Wrong("consp", returned))?;
    let mut r = vec![Value::NIL; REGISTERS];
    r[ORIG] = saved[0];
    r[VISIT..=REPLACE].copy_from_slice(&saved[1..5]);
    r[FLAGS] = checked_fixnum(if saved[5] == Value::NIL { 0 } else { EMPTY_UNDO })?;
    r[HANDLER] = saved[6];
    r[VAL] = val;
    if let Some(from) = from.integer_value() {
        let (_, begv, zv) = cx.point_extent()?;
        let marker = cx.editor_point_marker()?;
        r[POINT] = cx.list(&[marker]);
        cx.goto_char_position(from.clamp(begv, zv))?;
    }
    let shape = cx.buffer_shape()?;
    let point = cx.point()?;
    let count = cx.pair(val).and_then(|(_, tail)| cx.pair(tail)).and_then(|(n, _)| n.integer_value())
        .filter(|n| (0..=shape.zv - point).contains(n));
    r[INSERTED] = checked_fixnum(count.unwrap_or(0))?;
    visited(cx, r)
}
