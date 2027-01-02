use std::collections::HashSet;
use std::fmt::Write as _;
use std::io::Read;

use super::scan::{line_seq_leading, line_seq_trailing};
use super::{
    AfterSeq, CHUNK, JournalErr, Transcript, after_seq, agy_cut_p, count_turns, first_seq, inputs,
    last_seq, line_at, notes, open, past_seq, run_note_at, scan_inputs,
};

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
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("journal.jsonl");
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

#[test]
fn line_seq_parsers_handle_sorted_and_leading_records() {
    assert_eq!(line_seq_trailing(br#"{"out":{"seq":99},"seq":12,"t":1794600000.25}"#), Some(12));
    assert_eq!(line_seq_trailing(br#"{"out":{},"seq":0,"t":1.5e-3}"#), Some(0));
    assert_eq!(line_seq_trailing(br#"{"seq":5,"out":{"text":"\"seq\":99,\"t\":1.0}"}}"#), None);
    assert_eq!(line_seq_leading(br#"{"seq":8,"note":{"type":"run"}}"#), Some(8));
    assert_eq!(line_seq_leading(br#"{"seq":,"note":{}}"#), None);
    assert_eq!(line_seq_leading(br#"{"seq":8}"#), None);
}

#[test]
fn notes_filters_by_type_byte_bounds_and_skips_oversized_lines() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("journal.jsonl");
    let first = "{\"seq\":1,\"note\":{\"type\":\"cwd\",\"cwd\":\"/tmp/α β\"}}\n";
    let giant = format!(
        "{{\"out\":{{\"type\":\"cwd\",\"text\":\"{}\"}},\"seq\":2,\"t\":1.0}}\n",
        "x".repeat(usize::try_from(Transcript::LARGE).unwrap() + 64)
    );
    let rest = concat!(
        "{\"seq\":3,\"note\":{\"TYPE\":\"cwd\",\"type\":\"run\"}}\n",
        "{\"seq\":4,\"note\":{\"type\":\"cwd\"\n",
    );
    let last = "{\"seq\":5,\"note\":{\"type\":\"cwd\",\"cwd\":\"/tmp/γ\"}}\n";
    let content = format!("{first}{giant}{rest}{last}");
    std::fs::write(&path, &content).unwrap();

    let poll = || Ok::<_, ()>(());
    let parse_cwd = |items: Vec<String>| -> Vec<String> {
        items
            .into_iter()
            .map(|s| serde_json::from_str::<serde_json::Value>(&s).unwrap()["cwd"].as_str().unwrap().to_owned())
            .collect()
    };
    assert_eq!(parse_cwd(notes(&path, "cwd", 0, None, poll).unwrap()), ["/tmp/α β", "/tmp/γ"]);
    assert_eq!(parse_cwd(notes(&path, "cwd", 0, Some(first.len() as u64), poll).unwrap()), ["/tmp/α β"]);
    assert_eq!(parse_cwd(notes(&path, "cwd", first.len() as u64, None, poll).unwrap()), ["/tmp/γ"]);
    assert!(notes(&dir.path().join("missing.jsonl"), "cwd", 0, None, poll).unwrap().is_empty());

    let mut polls = 0;
    assert!(matches!(
        notes(&path, "cwd", 0, None, || {
            polls += 1;
            if polls == 3 { Err("quit") } else { Ok(()) }
        }),
        Err(JournalErr::Quit("quit"))
    ));
    assert!(matches!(
        notes(dir.path(), "cwd", 0, None, poll),
        Err(JournalErr::Io(err)) if err.raw_os_error() == Some(rustix::io::Errno::ISDIR.raw_os_error())
    ));
    assert_eq!(
        last_seq(dir.path(), None).unwrap_err().raw_os_error(),
        Some(rustix::io::Errno::ISDIR.raw_os_error())
    );
    assert!(matches!(
        after_seq(dir.path(), 1, None, false, poll),
        Err(JournalErr::Io(err)) if err.raw_os_error() == Some(rustix::io::Errno::ISDIR.raw_os_error())
    ));
}

#[test]
fn first_seq_and_last_seq_handle_boundaries_and_missing_files() {
    let dir = tempfile::tempdir().unwrap();
    let missing = dir.path().join("missing.jsonl");
    assert_eq!(first_seq(&missing).unwrap_err().kind(), std::io::ErrorKind::NotFound);
    assert_eq!(last_seq(&missing, None).unwrap(), None);

    let path = dir.path().join("journal.jsonl");
    let l1 = "{\"seq\":1,\"note\":{\"type\":\"run\"}}\n";
    let l2 = format!("{{\"out\":\"{}\",\"seq\":2,\"t\":2.5}}\n", "a".repeat(CHUNK + 100));
    let l3 = "{\"seq\":3,\"t\":3.0,\"exit\":0}\n";
    std::fs::write(&path, format!("{l1}{l2}{l3}")).unwrap();

    assert_eq!(first_seq(&path).unwrap(), Some(1));
    assert_eq!(last_seq(&path, None).unwrap(), Some(3));
    assert_eq!(last_seq(&path, Some(0)).unwrap(), None);
    assert_eq!(last_seq(&path, Some(l1.len() as u64)).unwrap(), Some(1));
    assert_eq!(last_seq(&path, Some((l1.len() + l2.len()) as u64)).unwrap(), Some(2));

    let torn = dir.path().join("torn.jsonl");
    std::fs::write(&torn, "{\"seq\":9}").unwrap();
    assert_eq!(first_seq(&torn).unwrap(), None);
}

#[test]
fn after_seq_finds_offsets_respects_limit_and_handles_large_lines() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("journal.jsonl");
    let l1 = "{\"seq\":1,\"note\":{\"type\":\"run\"}}\n";
    let l2 = format!("{{\"out\":\"{}\",\"seq\":2,\"t\":1.0}}\n", "z".repeat(CHUNK * 2 + 17));
    let l3 = "{\"out\":{\"type\":\"result\"},\"seq\":3,\"t\":2.0}\n";
    let full = format!("{l1}{l2}{l3}");
    std::fs::write(&path, &full).unwrap();

    let o2 = l1.len() as u64;
    let o3 = o2 + l2.len() as u64;
    let end = full.len() as u64;
    let poll = || Ok::<_, ()>(());

    assert_eq!(after_seq(&path, 1, None, false, poll).unwrap(), AfterSeq::Offset(o2));
    assert_eq!(after_seq(&path, 1, None, true, poll).unwrap(), AfterSeq::Offset(0));
    assert_eq!(after_seq(&path, 2, None, false, poll).unwrap(), AfterSeq::Offset(o3));
    assert_eq!(after_seq(&path, 2, None, true, poll).unwrap(), AfterSeq::Offset(o2));
    assert_eq!(after_seq(&path, 3, None, false, poll).unwrap(), AfterSeq::Offset(end));
    assert_eq!(after_seq(&path, 3, None, true, poll).unwrap(), AfterSeq::Offset(o3));
    assert_eq!(after_seq(&path, 99, None, false, poll).unwrap(), AfterSeq::NotFound);
    assert_eq!(after_seq(&path, 1, Some(1024), false, poll).unwrap(), AfterSeq::Beyond);
    assert_eq!(after_seq(&path, 3, Some(1024), false, poll).unwrap(), AfterSeq::Offset(end));
    assert_eq!(after_seq(&dir.path().join("none"), 1, None, false, poll).unwrap(), AfterSeq::NotFound);
}

#[test]
fn line_at_and_past_seq_binary_search_across_large_records() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("journal.jsonl");
    let mut offsets = Vec::new();
    let mut buf = String::new();
    for seq in [1u64, 2, 3, 7, 8, 9, 12] {
        offsets.push((seq, buf.len() as u64));
        if seq == 8 {
            writeln!(buf, "{{\"seq\":{seq},\"note\":{{\"type\":\"run\"}}}}").unwrap();
        } else {
            let len = if seq == 3 || seq == 9 { CHUNK + 5000 } else { 10 };
            writeln!(buf, "{{\"out\":\"{}\",\"seq\":{seq},\"t\":1.0}}", "x".repeat(len)).unwrap();
        }
    }
    std::fs::write(&path, &buf).unwrap();

    let poll = || Ok::<_, ()>(());
    for &(seq, off) in &offsets {
        assert_eq!(line_at(&path, off, None, poll).unwrap(), Some((off, Some(seq))));
    }
    assert_eq!(line_at(&path, buf.len() as u64, None, poll).unwrap(), None);

    for target in [1u64, 2, 4, 7, 8, 10, 12, 13] {
        let expected_at = offsets.iter().find(|&&(s, _)| s >= target).map(|&(_, off)| off);
        let expected_before = offsets.iter().rev().find(|&&(s, _)| s < target).map(|&(s, _)| s);
        assert_eq!(past_seq(&path, target, poll).unwrap(), (expected_at, expected_before), "target={target}");
    }
}

#[test]
fn run_note_at_matches_within_window_and_respects_start_boundary() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("journal.jsonl");
    let l1 = "{\"note\":{\"type\":\"run\"},\"seq\":1,\"t\":1000.0}\n";
    let l2 = format!("{{\"out\":\"{}\",\"seq\":2,\"t\":1010.0}}\n", "a".repeat(CHUNK + 32));
    let l3 = "{\"note\":{\"type\":\"run\"},\"seq\":3,\"t\":1500.0}\n";
    let l4 = "{\"note\":{\"type\":\"run\"},\"seq\":4,\"t\":2000.0}\n";
    let full = format!("{l1}{l2}{l3}{l4}");
    std::fs::write(&path, &full).unwrap();

    let o3 = (l1.len() + l2.len()) as u64;
    let o4 = o3 + l3.len() as u64;
    let size = full.len() as u64;
    let poll = || Ok::<_, ()>(());

    assert_eq!(run_note_at(&path, 0, size, 2030.0, poll).unwrap(), Some(o4));
    assert_eq!(run_note_at(&path, 0, size, 1520.0, poll).unwrap(), Some(o3));
    assert_eq!(run_note_at(&path, 0, size, 1059.5, poll).unwrap(), Some(0));
    assert_eq!(run_note_at(&path, 0, size, 1061.0, poll).unwrap(), None);
    // Starting mid-line skips the partial first record.
    assert_eq!(run_note_at(&path, 5, o3, 1000.0, poll).unwrap(), None);
    // Starting exactly on a record boundary finds it.
    assert_eq!(run_note_at(&path, o3, size, 1500.0, poll).unwrap(), Some(o3));
}

#[test]
fn agy_cut_p_tracks_steers_exits_renews_and_window_boundary() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("journal.jsonl");
    let poll = || Ok::<_, ()>(());

    // Active steer: prompt 2 unanswered even though prompt 1 was cancelled.
    let active = concat!(
        "{\"in\":{\"id\":\"session/prompt:1\",\"method\":\"session/prompt\"},\"seq\":1}\n",
        "{\"in\":{\"id\":\"session/prompt:2\",\"method\":\"session/prompt\"},\"seq\":2}\n",
        "{\"out\":{\"id\":\"session/prompt:1\",\"result\":{\"stopReason\":\"cancelled\"}},\"seq\":3}\n",
    );
    std::fs::write(&path, active).unwrap();
    assert!(!agy_cut_p(&path, active.len() as u64, poll).unwrap());
    assert!(agy_cut_p(&path, 0, poll).unwrap());

    // Answering prompt 2 makes it a valid cut.
    let closed = format!(
        "{active}{{\"out\":{{\"id\":\"session/prompt:2\",\"result\":{{\"stopReason\":\"end_turn\"}}}},\"seq\":4}}\n"
    );
    std::fs::write(&path, &closed).unwrap();
    assert!(agy_cut_p(&path, closed.len() as u64, poll).unwrap());

    // Exit or renew closes any open steer.
    for boundary in ["{\"exit\":0,\"seq\":4}\n", "{\"note\":{\"type\":\"renew\"},\"seq\":4}\n"] {
        let with_boundary = format!("{active}{boundary}");
        std::fs::write(&path, &with_boundary).unwrap();
        assert!(agy_cut_p(&path, with_boundary.len() as u64, poll).unwrap());
    }

    // Beyond 64 KiB of deltas without any reply/exit/renew: not a safe cut.
    let padded = format!(
        "{active}{{\"out\":\"{}\",\"seq\":4,\"t\":1.0}}\n",
        "x".repeat(CHUNK + 128)
    );
    std::fs::write(&path, &padded).unwrap();
    assert!(!agy_cut_p(&path, padded.len() as u64, poll).unwrap());

    assert!(matches!(
        agy_cut_p(&dir.path().join("missing"), 10, poll),
        Err(JournalErr::Io(err)) if err.kind() == std::io::ErrorKind::NotFound
    ));
}
