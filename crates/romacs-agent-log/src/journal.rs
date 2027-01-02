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

use super::Transcript;
use super::Stop;

const CHUNK: usize = 1 << 16;

fn open(path: &Path) -> io::Result<BufReader<File>> {
    // HOST(File::open, block): one buffered pass over a session's journal
    Ok(BufReader::with_capacity(CHUNK, File::open(path)?))
}

/// Codex and Claude turn ends from `host_ring/classify.rs`. ACP prompt
/// replies also need the steering state from `host_ring.rs`. Quotes inside
/// JSON strings are escaped, so these markers cannot match message text.
const TURN_ENDS: [&[u8]; 4] = [
    b"\"method\":\"turn/completed\"",
    b"\"type\":\"result\"",
    b"\"type\":\"turn.completed\"",
    b"\"type\":\"turn.failed\"",
];

/// Whether LINE is of a turn of a Codex subagent's, which ends on the
/// session's connection too: its record names the turn it began under.
fn of_subagent(line: &[u8]) -> bool {
    memmem::find(line, b"\"rootTurnId\":").is_some()
        && serde_json::from_slice::<serde_json::Value>(line).is_ok_and(|record| {
            let turn = |field| record.pointer("/out/params/turn")?.get(field)?.as_str();
            turn("rootTurnId").is_some_and(|root| turn("id") != Some(root))
        })
}

enum TurnRecord {
    Prompt(String),
    Reply(String),
    Boundary,
    End,
}

#[derive(Deserialize)]
struct Prompt {
    id: String,
    method: Option<String>,
}

/// Inspect only direct fields of a candidate payload, skipping prompt bodies.
fn prompt(payload: &[u8]) -> Option<Prompt> {
    let rpc = Prompt::deserialize(&mut serde_json::Deserializer::from_slice(payload)).ok()?;
    rpc.id.starts_with("session/prompt:").then_some(rpc)
}

fn turn_record(line: &[u8]) -> Option<TurnRecord> {
    if let Some(out) = line.strip_prefix(br#"{"out":"#) {
        if memmem::find(out, br#""id":"session/prompt:"#).is_some()
            && let Some(Prompt { id, method: None }) = prompt(out)
        {
            return Some(TurnRecord::Reply(id));
        }
        let ends = TURN_ENDS.iter().any(|end| memmem::find(out, end).is_some())
            || (memmem::find(out, br#""id":"turn/start:"#).is_some()
                && serde_json::from_slice::<serde_json::Value>(line).is_ok_and(|record| {
                    let out = &record["out"];
                    out["id"].as_str().is_some_and(|id| id.starts_with("turn/start:")) && out["error"].is_object()
                }));
        return (ends && !of_subagent(line)).then_some(TurnRecord::End);
    }
    if let Some(input) = line.strip_prefix(br#"{"in":"#) {
        memmem::find(input, br#""method":"session/prompt""#)?;
        let rpc = prompt(input)?;
        return (rpc.method.as_deref() == Some("session/prompt")).then_some(TurnRecord::Prompt(rpc.id));
    }
    if line.starts_with(br#"{"exit":"#) { return Some(TurnRecord::Boundary); }
    if line.starts_with(br#"{"note":"#)
        && (memmem::find(line, br#""type":"run""#).is_some() || memmem::find(line, br#""type":"renew""#).is_some())
        && serde_json::from_slice::<serde_json::Value>(line)
            .is_ok_and(|record| matches!(record["note"]["type"].as_str(), Some("run" | "renew")))
    {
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
                if self.active.as_ref() == Some(&id) { self.active = None; }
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

/// The seq of LINE, a record of a harness's line: the host writes it after
/// the line, whose own keys it so never is.
fn seq(line: &[u8]) -> Option<u64> {
    const KEY: &[u8] = b",\"seq\":";
    let digits = &line[memmem::rfind(line, KEY)? + KEY.len()..];
    let end = digits.iter().position(|byte| !byte.is_ascii_digit())?;
    std::str::from_utf8(&digits[..end]).ok()?.parse().ok()
}

/// The turns the journal at PATH saw end up to its record of seq UPTO,
/// scanning bytes before decoding any candidate fields. Seqs rise through
/// a journal, so the first candidate past UPTO ends the count.
/// A line with no seq is no record, which no session folds, and a last line
/// with no newline is still being written: neither is counted.
///
/// # Errors
///
/// Any I/O error opening or reading `path`, or `Interrupted` once STOP holds.
pub fn count_turns(path: &Path, upto: u64, stop: Stop<'_>) -> io::Result<u64> {
    let mut reader = open(path)?;
    let mut line = Vec::new();
    let mut prompts = Prompts::default();
    let mut turns = 0u64;
    loop {
        if stop() { return Err(io::ErrorKind::Interrupted.into()); }
        if reader.by_ref().take(CHUNK as u64).read_until(b'\n', &mut line)? == 0 { return Ok(turns); }
        if line.last() != Some(&b'\n') { continue; }
        if let Some(record) = turn_record(&line) && let Some(seq) = seq(&line) {
            if seq > upto { return Ok(turns); }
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
    line.starts_with(br#"{"out":"#) || line.starts_with(br#"{"note":"#)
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
        if depth == 0 { return Some(&line[first.start..scan.position()]); }
        kind = scan.next(line).ok()??.kind;
    }
}

/// Validate the whole record, decoding only the direct fields of an input
/// object. The supervisor may also journal plain text under "in".
fn input(line: &[u8]) -> Option<Input> {
    let mut scan = Scanner::new(128);
    if output_or_note(line) {
        scan.finish(line).ok()?;
        return Some(Input::default());
    }
    if scan.next(line).ok()??.kind != EventKind::ObjectStart { return None; }
    let mut input = None;
    while let Some(event) = scan.next(line).ok()? {
        let EventKind::Key(flags) = event.kind else { break };
        let key = &line[event.start..event.end];
        let value = member_value(&mut scan, line)?;
        if key == br#""in""# || (flags.escaped && serde_json::from_slice::<String>(key).ok()? == "in") {
            if input.is_some() { return None; }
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
/// What POLL returned, which ended the read.
pub fn inputs<E, S: BuildHasher>(
    path: &Path, ids: HashSet<String, S>, poll: impl FnMut() -> Result<(), E>,
) -> Result<(bool, Vec<String>), E> {
    if ids.is_empty() { return Ok((true, Vec::new())); }
    let Ok(reader) = open(path) else { return Ok((false, Vec::new())); };
    scan_inputs(reader, ids, poll)
}

fn scan_inputs<E, S: BuildHasher>(
    mut reader: impl BufRead, mut pending: HashSet<String, S>, mut poll: impl FnMut() -> Result<(), E>,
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
            if large { line.drain(..line.len() - 1); }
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

#[cfg(test)]
mod tests {
    use std::fmt::Write as _;

    use super::{CHUNK, HashSet, Read, Transcript, count_turns, inputs, open, scan_inputs};

    fn wanted(ids: &[&str]) -> HashSet<String> {
        ids.iter().map(|id| (*id).to_owned()).collect()
    }

    fn lookup(bytes: &[u8], ids: &[&str]) -> (bool, Vec<String>) {
        scan_inputs(bytes, wanted(ids), || Ok::<_, ()>(())).unwrap()
    }

    #[test]
    fn finds_only_direct_queue_metadata_once() {
        let journal = br#"{"out":{"romacsQueued":"out","in":{"romacsJoined":["nested"]}},"seq":1,"t":1.0}
{"note":{"romacsJoined":["note"]},"seq":2}
{"in":{"params":{"romacsQueued":"params"},"text":"\"romacsQueued\":\"text\""},"seq":3}
{"in":"plain text","seq":4}
{"seq":5, "in":{"romacsJoined":["a","a","b]c","unwanted"],"romacsQueued":"limit-continue-10"}}
{"in":{"romacsQueued":"a"},"seq":6}
{"\u0069n":{"romacs\u0051ueued":"\u03bb\""},"seq":7}
{"seq":8,"out":[{"in":{"romacsQueued":"nested"}}]}
"#;
        let ids = ["out", "nested", "note", "params", "text", "limit-continue-10", "a", "a", "b]c", "λ\""];
        let (complete, matched) = lookup(journal, &ids);
        assert!(complete);
        assert_eq!(matched, ["limit-continue-10", "a", "b]c", "λ\""]);
    }

    #[test]
    fn damage_withholds_absence_but_keeps_whole_inputs_on_either_side() {
        let journal = br#"{"in":{"romacsQueued":"first"}}
{"in":{"romacsQueued":"partial"},
{"in":{"romacsQueued":"garbage"}} trailing
{"in":["array"]}
{"in":{"romacsJoined":["second"]}}
"#;
        let (complete, matched) = lookup(journal, &["first", "partial", "garbage", "array", "second"]);
        assert!(!complete);
        assert_eq!(matched, ["first", "second"]);
        assert!(lookup(journal, &["first", "second"]).0);
        let torn = br#"{"in":{"romacsQueued":"torn"}}"#;
        assert_eq!(lookup(torn, &["torn"]), (false, Vec::new()));
        assert!(!lookup(b"{\"out\":}\n", &["missing"]).0);
        assert!(lookup(b"", &["missing"]).0);
    }

    #[test]
    fn failed_open_and_failed_read_leave_unmatched_ids_uncertain() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("journal.jsonl");
        let poll = || Ok::<_, ()>(());
        assert_eq!(inputs(&path, wanted(&["a"]), poll).unwrap(), (false, Vec::new()));
        assert_eq!(inputs(&path, HashSet::new(), poll).unwrap(), (true, Vec::new()));
        let record = b"{\"in\":{\"romacsQueued\":\"a\"}}\n";
        let reader = record.as_slice().chain(open(dir.path()).unwrap());
        let (complete, matched) = scan_inputs(reader, wanted(&["a", "b"]), poll).unwrap();
        assert!(!complete);
        assert_eq!(matched, ["a"]);
    }

    #[test]
    fn all_matches_stop_before_reading_the_next_record() {
        let mut bytes = b"{\"in\":{\"romacsQueued\":\"a\"}}\nnext".as_slice();
        let (complete, matched) = scan_inputs(&mut bytes, wanted(&["a"]), || Ok::<_, ()>(())).unwrap();
        assert!(complete);
        assert_eq!(matched, ["a"]);
        assert_eq!(bytes, b"next");
    }

    #[test]
    fn frames_long_output_and_keeps_scanning_past_oversized_inputs() {
        let body = "x".repeat(usize::try_from(Transcript::LARGE).unwrap());
        let tail = "{\"in\":{\"romacsQueued\":\"later\"}}\n";
        let mut exact = br#"{"in":{"romacsQueued":"exact","text":""#.to_vec();
        exact.resize(body.len() - 3, b'x');
        exact.extend_from_slice(b"\"}}\n");
        assert_eq!(lookup(&exact, &["exact"]), (true, vec!["exact".into()]));
        for kind in ["out", "note", "in"] {
            let line = format!("{{\"{kind}\":{{\"romacsQueued\":\"large\",\"text\":\"{body}\"}},\"seq\":7,\"t\":1.0}}\n");
            let (complete, matched) = lookup((line + tail).as_bytes(), &["large", "later"]);
            assert_eq!(complete, kind != "in");
            assert_eq!(matched, ["later"]);
        }
    }

    #[test]
    fn quit_during_a_single_long_record_stops_the_scan() {
        let bytes = vec![b'x'; CHUNK * 4];
        let mut reader = bytes.as_slice();
        let mut polls = 0;
        let result = scan_inputs(&mut reader, wanted(&["a"]), || {
            polls += 1;
            if polls == 3 { Err("quit") } else { Ok(()) }
        });
        assert_eq!(result, Err("quit"));
        assert_eq!(reader.len(), CHUNK * 2);
    }

    #[test]
    fn counts_each_harness_turn_end_once() {
        let dir = std::env::temp_dir().join(format!("romacs-journal-turns-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("journal.jsonl");
        let lines = [
            r#"{"in":{"id":"session/prompt:3","method":"session/prompt"},"seq":1}"#,
            r#"{"out":{"method":"session/update","params":{"text":"\"id\":\"session/prompt:9\" \"type\":\"result\""}},"seq":2}"#,
            r#"{"out":{"id":"session/prompt:3","result":{"stopReason":"end_turn"}},"seq":3}"#,
            r#"{"out":{"id":"session/prompt:5","result":{"stopReason":"cancelled"}},"seq":4}"#,
            r#"{"out":{"id":"session/prompt:7","error":{"code":-1}},"seq":5}"#,
            r#"{"out":{"method":"turn/completed","params":{}},"seq":6}"#,
            r#"{"out":{"method":"turn/completed","params":{"threadId":"a","turn":{"id":"t1","rootTurnId":"t1"}}},"seq":6}"#,
            r#"{"out":{"method":"turn/completed","params":{"threadId":"b","turn":{"id":"t2","rootTurnId":"t1"}}},"seq":6}"#,
            r#"{"out":{"type":"result","subtype":"success"},"seq":7}"#,
            r#"{"out":{"type":"user","content":[{"type":"tool_result"}]},"seq":8}"#,
            r#"{"out":{"id":"turn/start:9","result":{"turn":{"id":"t","error":null}}},"seq":9}"#,
            r#"{"out":{"id":"turn/start:9","error":{"message":"refused"}},"seq":10}"#,
            r#"{"out":{"type":"turn.completed"},"seq":11}"#,
            r#"{"out":{"type":"turn.failed","seq":99},"seq":12,"t":1794600000.25}"#,
            r#"{"out":{"type":"result"}}"#,
            r#"{"out":{"type":"result"},"seq":13}"#,
        ];
        // The last still being written.
        std::fs::write(&path, lines.join("\n")).unwrap();
        let counted = [0, 3, 6, 11, 12, 13].map(|upto| count_turns(&path, upto, &|| false).unwrap());
        assert_eq!(counted, [0, 1, 5, 8, 9, 9]);
        std::fs::remove_file(&path).unwrap();
        std::fs::remove_dir(&dir).unwrap();
    }

    #[test]
    fn only_a_replaced_prompt_loses_its_reply() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("journal.jsonl");
        let a = r#""in":{"id":"session/prompt:1","method":"session/prompt"}"#;
        let b = r#""in":{"id":"session/prompt:2","method":"session/prompt"}"#;
        let cancel = r#""out":{"id":"session/prompt:1","result":{"stopReason":"cancelled"}}"#;
        let done = r#""out":{"id":"session/prompt:2","result":{"stopReason":"end_turn"}}"#;
        let counts = |records: [&str; 4]| {
            let mut lines = String::new();
            for (record, seq) in records.iter().zip(1..) {
                writeln!(lines, "{{{record},\"seq\":{seq}}}").unwrap();
            }
            std::fs::write(&path, lines).unwrap();
            [2, 3, 4].map(|upto| count_turns(&path, upto, &|| false).unwrap())
        };
        assert_eq!(counts([a, b, cancel, done]), [0, 0, 1]);
        assert_eq!(counts([a, b, done, cancel]), [0, 1, 1]);
        assert_eq!(counts([a, cancel, b, done]), [1, 1, 2]);
        assert_eq!(counts([a, b, cancel, cancel]), [0, 0, 1]);
        // A's request is in a different store or outside the retained history.
        assert_eq!(counts([b, cancel, done, a]), [1, 2, 2]);
        for boundary in [r#""exit":0"#, r#""note":{"type":"run"}"#, r#""note":{"type":"renew"}"#] {
            assert_eq!(counts([a, b, boundary, cancel]), [0, 0, 1]);
            assert_eq!(counts([a, boundary, b, cancel]), [0, 0, 1]);
        }
    }

    #[test]
    fn only_the_last_sixteen_unanswered_steers_are_remembered() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("journal.jsonl");
        let mut lines = String::new();
        for n in 1..=18 {
            writeln!(lines, r#"{{"in":{{"id":"session/prompt:{n}","method":"session/prompt"}},"seq":{n}}}"#).unwrap();
        }
        lines.push_str(concat!(
            "{\"out\":{\"id\":\"session/prompt:1\",\"error\":{}},\"seq\":19}\n",
            "{\"out\":{\"id\":\"session/prompt:2\",\"error\":{}},\"seq\":20}\n",
            "{\"out\":{\"id\":\"session/prompt:18\",\"error\":{}},\"seq\":21}\n"
        ));
        std::fs::write(&path, lines).unwrap();
        assert_eq!([19, 20, 21].map(|upto| count_turns(&path, upto, &|| false).unwrap()), [1, 1, 2]);
    }

    #[test]
    fn a_count_given_up_stops_within_a_long_record() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("journal.jsonl");
        std::fs::write(&path, vec![b'x'; CHUNK * 4]).unwrap();
        let looks = std::sync::atomic::AtomicUsize::new(0);
        let stop = || looks.fetch_add(1, std::sync::atomic::Ordering::Relaxed) == 2;
        let stopped = count_turns(&path, u64::MAX, &stop).unwrap_err();
        assert_eq!(stopped.kind(), std::io::ErrorKind::Interrupted);
        assert_eq!(looks.into_inner(), 3);
    }
}
