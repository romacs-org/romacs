//! A session's `journal.jsonl`, as its supervisor writes it: one record a
//! line, the harness's own line under `out`.

use std::collections::{HashSet, VecDeque};
use std::fs::File;
use std::hash::BuildHasher;
use std::io::{self, BufRead, BufReader, Read};
use std::path::Path;

use memchr::memmem;
use romacs_json::scanner::{EventKind, Scanner};
use serde::Deserialize;

use crate::wire;
use super::{Stop, Transcript};

mod scan;
#[cfg(test)]
mod tests;

pub use scan::{
    AfterSeq, JournalErr, after_seq, agy_cut_p, first_seq, last_seq, line_at, notes, past_seq,
    run_note_at,
};

pub(super) const CHUNK: usize = 1 << 16;

fn open(path: &Path) -> io::Result<BufReader<File>> {
    // HOST(File::open, block): one buffered pass over a session's journal
    Ok(BufReader::with_capacity(CHUNK, File::open(path)?))
}

enum TurnRecord {
    Prompt(String),
    Reply(String),
    Boundary,
    End,
}

fn turn_record(line: &[u8]) -> Option<TurnRecord> {
    if let Some(out) = line.strip_prefix(wire::OUT_PREFIX) {
        if memmem::find(out, wire::ACP_PROMPT_ID_MARKER).is_some()
            && let Some(wire::AcpPrompt { id, method: None }) = wire::parse_acp_prompt_bytes(out)
        {
            return Some(TurnRecord::Reply(id));
        }
        let ends = wire::TURN_END_MARKERS.iter().any(|end| memmem::find(out, end).is_some())
            || (memmem::find(out, wire::TURN_START_ID_MARKER).is_some()
                && serde_json::from_slice::<serde_json::Value>(line)
                    .is_ok_and(|record| wire::is_turn_start_error_object(&record["out"])));
        return (ends && !wire::is_codex_subagent_turn_line(line)).then_some(TurnRecord::End);
    }
    if let Some(input) = line.strip_prefix(wire::IN_PREFIX) {
        memmem::find(input, wire::ACP_PROMPT_METHOD_MARKER)?;
        let rpc = wire::parse_acp_prompt_bytes(input)?;
        return (rpc.method.as_deref() == Some("session/prompt")).then_some(TurnRecord::Prompt(rpc.id));
    }
    if line.starts_with(wire::EXIT_PREFIX) || wire::is_run_or_renew_note_line(line) {
        return Some(TurnRecord::Boundary);
    }
    None
}

#[derive(Default)]
struct Prompts {
    active: Option<String>,
    replaced: VecDeque<String>,
}

impl Prompts {
    /// A trimmed journal can lack the request. Only suppress a reply whose
    /// replacement we saw, even when the replacing prompt has already ended.
    fn ends_turn(&mut self, record: TurnRecord) -> bool {
        match record {
            TurnRecord::Prompt(id) => {
                if let Some(old) = self.active.replace(id)
                    && self.active.as_ref() != Some(&old)
                {
                    self.replaced.retain(|s| s != &old);
                    self.replaced.push_front(old);
                    self.replaced.truncate(16);
                }
                false
            }
            TurnRecord::Reply(id) => {
                if let Some(index) = self.replaced.iter().position(|s| s == &id) {
                    self.replaced.remove(index);
                    return false;
                }
                if self.active.as_ref() == Some(&id) {
                    self.active = None;
                }
                true
            }
            TurnRecord::Boundary => {
                *self = Self::default();
                false
            }
            TurnRecord::End => true,
        }
    }
}

/// The seq of `line`, a record of a harness's line: the host writes it after
/// the line, whose own keys it so never is.
fn seq(line: &[u8]) -> Option<u64> {
    const KEY: &[u8] = b",\"seq\":";
    let digits = &line[memmem::rfind(line, KEY)? + KEY.len()..];
    let end = digits.iter().position(|byte| !byte.is_ascii_digit())?;
    std::str::from_utf8(&digits[..end]).ok()?.parse().ok()
}

/// The turns the journal at `path` saw end up to its record of seq `upto`,
/// scanning bytes before decoding any candidate fields. Seqs rise through
/// a journal, so the first candidate past `upto` ends the count.
/// A line with no seq is no record, which no session folds, and a last line
/// with no newline is still being written: neither is counted.
///
/// # Errors
///
/// Any I/O error opening or reading `path`, or `Interrupted` once `stop` holds.
pub fn count_turns(path: &Path, upto: u64, stop: Stop<'_>) -> io::Result<u64> {
    let mut reader = open(path)?;
    let mut line = Vec::new();
    let mut prompts = Prompts::default();
    let mut turns = 0u64;
    loop {
        if stop() {
            return Err(io::ErrorKind::Interrupted.into());
        }
        if reader.by_ref().take(CHUNK as u64).read_until(b'\n', &mut line)? == 0 {
            return Ok(turns);
        }
        if line.last() != Some(&b'\n') {
            continue;
        }
        if let Some(record) = turn_record(&line)
            && let Some(seq) = seq(&line)
        {
            if seq > upto {
                return Ok(turns);
            }
            turns += u64::from(prompts.ends_turn(record));
        }
        line.clear();
    }
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Input {
    romacs_queued: Option<String>,
    romacs_joined: Vec<String>,
}

/// The supervisor writes one payload per record. These two kinds are
/// recognizable even when the record is too big to decode.
fn output_or_note(line: &[u8]) -> bool {
    line.starts_with(wire::OUT_PREFIX) || line.starts_with(wire::NOTE_PREFIX)
}

/// Consume one member's value, including any nested containers.
fn member_value<'a>(scan: &mut Scanner, line: &'a [u8]) -> Option<&'a [u8]> {
    let first = scan.next(line).ok()??;
    let mut kind = first.kind;
    let mut depth = 0;
    loop {
        match kind {
            EventKind::ObjectStart | EventKind::ArrayStart => depth += 1,
            EventKind::ObjectEnd | EventKind::ArrayEnd => depth -= 1,
            _ => {}
        }
        if depth == 0 {
            return Some(&line[first.start..scan.position()]);
        }
        kind = scan.next(line).ok()??.kind;
    }
}

/// Validate the whole record, decoding only the direct fields of an input
/// object. The supervisor may also journal plain text under `"in"`.
fn input(line: &[u8]) -> Option<Input> {
    let mut scan = Scanner::new(128);
    if output_or_note(line) {
        scan.finish(line).ok()?;
        return Some(Input::default());
    }
    if scan.next(line).ok()??.kind != EventKind::ObjectStart {
        return None;
    }
    let mut input = None;
    while let Some(event) = scan.next(line).ok()? {
        let EventKind::Key(flags) = event.kind else { break };
        let key = &line[event.start..event.end];
        let value = member_value(&mut scan, line)?;
        if key == br#""in""# || (flags.escaped && serde_json::from_slice::<String>(key).ok()? == "in") {
            if input.is_some() {
                return None;
            }
            input = Some(match value.first()? {
                b'{' => serde_json::from_slice(value).ok()?,
                b'"' => Input::default(),
                _ => return None,
            });
        }
    }
    scan.finish(line).ok()?;
    Some(input.unwrap_or_default())
}

/// A failure to read or frame a record leaves only the positives certain.
/// A quit, unlike a failed read, propagates to the caller.
///
/// # Errors
///
/// Returns whatever `poll` returned, which ended the read.
pub fn inputs<E, S: BuildHasher>(
    path: &Path,
    ids: HashSet<String, S>,
    poll: impl FnMut() -> Result<(), E>,
) -> Result<(bool, Vec<String>), E> {
    if ids.is_empty() {
        return Ok((true, Vec::new()));
    }
    let Ok(reader) = open(path) else {
        return Ok((false, Vec::new()));
    };
    scan_inputs(reader, ids, poll)
}

fn scan_inputs<E, S: BuildHasher>(
    mut reader: impl BufRead,
    mut pending: HashSet<String, S>,
    mut poll: impl FnMut() -> Result<(), E>,
) -> Result<(bool, Vec<String>), E> {
    let mut matched = Vec::new();
    let mut complete = true;
    let mut line = Vec::new();
    let mut large = false;
    while !pending.is_empty() {
        poll()?;
        match reader.by_ref().take(CHUNK as u64).read_until(b'\n', &mut line) {
            Err(_) => return Ok((false, matched)),
            Ok(0) => return Ok((complete && line.is_empty(), matched)),
            Ok(_) => {}
        }
        let ended = line.last() == Some(&b'\n');
        if !large && line.len() as u64 > Transcript::LARGE + u64::from(ended) {
            complete &= output_or_note(&line);
            large = true;
        }
        if !ended {
            // Keep the closing brace even if the newline is in the next chunk.
            if large {
                line.drain(..line.len() - 1);
            }
            continue;
        }
        if large {
            complete &= line.ends_with(b"}\n");
        } else if let Some(record) = input(&line) {
            let ids = record.romacs_queued.into_iter().chain(record.romacs_joined);
            matched.extend(ids.filter_map(|id| pending.take(&id)));
        } else {
            complete = false;
        }
        line.clear();
        large = false;
    }
    Ok((true, matched))
}
