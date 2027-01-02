//! Bounded positional byte scanners over `journal.jsonl`: notes, first/last
//! seq, backward record lookup, binary-search seam lookup, run-note lookup,
//! and ACP steer cut verification.

use std::collections::HashSet;
use std::fs::File;
use std::io;
use std::ops::ControlFlow;
use std::os::unix::fs::FileExt;
use std::path::Path;

use memchr::memmem;
use serde_json::Value as Json;

use super::CHUNK;
use crate::{Transcript, wire};

/// Failure during a quittable `journal.jsonl` scan.
#[derive(Debug)]
pub enum JournalErr<E> {
    Io(io::Error),
    Quit(E),
}

/// Outcome of scanning backward for a record by `seq` (`after_seq`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AfterSeq {
    Offset(u64),
    Beyond,
    NotFound,
}

fn open_file(path: &Path) -> io::Result<(File, u64)> {
    // HOST(File::open, block): open session journal for bounded positional reads
    let file = File::open(path)?;
    // HOST(metadata, pure): inspect opened journal size for range clamping
    let meta = file.metadata()?;
    // HOST(Path::is_dir, pure): reject directory path
    if meta.is_dir() {
        return Err(io::Error::from(rustix::io::Errno::ISDIR));
    }
    Ok((file, meta.len()))
}

fn read_exact_slice(file: &File, offset: u64, buf: &mut [u8]) -> io::Result<()> {
    // HOST(pure): positional read of a journal chunk from an opened file
    file.read_exact_at(buf, offset)
}

fn byte_before_is_newline(file: &File, offset: u64) -> io::Result<bool> {
    if offset == 0 {
        return Ok(true);
    }
    let mut byte = [0u8; 1];
    read_exact_slice(file, offset - 1, &mut byte)?;
    Ok(byte[0] == b'\n')
}

/// Match `"seq":([0-9]+),"t":[-+.0-9eE]+}$` at the end of `line`.
pub(super) fn line_seq_trailing(line: &[u8]) -> Option<u64> {
    let body = line.strip_suffix(b"}")?;
    let time_end = body.len();
    let time_start = body
        .iter()
        .rposition(|&b| !matches!(b, b'0'..=b'9' | b'-' | b'+' | b'.' | b'e' | b'E'))
        .map_or(0, |i| i + 1);
    if time_start == time_end {
        return None;
    }
    let before_t = body[..time_start].strip_suffix(br#","t":"#)?;
    let seq_end = before_t.len();
    let seq_start = before_t.iter().rposition(|b| !b.is_ascii_digit()).map_or(0, |i| i + 1);
    if seq_start == seq_end {
        return None;
    }
    before_t[..seq_start].strip_suffix(br#""seq":"#)?;
    std::str::from_utf8(&before_t[seq_start..seq_end]).ok()?.parse().ok()
}

/// Match `^{"seq":([0-9]+),` at the start of `line`.
pub(super) fn line_seq_leading(line: &[u8]) -> Option<u64> {
    let rest = line.strip_prefix(br#"{"seq":"#)?;
    let d_end = rest.iter().position(|b| !b.is_ascii_digit())?;
    if d_end == 0 || rest.get(d_end) != Some(&b',') {
        return None;
    }
    std::str::from_utf8(&rest[..d_end]).ok()?.parse().ok()
}

fn line_seq(line: &[u8]) -> Option<u64> {
    line_seq_trailing(line).or_else(|| line_seq_leading(line))
}

fn line_seq_in_file(file: &File, start: u64, end: u64) -> io::Result<Option<u64>> {
    let len = end.saturating_sub(start);
    if len == 0 {
        return Ok(None);
    }
    if len <= 192 {
        let mut buf = vec![0u8; usize::try_from(len).unwrap_or(0)];
        read_exact_slice(file, start, &mut buf)?;
        return Ok(line_seq(&buf));
    }
    let mut head = [0u8; 64];
    read_exact_slice(file, start, &mut head)?;
    if let Some(seq) = line_seq_leading(&head) {
        return Ok(Some(seq));
    }
    let mut tail = [0u8; 128];
    read_exact_slice(file, end - 128, &mut tail)?;
    Ok(line_seq_trailing(&tail))
}

/// Scan lines in `[lo, hi)` backward in bounded chunks, calling `visit` with
/// `(line_start, line_end, has_newline, in_chunk_slice)` for each complete line
/// starting inside `[lo, hi)` (skipping any partial line begun before `lo`).
fn scan_lines_backward<E, T>(
    file: &File,
    (lo, hi): (u64, u64),
    poll: &mut impl FnMut() -> Result<(), E>,
    mut visit: impl FnMut(u64, u64, bool, Option<&[u8]>) -> io::Result<ControlFlow<T>>,
) -> Result<Option<T>, JournalErr<E>> {
    if lo >= hi {
        return Ok(None);
    }
    let lo_complete = byte_before_is_newline(file, lo).map_err(JournalErr::Io)?;
    let mut buf = Vec::new();
    let mut chunk_end = hi;
    let mut line_end = hi;
    let mut has_nl = false;
    while chunk_end > lo {
        poll().map_err(JournalErr::Quit)?;
        let chunk_start = chunk_end.saturating_sub(CHUNK as u64).max(lo);
        let len = usize::try_from(chunk_end - chunk_start).unwrap_or(0);
        buf.resize(len, 0);
        read_exact_slice(file, chunk_start, &mut buf).map_err(JournalErr::Io)?;
        let mut rel = len;
        if chunk_end == hi && buf.last() == Some(&b'\n') {
            line_end = hi - 1;
            has_nl = true;
            rel -= 1;
        }
        while let Some(nl) = memchr::memrchr(b'\n', &buf[..rel]) {
            let start = chunk_start + nl as u64 + 1;
            let slice = (line_end <= chunk_end)
                .then(|| &buf[nl + 1..usize::try_from(line_end - chunk_start).unwrap_or(0)]);
            if let ControlFlow::Break(found) = visit(start, line_end, has_nl, slice).map_err(JournalErr::Io)? {
                return Ok(Some(found));
            }
            line_end = chunk_start + nl as u64;
            has_nl = true;
            rel = nl;
        }
        if chunk_start == lo && lo_complete {
            let slice = (line_end <= chunk_end)
                .then(|| &buf[..usize::try_from(line_end - chunk_start).unwrap_or(0)]);
            if let ControlFlow::Break(found) = visit(lo, line_end, has_nl, slice).map_err(JournalErr::Io)? {
                return Ok(Some(found));
            }
        }
        chunk_end = chunk_start;
    }
    Ok(None)
}

/// Scan `journal.jsonl` at `path` between byte offsets `from` (inclusive) and
/// `end` (exclusive, clamped to EOF) for note records whose `note.type` equals
/// `note_type`. Return the raw JSON strings of matching `note` objects, oldest
/// first. Missing paths return an empty list.
///
/// # Errors
///
/// Returns `JournalErr::Quit` if `poll` cancels the scan, or `JournalErr::Io`
/// on an unexpected open or read failure.
pub fn notes<E>(
    path: &Path,
    note_type: &str,
    from: u64,
    end: Option<u64>,
    mut poll: impl FnMut() -> Result<(), E>,
) -> Result<Vec<String>, JournalErr<E>> {
    let (file, size) = match open_file(path) {
        Ok(opened) => opened,
        Err(err) if matches!(err.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) => {
            return Ok(Vec::new());
        }
        Err(err) => return Err(JournalErr::Io(err)),
    };
    let hi = end.map_or(size, |limit| limit.min(size));
    if from >= hi {
        return Ok(Vec::new());
    }
    let Ok(encoded) = serde_json::to_string(note_type) else {
        return Ok(Vec::new());
    };
    let needle = format!("\"type\":{encoded}");
    let finder = memmem::Finder::new(needle.as_bytes());
    scan_notes(&file, (from, hi), note_type, &finder, &mut poll)
}

fn collect_note(line: &[u8], note_type: &str, finder: &memmem::Finder<'_>, out: &mut Vec<String>) {
    if finder.find(line).is_none() {
        return;
    }
    if let Ok(record) = serde_json::from_slice::<Json>(line)
        && let Some(note) = record.get("note").filter(|v| v.is_object())
        && note.get("type").and_then(Json::as_str) == Some(note_type)
        && let Ok(text) = serde_json::to_string(note)
    {
        out.push(text);
    }
}

fn scan_notes<E>(
    file: &File,
    (from, hi): (u64, u64),
    note_type: &str,
    finder: &memmem::Finder<'_>,
    poll: &mut impl FnMut() -> Result<(), E>,
) -> Result<Vec<String>, JournalErr<E>> {
    let max_line = usize::try_from(Transcript::LARGE).unwrap_or(usize::MAX);
    let mut buf = vec![0u8; CHUNK];
    let mut line = Vec::new();
    let mut oversized = false;
    let mut out = Vec::new();
    let mut pos = from;
    while pos < hi {
        poll().map_err(JournalErr::Quit)?;
        let take = usize::try_from((hi - pos).min(CHUNK as u64)).unwrap_or(0);
        read_exact_slice(file, pos, &mut buf[..take]).map_err(JournalErr::Io)?;
        pos += take as u64;
        let mut rest = &buf[..take];
        while let Some(nl) = memchr::memchr(b'\n', rest) {
            if !oversized {
                if line.is_empty() {
                    if nl <= max_line {
                        collect_note(&rest[..nl], note_type, finder, &mut out);
                    }
                } else if line.len() + nl <= max_line {
                    line.extend_from_slice(&rest[..nl]);
                    collect_note(&line, note_type, finder, &mut out);
                }
            }
            line.clear();
            oversized = false;
            rest = &rest[nl + 1..];
        }
        if !oversized && !rest.is_empty() {
            if line.len() + rest.len() > max_line {
                line.clear();
                oversized = true;
            } else {
                line.extend_from_slice(rest);
            }
        }
    }
    if !oversized && !line.is_empty() {
        collect_note(&line, note_type, finder, &mut out);
    }
    Ok(out)
}

/// The integer `seq` of `path`'s first newline-terminated JSON record within
/// the first 64 KiB, or `None`.
///
/// # Errors
///
/// Returns any I/O error opening or reading `path`.
pub fn first_seq(path: &Path) -> io::Result<Option<u64>> {
    let (file, size) = open_file(path)?;
    let take = usize::try_from(size.min(CHUNK as u64)).unwrap_or(0);
    if take == 0 {
        return Ok(None);
    }
    let mut buf = vec![0u8; take];
    read_exact_slice(&file, 0, &mut buf)?;
    let Some(nl) = memchr::memchr(b'\n', &buf) else {
        return Ok(None);
    };
    let Ok(record) = serde_json::from_slice::<Json>(&buf[..nl]) else {
        return Ok(None);
    };
    Ok(record.as_object().and_then(|obj| obj.get("seq")).and_then(Json::as_u64))
}

fn last_seq_in_slice(buf: &[u8], starts_at_line: bool) -> Option<u64> {
    let mut hi = buf.len();
    while hi > 0 {
        let line_start = memchr::memrchr(b'\n', &buf[..hi]).map_or(0, |nl| nl + 1);
        let line = &buf[line_start..hi];
        if !line.is_empty() {
            if let Some(seq) = line_seq_trailing(line) {
                return Some(seq);
            }
            if (line_start > 0 || starts_at_line)
                && let Some(seq) = line_seq_leading(line)
            {
                return Some(seq);
            }
        }
        hi = line_start.saturating_sub(1);
    }
    None
}

fn last_seq_in_file(file: &File, end: u64) -> io::Result<Option<u64>> {
    if end == 0 {
        return Ok(None);
    }
    let start = end.saturating_sub(CHUNK as u64);
    let len = usize::try_from(end - start).unwrap_or(0);
    let mut buf = vec![0u8; len];
    read_exact_slice(file, start, &mut buf)?;
    Ok(last_seq_in_slice(&buf, byte_before_is_newline(file, start)?))
}

/// The integer `seq` of `path`'s last record before byte `end` (default EOF),
/// reading at most 64 KiB before `end`. Returns `None` when `path` is absent
/// or holds no matching record.
///
/// # Errors
///
/// Returns any I/O error other than a missing path.
pub fn last_seq(path: &Path, end: Option<u64>) -> io::Result<Option<u64>> {
    let (file, size) = match open_file(path) {
        Ok(opened) => opened,
        Err(err) if matches!(err.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) => {
            return Ok(None);
        }
        Err(err) => return Err(err),
    };
    let hi = end.map_or(size, |limit| limit.min(size));
    last_seq_in_file(&file, hi)
}

/// Scan `path` backward from EOF for record `seq`. Returns `AfterSeq::Offset`
/// with the byte after the record's line (or its start byte when `at` is true),
/// `AfterSeq::Beyond` when `limit` bytes before EOF hold no match and earlier
/// bytes remain, or `AfterSeq::NotFound`.
///
/// # Errors
///
/// Returns `JournalErr::Quit` if `poll` cancels the scan, or `JournalErr::Io`
/// on an unexpected read failure while scanning an opened journal.
pub fn after_seq<E>(
    path: &Path,
    seq: u64,
    limit: Option<u64>,
    at: bool,
    mut poll: impl FnMut() -> Result<(), E>,
) -> Result<AfterSeq, JournalErr<E>> {
    let (file, size) = match open_file(path) {
        Ok(opened) => opened,
        Err(err) if matches!(err.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) => {
            return Ok(AfterSeq::NotFound);
        }
        Err(err) => return Err(JournalErr::Io(err)),
    };
    if size == 0 {
        return Ok(AfterSeq::NotFound);
    }
    let floor = limit.map_or(0, |l| size.saturating_sub(l));
    let found = scan_lines_backward(&file, (floor, size), &mut poll, |start, end, has_nl, slice| {
        let candidate = match slice {
            Some(bytes) => line_seq(bytes),
            None => line_seq_in_file(&file, start, end)?,
        };
        if candidate == Some(seq) {
            let offset = if at { start } else { (end + u64::from(has_nl)).min(size) };
            Ok(ControlFlow::Break(offset))
        } else {
            Ok(ControlFlow::Continue(()))
        }
    })?;
    Ok(match found {
        Some(offset) => AfterSeq::Offset(offset),
        None if floor > 0 => AfterSeq::Beyond,
        None => AfterSeq::NotFound,
    })
}

fn find_newline_forward<E>(
    file: &File,
    mut pos: u64,
    end: u64,
    scratch: &mut Vec<u8>,
    poll: &mut impl FnMut() -> Result<(), E>,
) -> Result<Option<u64>, JournalErr<E>> {
    while pos < end {
        poll().map_err(JournalErr::Quit)?;
        let take = usize::try_from((end - pos).min(CHUNK as u64)).unwrap_or(0);
        scratch.resize(take, 0);
        read_exact_slice(file, pos, scratch).map_err(JournalErr::Io)?;
        if let Some(rel) = memchr::memchr(b'\n', scratch) {
            return Ok(Some(pos + rel as u64));
        }
        pos += take as u64;
    }
    Ok(None)
}

fn line_at_in_file<E>(
    file: &File,
    size: u64,
    from: u64,
    scratch: &mut Vec<u8>,
    poll: &mut impl FnMut() -> Result<(), E>,
) -> Result<Option<(u64, Option<u64>)>, JournalErr<E>> {
    if from >= size {
        return Ok(None);
    }
    let base = from.saturating_sub(1);
    let take = usize::try_from((size - base).min(CHUNK as u64)).unwrap_or(0);
    scratch.resize(take, 0);
    poll().map_err(JournalErr::Quit)?;
    read_exact_slice(file, base, scratch).map_err(JournalErr::Io)?;
    let (start_rel, line_start) = if from == 0 {
        (Some(0usize), 0u64)
    } else if let Some(nl) = memchr::memchr(b'\n', scratch) {
        (Some(nl + 1), base + nl as u64 + 1)
    } else {
        let Some(nl) = find_newline_forward(file, base + take as u64, size, scratch, poll)? else {
            return Ok(None);
        };
        (None, nl + 1)
    };
    if line_start >= size {
        return Ok(None);
    }
    if let Some(rel) = start_rel
        && let Some(end_rel) = memchr::memchr(b'\n', &scratch[rel..])
    {
        return Ok(Some((line_start, line_seq(&scratch[rel..rel + end_rel]))));
    }
    let search_from = if start_rel.is_some() { base + take as u64 } else { line_start };
    let Some(line_end) = find_newline_forward(file, search_from, size, scratch, poll)? else {
        return Ok(None);
    };
    let seq = line_seq_in_file(file, line_start, line_end).map_err(JournalErr::Io)?;
    Ok(Some((line_start, seq)))
}

/// First newline-terminated line in `path` starting at or after byte `from`
/// before byte `end` (default EOF): `(start, seq)`.
///
/// # Errors
///
/// Returns `JournalErr::Io` if `path` cannot be opened or read, or
/// `JournalErr::Quit` if `poll` cancels the scan.
pub fn line_at<E>(
    path: &Path,
    from: u64,
    end: Option<u64>,
    mut poll: impl FnMut() -> Result<(), E>,
) -> Result<Option<(u64, Option<u64>)>, JournalErr<E>> {
    let (file, size) = open_file(path).map_err(JournalErr::Io)?;
    let limit = end.map_or(size, |e| e.min(size));
    let mut scratch = Vec::new();
    line_at_in_file(&file, limit, from, &mut scratch, &mut poll)
}

/// Binary-search `path` for the first record with `seq >= target`: returns
/// `(at, before_seq)`, where `at` is the byte offset of that record (or `None`)
/// and `before_seq` is the `seq` of the record before it (or `None`).
///
/// # Errors
///
/// Returns `JournalErr::Io` if `path` cannot be opened or read, or
/// `JournalErr::Quit` if `poll` cancels the scan.
pub fn past_seq<E>(
    path: &Path,
    target: u64,
    mut poll: impl FnMut() -> Result<(), E>,
) -> Result<(Option<u64>, Option<u64>), JournalErr<E>> {
    let (file, size) = open_file(path).map_err(JournalErr::Io)?;
    let mut scratch = Vec::new();
    let (mut lo, mut hi) = (0u64, size);
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        let line = line_at_in_file(&file, size, mid, &mut scratch, &mut poll)?;
        if line.is_none_or(|(_, found)| found.unwrap_or(target) >= target) {
            hi = mid;
        } else {
            lo = mid + 1;
        }
    }
    let at = line_at_in_file(&file, size, lo, &mut scratch, &mut poll)?.map(|(start, _)| start);
    let before = last_seq_in_file(&file, at.unwrap_or(size)).map_err(JournalErr::Io)?;
    Ok((at, before))
}

fn matches_run_note(line: &[u8], started: f64) -> bool {
    if memmem::find(line, wire::NOTE_TYPE_RUN_MARKER).is_none() {
        return false;
    }
    serde_json::from_slice::<Json>(line).is_ok_and(|record| {
        wire::is_note_type(&record, "run")
            && record.get("t").and_then(Json::as_f64).is_some_and(|t| (t - started).abs() <= 60.0)
    })
}

/// Byte offset in `path` between `start` and `end` of the last `run` note whose
/// timestamp `t` lies within 60 seconds of `started`, or `None`.
///
/// # Errors
///
/// Returns `JournalErr::Io` if `path` cannot be opened or read, or
/// `JournalErr::Quit` if `poll` cancels the scan.
pub fn run_note_at<E>(
    path: &Path,
    start: u64,
    end: u64,
    started: f64,
    mut poll: impl FnMut() -> Result<(), E>,
) -> Result<Option<u64>, JournalErr<E>> {
    let (file, size) = open_file(path).map_err(JournalErr::Io)?;
    let hi = end.min(size);
    if start >= hi {
        return Ok(None);
    }
    let mut owned = Vec::new();
    scan_lines_backward(&file, (start, hi), &mut poll, |line_start, line_end, _, slice| {
        let len = line_end.saturating_sub(line_start);
        if len == 0 || len > Transcript::LARGE {
            return Ok(ControlFlow::Continue(()));
        }
        let bytes = if let Some(bytes) = slice {
            bytes
        } else {
            owned.resize(usize::try_from(len).unwrap_or(0), 0);
            read_exact_slice(&file, line_start, &mut owned)?;
            owned.as_slice()
        };
        if matches_run_note(bytes, started) {
            Ok(ControlFlow::Break(line_start))
        } else {
            Ok(ControlFlow::Continue(()))
        }
    })
}

fn agy_cut_candidate(line: &[u8]) -> bool {
    !line.is_empty()
        && (memmem::find(line, wire::ACP_PROMPT_MARKER).is_some()
            || memmem::find(line, wire::EXIT_KEY_MARKER).is_some()
            || memmem::find(line, wire::RENEW_MARKER).is_some())
}

fn agy_cut_in_slice(buf: &[u8], reached_start: bool) -> bool {
    let mut answers: HashSet<String> = HashSet::new();
    let mut hi = buf.len();
    while hi > 0 {
        let line_start = memchr::memrchr(b'\n', &buf[..hi]).map_or(0, |nl| nl + 1);
        let line = &buf[line_start..hi];
        if agy_cut_candidate(line)
            && let Ok(record) = serde_json::from_slice::<Json>(line)
            && record.is_object()
        {
            if record.get("exit").is_some() || wire::is_note_type(&record, "renew") {
                return true;
            }
            if let Some(inp) = record.get("in").filter(|v| v.is_object())
                && wire::is_acp_prompt_request(inp)
            {
                return inp.get("id").and_then(Json::as_str).is_some_and(|id| answers.contains(id));
            }
            if let Some(out) = record.get("out").filter(|v| v.is_object())
                && let Some(id) = wire::acp_prompt_reply_id(out)
            {
                answers.insert(id.to_owned());
            }
        }
        hi = line_start.saturating_sub(1);
    }
    reached_start || !answers.is_empty()
}

/// Whether `journal.jsonl` at `path` can be replayed cleanly from byte `at`
/// without splitting an active ACP `session/prompt` steer, scanning at most
/// 64 KiB before `at`.
///
/// # Errors
///
/// Returns `JournalErr::Io` if `path` cannot be opened or read, or
/// `JournalErr::Quit` if `poll` cancels the scan.
pub fn agy_cut_p<E>(
    path: &Path,
    at: u64,
    mut poll: impl FnMut() -> Result<(), E>,
) -> Result<bool, JournalErr<E>> {
    let (file, size) = open_file(path).map_err(JournalErr::Io)?;
    let start = at.saturating_sub(CHUNK as u64);
    let hi = at.min(size);
    if start >= hi {
        return Ok(start == 0);
    }
    poll().map_err(JournalErr::Quit)?;
    let len = usize::try_from(hi - start).unwrap_or(0);
    let mut buf = vec![0u8; len];
    read_exact_slice(&file, start, &mut buf).map_err(JournalErr::Io)?;
    Ok(agy_cut_in_slice(&buf, start == 0))
}
