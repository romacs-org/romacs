//! A session image's container (lisp/session/restart/warm-restart.el): a printed Lisp form
//! and a table of text blobs, each the raw internal bytes of one buffer's
//! whole text. Lisp prints and reads the form; only the text, which is the
//! bulk, crosses here, as snapshots, never through a coding system.
//! Not in GNU (ledger/divergences VM2-SESSION-IMAGE).
//!
//! The file is `ROMACS-SESSION 1`, one header line per part (`FORM` first,
//! then one `BLOB` per buffer: its byte length, 1 when multibyte, and the
//! SHA-1 of its bytes), an empty line, then the parts' bytes in that
//! order. It is written to a temporary name in its directory (mode 0600,
//! as it holds buffer text), synced, renamed over FILE and the directory
//! synced, by a thread of its own (`session_writer.rs`), so a reader sees a
//! whole image or none; a reader refuses an image any part of which differs
//! from its digest, before any of it is used.
use super::{Fault, Leaf, Value};
use crate::prim::leaf::io_text;
use crate::host;
use crate::session_writer::{Failure, Image, Landed, MAGIC, SESSION};
use std::io::{BufRead, BufReader, Read};
use std::time::{Duration, Instant};

/// Validated text ready to move into a Lisp string. Multibyte parts
/// carry the character count and UTF-8 validity from validation.
#[derive(Debug)]
struct Part {
    bytes: Vec<u8>,
    multibyte: Option<(usize, bool)>,
}

impl Part {
    fn string(self, cx: &mut Leaf<'_>) -> Value {
        match self.multibyte {
            Some((chars, utf8)) => cx.make_multibyte_string(self.bytes, chars, utf8),
            None => cx.make_string(self.bytes, false),
        }
    }
}

fn file_fault(cx: &mut Leaf<'_>, operation: &str, file: Value, message: &str) -> Fault {
    super::file_error::file_condition(cx, "file-error", Some(operation), &[file], message)
}

/// How long a wait goes without looking whether a key quits it.
const POLL: Duration = Duration::from_millis(20);

/// A posted job's ticket, or why the writer did not take it.
fn posted(cx: &mut Leaf<'_>, operation: &str, file: Value, ticket: std::io::Result<u64>) -> Result<Value, Fault> {
    let ticket = ticket.map_err(|e| file_fault(cx, operation, file, &io_text(&e)))?;
    Value::fixnum(ticket).ok_or_else(|| Fault::Error("session image tickets exhausted".into()))
}

// Have the session image FILE written: FORM, a string (the printed plist),
// and the whole text of each buffer of BUFFERS, a list, narrowing aside, as
// they are now. Return at once, a ticket for `romacs--session-image-settle'.
// Images and removals reach the disk in the order they were asked for.
defsubr! { name = "romacs--session-image-write", gnu = "romacs:session-image", effect = Global,
fn session_image_write(cx, file: Value, form: Value, buffers: Value) {
    let path = cx.file_name_path(file)?;
    // Validate FORM first. Borrow its bytes only after the list walk,
    // which can poll quit and needs exclusive access to the leaf.
    if !cx.is_readable_string(form) { return Err(Fault::Wrong("stringp", form)); }
    let list = cx.list_elements(buffers).map_err(|fault| match fault {
        Fault::Wrong("listp", _) => Fault::Wrong("listp", buffers),
        other => other,
    })?;
    let mut texts = Vec::with_capacity(list.len());
    for buffer in list {
        if !cx.lifecycle_live_p(buffer) { return Err(Fault::Wrong("buffer-live-p", buffer)); }
        texts.push(cx.frozen_buffer_text(buffer)?);
    }
    let view = cx.string_ref(form).ok_or_else(|| Fault::Wrong("stringp", form))?;
    let ticket = SESSION.write(Image { file: path, form: view.bytes().to_vec(), form_multibyte: view.multibyte, texts });
    posted(cx, "Writing session image", file, ticket)
}}

// Have the session image FILE removed, and every image of it still on its
// way dropped; their tickets, and those of its earlier ones, are then
// unknown. Return a ticket as `romacs--session-image-write' does.
defsubr! { name = "romacs--session-image-remove", gnu = "romacs:session-image", effect = Global,
fn session_image_remove(cx, file: Value) {
    let ticket = SESSION.remove(cx.file_name_path(file)?);
    posted(cx, "Removing session image", file, ticket)
}}

// Say what became of TICKET, waiting for it at most SECONDS, by default not
// at all: nil while it is on its way, else (SIZE . UNCERTAIN), told once.
// UNCERTAIN is nil, or why the file, in place and whole, may not outlive a
// power cut. An error when the disk did not take it, its file left as it
// was. A quit leaves it on its way.
defsubr! { name = "romacs--session-image-settle", gnu = "romacs:session-image", effect = Global,
fn session_image_settle(cx, ticket: Value; optional seconds: Value) {
    let id = ticket.integer_value().and_then(|id| u64::try_from(id).ok()).ok_or_else(|| Fault::Wrong("natnump", ticket))?;
    let patience = match seconds {
        Value::NIL => Duration::ZERO,
        _ => seconds.integer_value().and_then(|n| u64::try_from(n).ok()).map(Duration::from_secs)
            .ok_or_else(|| Fault::Wrong("natnump", seconds))?,
    };
    // HOST(Instant::now, pure): how long this wait has gone
    let begun = Instant::now();
    let ended = cx.quittable(|cx| loop {
        let ended = SESSION.take(id).map_err(|_| Fault::Error("No such session image on its way".into()))?;
        let left = patience.saturating_sub(begun.elapsed());
        if ended.is_some() || left.is_zero() { return Ok(ended); }
        cx.native_poll()?;
        // HOST(block): waits for this process's own writer, a poll at a time
        host::blocking("session-image", "block", || SESSION.wait(id, left.min(POLL)));
    })?;
    match ended {
        None => Ok(Value::NIL),
        Some(Ok(Landed { size, uncertain })) => {
            let size = Value::fixnum(size).ok_or_else(|| Fault::Error("session image size exceeds fixnum range".into()))?;
            let uncertain = uncertain.map_or(Value::NIL, |error| cx.make_string(io_text(&error).into_bytes(), false));
            Ok(cx.cons(size, uncertain))
        }
        Some(Err(Failure { file, error })) => {
            let file = cx.file_name_value(std::os::unix::ffi::OsStrExt::as_bytes(file.as_os_str()));
            Err(file_fault(cx, "Session image", file, &io_text(&error)))
        }
    }
}}

/// A header line with a 20-digit length needs at most 69 bytes.
const LINE_LIMIT: u64 = 80;
const CHUNK: usize = 1024 * 1024;

struct Entry {
    len: usize,
    multibyte: bool,
    digest: [u8; 40],
}

enum ReadError {
    File(String),
    Quit(Fault),
}

impl From<std::io::Error> for ReadError {
    fn from(error: std::io::Error) -> Self { Self::File(io_text(&error)) }
}

impl From<&str> for ReadError {
    fn from(reason: &str) -> Self { Self::File(reason.into()) }
}

fn entry(line: &[u8], expected: &str) -> Result<Entry, ReadError> {
    let line = std::str::from_utf8(line).map_err(|_| "bad header line")?;
    let mut words = line.split(' ');
    if words.next() != Some(expected) { return Err("bad header line".into()); }
    let len = words.next().and_then(|n| n.parse().ok()).ok_or("bad part length")?;
    let multibyte = match words.next() {
        Some("1") => true, Some("0") => false, _ => return Err("bad part flag".into()),
    };
    let digest = words.next().ok_or("part without a digest")?.as_bytes().try_into().map_err(|_| "bad digest")?;
    if words.next().is_some() { return Err("bad header line".into()); }
    Ok(Entry { len, multibyte, digest })
}

/// Charge both header and payload against the open file before reserving
/// any payload. A declared length alone must never size an allocation.
fn entries(input: &mut impl BufRead, size: u64, poll: &mut impl FnMut() -> Result<(), ReadError>) -> Result<Vec<Entry>, ReadError> {
    let mut magic = [0; MAGIC.len()];
    input.read_exact(&mut magic)?;
    if magic != MAGIC { return Err("not a session image".into()); }
    let mut left = size.checked_sub(MAGIC.len() as u64).ok_or("truncated header")?;
    let mut entries = Vec::new();
    let mut line = Vec::new();
    loop {
        if entries.len().is_multiple_of(512) { poll()?; }
        line.clear();
        let n = input.by_ref().take(LINE_LIMIT).read_until(b'\n', &mut line)?;
        if line.pop() != Some(b'\n') { return Err("truncated header".into()); }
        left = left.checked_sub(n as u64).ok_or("truncated image")?;
        if line.is_empty() { break; }
        let item = entry(&line, if entries.is_empty() { "FORM" } else { "BLOB" })?;
        left = left.checked_sub(item.len as u64).ok_or("truncated image")?;
        entries.push(item);
    }
    if entries.is_empty() { return Err("no form".into()); }
    if left != 0 { return Err("trailing bytes after the last part".into()); }
    Ok(entries)
}

fn read_parts(input: &mut impl BufRead, size: u64, mut poll: impl FnMut() -> Result<(), ReadError>) -> Result<Vec<Part>, ReadError> {
    use sha1::Digest;
    let entries = entries(input, size, &mut poll)?;
    let mut parts = Vec::with_capacity(entries.len());
    for (index, item) in entries.into_iter().enumerate() {
        poll()?;
        let mut bytes = Vec::new();
        bytes.try_reserve_exact(item.len).map_err(|_| "session image part too large")?;
        let mut hash = sha1::Sha1::new();
        for start in (0..item.len).step_by(CHUNK) {
            if start != 0 { poll()?; }
            bytes.resize((start + CHUNK).min(item.len), 0);
            let block = &mut bytes[start..];
            input.read_exact(block)?;
            hash.update(block);
        }
        if crate::digest::hex(&hash.finalize()).as_bytes() != item.digest {
            return Err(ReadError::File(format!("part {index} differs from its digest")));
        }
        let multibyte = if item.multibyte { Some(internal(&bytes, index, &mut poll)?) } else { None };
        parts.push(Part { bytes, multibyte });
    }
    // The file could have grown since stat, even within the read-ahead buffer.
    if !input.fill_buf()?.is_empty() { return Err("trailing bytes after the last part".into()); }
    Ok(parts)
}

/// Validate and count once, including GNU's non-UTF-8 internal characters.
fn internal(bytes: &[u8], index: usize, poll: &mut impl FnMut() -> Result<(), ReadError>) -> Result<(usize, bool), ReadError> {
    const BLOCK: usize = 64 * 1024;
    let mut rest = bytes;
    let mut count = 0;
    let mut utf8 = true;
    while !rest.is_empty() {
        poll()?;
        // An internal character has at most four continuation bytes.
        // Bound the lookback even on a run of invalid continuations.
        let mut end = rest.len().min(BLOCK);
        while end > BLOCK - 4 && rest.get(end).is_some_and(|b| b & 0xc0 == 0x80) {
            end -= 1;
        }
        let (mut block, tail) = rest.split_at(end);
        rest = tail;
        if block.is_ascii() {
            count += block.len();
        } else if let Ok(text) = std::str::from_utf8(block) {
            count += text.chars().count();
        } else {
            utf8 = false;
            while !block.is_empty() {
                let Some((_, width)) = crate::lstring::decode_char(block) else {
                    return Err(ReadError::File(format!("part {index} is not internal text")));
                };
                block = &block[width..];
                count += 1;
            }
        }
    }
    Ok((count, utf8))
}

// Read the session image FILE: (FORM . BLOBS), FORM the printed plist as a
// string and BLOBS a vector of the text strings, in the order written.
defsubr! { name = "romacs--session-image-read", gnu = "romacs:session-image", effect = Reads,
fn session_image_read(cx, file: Value) {
    let path = cx.file_name_path(file)?;
    let fail = |cx: &mut Leaf<'_>, message: &str| file_fault(cx, "Reading session image", file, message);
    let input = host::open_input(&path, 0).map_err(|e| fail(cx, &io_text(&e)))?;
    let size = input.stat().map_err(|e| fail(cx, &io_text(&e)))?.len();
    let parts = cx.quittable(|cx| {
        read_parts(&mut BufReader::new(input), size, || cx.native_poll().map_err(ReadError::Quit)).map_err(|error| match error {
            ReadError::File(reason) => fail(cx, &reason),
            ReadError::Quit(fault) => fault,
        })
    })?;
    let mut parts = parts.into_iter();
    let form = parts.next().ok_or_else(|| fail(cx, "no form"))?.string(cx);
    let blobs = parts.map(|part| part.string(cx)).collect();
    let blobs = cx.vector_from(blobs);
    Ok(cx.cons(form, blobs))
}}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session_writer::header;

    fn sha1(bytes: &[u8]) -> String {
        use sha1::Digest;
        crate::digest::hex(&sha1::Sha1::digest(bytes))
    }

    fn image(parts: &[(&str, &[u8], bool)]) -> Vec<u8> {
        let mut out = header(&parts.iter().map(|(k, b, m)| (*k, b.len(), *m, sha1(b))).collect::<Vec<_>>());
        for (_, bytes, _) in parts { out.extend_from_slice(bytes); }
        out
    }

    fn parts(bytes: &[u8]) -> Result<Vec<Part>, String> {
        let mut input = bytes;
        read_parts(&mut input, bytes.len() as u64, || Ok(())).map_err(|error| match error {
            ReadError::File(reason) => reason,
            ReadError::Quit(_) => panic!("unexpected quit"),
        })
    }

    #[test]
    fn parts_round_trip_and_refuse_damage() {
        let raw = [b'a', 0xC1, 0xBF, b'z'];
        let whole = image(&[("FORM", b"(:schema 1)", true), ("BLOB", "λ\n".as_bytes(), true),
                            ("BLOB", &[0xff, 0x00], false), ("BLOB", &raw, true)]);
        let read = parts(&whole).unwrap();
        assert_eq!(read.len(), 4);
        assert_eq!(read[0].bytes, b"(:schema 1)");
        assert_eq!(read[1].bytes, "λ\n".as_bytes());
        assert!(read[2].multibyte.is_none() && read[2].bytes == [0xff, 0x00]);
        assert_eq!(read[3].bytes, raw);
        assert_eq!(read[1].multibyte, Some((2, true)));
        assert_eq!(read[3].multibyte, Some((3, false)));
        assert!(parts(&whole[..whole.len() - 1]).unwrap_err().contains("truncated"));
        let mut longer = whole.clone();
        longer.push(b'x');
        assert!(parts(&longer).unwrap_err().contains("trailing"));
        let bad = image(&[("FORM", b"()", true), ("BLOB", &[0xff], true)]);
        assert!(parts(&bad).unwrap_err().contains("internal"));
        let mut flipped = whole.clone();
        let last = flipped.len() - 1;
        flipped[last] ^= 1;
        assert!(parts(&flipped).unwrap_err().contains("digest"), "a same-length corruption is refused");
        assert!(parts(b"ROMACS-SESSION 2\n").is_err());
    }

    #[test]
    fn refuses_hostile_lengths_and_malformed_headers() {
        let huge = header(&[("FORM", usize::MAX, true, sha1(b""))]);
        assert!(parts(&huge).unwrap_err().contains("truncated"));
        let mut long = MAGIC.to_vec();
        long.extend_from_slice(&[b'x'; 200]);
        let mut input = &long[..];
        assert!(read_parts(&mut input, long.len() as u64, || Ok(())).is_err());
        assert_eq!(input.len() as u64, 200 - LINE_LIMIT);
        assert!(parts(&header(&[])).is_err());
        assert!(parts(&image(&[("BLOB", b"", false)])).is_err());
        assert!(parts(&image(&[("FORM", b"", true), ("FORM", b"", true)])).is_err());
        assert!(parts(&image(&[("FORM", b"", true), ("BLOB", b"", false)])).is_ok());
    }

    #[test]
    fn exact_eof_even_when_the_file_changes_after_stat() {
        let mut whole = image(&[("FORM", b"()", true)]);
        let size = whole.len() as u64;
        let mut short = &whole[..whole.len() - 1];
        assert!(read_parts(&mut short, size, || Ok(())).is_err());
        whole.push(0);
        let mut input = BufReader::new(&whole[..]);
        assert!(matches!(read_parts(&mut input, size, || Ok(())), Err(ReadError::File(e)) if e.contains("trailing")));
    }

    #[test]
    fn quit_between_blocks_and_validate_split_characters() {
        let mut bytes = vec![b'a'; CHUNK - 1];
        bytes.extend_from_slice("λ".as_bytes());
        let whole = image(&[("FORM", b"", true), ("BLOB", &bytes, true)]);
        let mut input = &whole[..];
        let mut polls = 0;
        let result = read_parts(&mut input, whole.len() as u64, || {
            polls += 1;
            if polls == 4 { Err(ReadError::Quit(Fault::Escape)) } else { Ok(()) }
        });
        assert!(matches!(result, Err(ReadError::Quit(Fault::Escape))));
        assert_eq!(input.len(), 1);
        let read = parts(&whole).unwrap();
        assert_eq!(read[1].bytes, bytes);
        assert_eq!(read[1].multibyte, Some((CHUNK, true)));
    }

    #[test]
    fn primitive_preserves_byte_modes_and_refuses_a_bad_last_blob() -> crate::Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("session");
        let mut bytes = image(&[("FORM", b"()", true), ("BLOB", &[0xff], false), ("BLOB", &[0xc1, 0xbf], true)]);
        std::fs::write(&file, &bytes).unwrap();
        let mut vm = crate::Vm::new();
        let read = format!("(romacs--session-image-read {file:?})");
        let check = format!("(let ((image {read}))
            (let ((a (aref (cdr image) 0)) (b (aref (cdr image) 1)))
              (list (car image) (length (cdr image)) (aref a 0) (length b) (string-bytes b) (aref b 0))))");
        assert_eq!(vm.eval_source(&check)?.display()?, r#"("()" 2 255 1 2 4194303)"#);
        *bytes.last_mut().unwrap() ^= 1;
        std::fs::write(&file, bytes).unwrap();
        let refuse = format!("(condition-case nil {read} (file-error 'refused))");
        assert_eq!(vm.eval_source(&refuse)?.display()?, "refused");
        Ok(())
    }

    #[test]
    fn quit_during_valid_multibyte_text_validation() {
        let text = "€".repeat(CHUNK);
        let mut polls = 0;
        let result = internal(text.as_bytes(), 1, &mut || {
            polls += 1;
            if polls == 3 { Err(ReadError::Quit(Fault::Escape)) } else { Ok(()) }
        });
        assert!(matches!(result, Err(ReadError::Quit(Fault::Escape))));
        assert!(matches!(internal(text.as_bytes(), 1, &mut || Ok(())), Ok((CHUNK, true))));
    }
}
