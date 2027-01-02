//! Read `insert-file-contents` bytes, or take those a file name handler read,
//! before `insert_coding` chooses a decoder.
use super::{Fault, Leaf, Next, Step, Value, insert_coding};
use super::file_error::file_errno;
use super::fileio::{file_offset, find_file_name_handler, metadata_missing, open_for_reading};
use crate::forwarded::VisitedModtime;
use crate::prim::leaf::metadata_modtime;
use std::ops::Range;

/// The refusals before any file is looked at, for VISIT, and fileio.c:4126
/// `empty_undo_list_p`.
pub(super) fn begin(cx: &mut Leaf<'_>, visit: Value) -> std::result::Result<bool, Fault> {
    let buffer = cx.current_buffer()?;
    if visit != Value::NIL && cx.buffer_base(buffer) != Value::NIL {
        return Err(Fault::Error(
            "Cannot do file visiting in an indirect buffer".into(),
        ));
    }
    super::buffer_state::barf_if_read_only(cx, Value::NIL)?;
    Ok(visit != Value::NIL
        && cx.variable_or_nil("buffer-undo-list")? == Value::NIL
        && cx.buffer_shape()?.empty)
}

// (romacs--insert-file-bytes BYTES FILENAME VISIT BEG END REPLACE):
// insert BYTES, which a file name handler read from FILENAME, as
// `insert-file-contents' inserts a file of this host: the coding system, text
// or bytes, REPLACE, undo and notice are the same. BEG and END are offsets in
// BYTES. Return how many characters it inserted, after point, and set
// `last-coding-system-used'.
// The handler then records the visit: the file name, its time and its lock.
// It returns this count, and the `insert-file-contents' that called it goes on
// with `format-decode' and `after-insert-file-functions'. A REPLACE keeps
// point, so it leaves that caller the place of its text; without such a caller
// it runs them itself.
defsubr! { name = "romacs--insert-file-bytes", gnu = "romacs:files", effect = Global,
fn insert_file_bytes(cx, bytes: Value, filename: Value, visit: Value, beg: Value, end: Value, replace: Value) -> Next {
    let empty_undo = begin(cx, visit)?;
    if !cx.is_string(filename) { return Err(Fault::Wrong("stringp", filename)); }
    let empty = cx.buffer_shape()?.empty;
    let args = [visit, beg, end, replace];
    let range = input_range(cx, args, empty)?;
    let modifying = visit == Value::NIL && !range.is_empty();
    let bytes = supplied(cx, bytes, &range)?;
    if modifying && replace == Value::NIL { check_insertion(cx)?; }
    let read = insert_coding::Read {
        orig: filename,
        args,
        bytes: Some(bytes),
        source: insert_coding::Source::Handler,
        empty_undo,
        had_text: !empty,
        modifying,
        tail: None,
    };
    insert_coding::start(cx, read)
}}

// (romacs--insert-file-range VISIT BEG END REPLACE):
// what a file name handler is to read for these arguments of
// `insert-file-contents', as (OFFSET . LENGTH), with LENGTH nil to the end of
// the file. It refuses what a read of a file of this host refuses, before the
// handler looks for the file.
defsubr! { name = "romacs--insert-file-range", gnu = "romacs:files", effect = Reads,
fn insert_file_range(cx, visit: Value, beg: Value, end: Value, replace: Value) {
    let empty = cx.buffer_shape()?.empty;
    let range = input_range(cx, [visit, beg, end, replace], empty)?;
    let offset = cx.bigint(range.start.into());
    let length = if end == Value::NIL { Value::NIL } else { cx.bigint((range.end - range.start).into()) };
    Ok(cx.cons(offset, length))
}}

/// The part of BYTES in RANGE. Decoded text is refused: its bytes are gone.
fn supplied(
    cx: &Leaf<'_>,
    bytes: Value,
    range: &Range<u64>,
) -> std::result::Result<romacs_store::BytePiece, Fault> {
    if !cx.is_string(bytes) {
        return Err(Fault::Wrong("stringp", bytes));
    }
    let piece = cx.with_text(bytes, |text| {
        let octets = text.bytes();
        if text.is_multibyte() && !octets.is_ascii() {
            return None;
        }
        let offset = |at: u64| usize::try_from(at).unwrap_or(usize::MAX).min(octets.len());
        Some(romacs_store::BytePiece::octets(
            &octets[offset(range.start)..offset(range.end)],
        ))
    })?;
    piece.ok_or_else(|| {
        Fault::Error("The bytes of a file must be a unibyte string, not decoded text".into())
    })
}

/// fileio.c:4160-4167: a handler for the expanded ORIG inserts, and GNU's
/// tail from `handled:' follows (insert_coding.rs `handled').
pub(super) fn insert_expanded(cx: &mut Leaf<'_>, orig: Value, saved: &[Value]) -> Next {
    let [visit, beg, end, replace, empty_undo] = saved[..5] else { unreachable!() };
    let operation = cx.intern("insert-file-contents");
    let f = find_file_name_handler(cx, orig, operation)?;
    if f != Value::NIL {
        return through_handler(cx, vec![orig, visit, beg, end, replace, empty_undo, f]);
    }
    let path = cx.file_name_path(orig)?;
    let shape = cx.buffer_shape()?;
    let empty_undo = empty_undo != Value::NIL;
    let visiting = visit != Value::NIL;
    let args = [visit, beg, end, replace];
    let range = input_range(cx, args, shape.empty)?;
    let modifying = !visiting && !range.is_empty();
    let read = |bytes, modtime, errno, tail| insert_coding::Read {
        orig,
        args,
        bytes,
        source: insert_coding::Source::File { modtime, errno },
        empty_undo,
        had_text: !shape.empty,
        modifying,
        tail,
    };
    let mut file = match open_for_reading(&path) {
        Ok(file) => file,
        Err(error) => {
            if !visiting {
                return Err(file_errno(cx, "Opening input file", orig, &error));
            }
            if replace != Value::NIL && !shape.empty {
                return Err(Fault::unsupported("insert-file-contents REPLACE"));
            }
            // notfound (fileio.c:5016): visiting completes, then the error.
            let modtime = if metadata_missing(&error) {
                VisitedModtime::Missing
            } else { VisitedModtime::Unknown };
            return insert_coding::start(cx, read(None, modtime, error.raw_os_error().unwrap_or(libc::EIO), None));
        }
    };
    let meta = checked_input(cx, &file, orig, modifying && replace == Value::NIL)?;
    // BEG..END through the boundary, which sees the bytes consumed; a seek
    // or read error discards what was read.
    let chunks = file.read_range_chunks(range.start, range.end - range.start, romacs_store::CHUNK_BYTES)
        .map_err(|e| file_errno(cx, "Read error", orig, &e))?;
    let bytes = romacs_store::BytePiece::from_raw_chunks(chunks);
    let tail = auto_coding_tail(bytes.len(), meta.len(), range.start, range.end);
    insert_coding::start(cx, read(Some(bytes), metadata_modtime(&meta), 0, tail))
}

/// Call the handler at the end of SAVED (`handled`'s). Its value comes back as
/// (VAL . FROM), where FROM is nil or where a REPLACE of this buffer by
/// `romacs--insert-file-bytes` put its text (`insert_coding_visit.rs`
/// `left_to_caller`). The binding nests with the reads, and leaves with an
/// error or a waiting turn.
fn through_handler(cx: &mut Leaf<'_>, saved: Vec<Value>) -> Next {
    insert_coding::cached_closure_then(
        cx,
        "romacs--insert-file-contents-handler",
        "(lambda (romacs--handler romacs--buffer &rest romacs--args)
           (let ((romacs--replaced-at (list romacs--buffer)))
             (cons (apply romacs--handler romacs--args)
                   (and (eq romacs--buffer (current-buffer)) (cdr romacs--replaced-at)))))",
        |cx, closure, saved| {
            let operation = cx.intern("insert-file-contents");
            let mut args = vec![saved[6], cx.current_buffer()?, operation];
            args.extend_from_slice(&saved[..5]);
            Ok(Step::Call {
                f: closure,
                args,
                then: insert_coding::handled,
                saved: saved.to_vec(),
            })
        },
        saved,
    )
}

fn input_range(cx: &Leaf<'_>, [visit, beg, end, replace]: [Value; 4], empty: bool)
    -> std::result::Result<Range<u64>, Fault> {
    if visit != Value::NIL {
        if beg != Value::NIL || end != Value::NIL {
            return Err(Fault::Error("Attempt to visit less than an entire file".into()));
        }
        if !empty && replace == Value::NIL {
            return Err(Fault::Error("Cannot do file visiting in a non-empty buffer".into()));
        }
    }
    let beg_offset = if beg == Value::NIL { 0 } else { file_offset(cx, beg)? };
    let end_offset = if end == Value::NIL { u64::MAX } else { file_offset(cx, end)? }.max(beg_offset);
    Ok(beg_offset..end_offset)
}

fn checked_input(cx: &mut Leaf<'_>, file: &crate::host::Input, orig: Value, inserting: bool)
    -> std::result::Result<std::fs::Metadata, Fault> {
    let meta = file.stat().map_err(|e| file_errno(cx, "Input file status", orig, &e))?;
    if meta.file_type().is_dir() {
        let error = std::io::Error::from_raw_os_error(libc::EISDIR); // fileio.c:4234
        return Err(file_errno(cx, "Read error", orig, &error));
    }
    if !meta.file_type().is_file() {
        return Err(Fault::unsupported("insert-file-contents of a non-regular file"));
    }
    // REPLACE checks just the ranges it changes.
    if inserting {
        check_insertion(cx)?;
    }
    Ok(meta)
}

fn check_insertion(cx: &mut Leaf<'_>) -> std::result::Result<(), Fault> {
    let inhibit = cx.variable_or_nil("inhibit-read-only")?;
    cx.fileio_check_insertion(inhibit)
}

/// fileio.c:4344-4373: when the first 4 KiB read stops short of END,
/// set-auto-coding-function sees 1 KiB of head and the tail from 3 KiB
/// before the end of the file (or of END), never overlapping that read;
/// a file ending at exactly 4 KiB gives an empty tail.
fn auto_coding_tail(read_len: usize, size: u64, beg_offset: u64, end_offset: u64) -> Option<usize> {
    (read_len >= 4 * 1024 && beg_offset + 4 * 1024 < end_offset).then(|| {
        let start = if size.saturating_sub(3 * 1024) <= beg_offset + 4 * 1024 {
            4 * 1024
        } else {
            size.saturating_sub(3 * 1024).min(end_offset.saturating_sub(3 * 1024)).saturating_sub(beg_offset)
        };
        usize::try_from(start).unwrap_or(usize::MAX)
    })
}
