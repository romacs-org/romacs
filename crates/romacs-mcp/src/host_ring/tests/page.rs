use super::*;
use crate::host_ring::page::join_deltas;

/// A page of STORE after AFTER up to UPTO: where it begins, and its records.
fn page(store: &mut RingStore, after: u64, upto: u64) -> (u64, Vec<Json>) {
    let query = json!({"ring": true, "after": after, "upto": upto, "page": true});
    let (lines, meta) = store.chat_snapshot_query(SnapshotQuery::from_json(&query));
    let records = lines.iter().map(|line| serde_json::from_str(line).unwrap()).collect();
    (meta["after"].as_u64().unwrap(), records)
}

fn seqs(records: &[Json]) -> Vec<u64> {
    records.iter().map(|record| record["seq"].as_u64().unwrap()).collect()
}

fn stream_event(event: &Json, parent: Option<&str>) -> Json {
    let mut out = json!({"type": "stream_event", "uuid": format!("e{event}"), "event": event});
    out["parent_tool_use_id"] = json!(parent);
    out
}

fn text(index: u64, text: &str) -> Json {
    stream_event(
        &json!({"type": "content_block_delta", "index": index, "delta": {"type": "text_delta", "text": text}}),
        None,
    )
}

fn ring(name: &str, harness: &str) -> (PathBuf, RingStore) {
    let dir = temp_dir(name);
    let log = dir.join("log.jsonl");
    let store = RingStore::open(&dir, Some(log), 0, harness.into(), "run".into()).unwrap();
    (dir, store)
}

#[test]
fn a_page_begins_with_the_message_streamed_and_joins_its_deltas() {
    let (dir, mut store) = ring("page-claude", "claude");
    keep_one(&mut store, 1, "in", &json!({"type": "user", "uuid": "u1"}));
    keep_one(&mut store, 2, "out", &stream_event(&json!({"type": "message_start", "message": {"id": "m1"}}), None));
    for seq in 3..=1002 {
        keep_one(&mut store, seq, "out", &text(0, &format!("w{seq} ")));
    }
    // A subagent's message ends in between: this one goes on.
    keep_one(&mut store, 1003, "out", &stream_event(&json!({"type": "message_stop"}), Some("t1")));
    for seq in 1004..=1010 {
        keep_one(&mut store, seq, "out", &text(1, "x"));
    }
    let (after, records) = page(&mut store, 990, 1010);
    assert_eq!(after, 1);
    assert_eq!(seqs(&records), [2, 1002, 1003, 1010]);
    let whole: String = (3..=1002).map(|seq| format!("w{seq} ")).collect::<Vec<_>>().concat();
    assert_eq!(records[1]["out"]["event"]["delta"]["text"], json!(whole));
    assert_eq!(records[3]["out"]["event"]["delta"]["text"], json!("xxxxxxx"));

    keep_one(&mut store, 1011, "out", &stream_event(&json!({"type": "message_stop"}), None));
    keep_one(&mut store, 1012, "out", &json!({"type": "assistant", "uuid": "a1"}));
    // Past it a page begins where it is asked for, and one of an entry whole
    // is as a delta is.
    assert_eq!(page(&mut store, 1011, 1012).0, 1011);
    assert_eq!(page(&mut store, 1, 2).0, 1);
    let delta = store.chat_snapshot_query(SnapshotQuery::Delta { after: 990, upto: 995 });
    assert_eq!(delta.0.len(), 7);
    assert!(delta.1.get("after").is_none());
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_codex_page_begins_with_the_item_streamed_not_a_running_command() {
    let (dir, mut store) = ring("page-codex", "codex");
    let item = |method: &str, id: &str, kind: &str| {
        json!({"method": method, "params": {"item": {"id": id, "type": kind}}})
    };
    let delta = |method: &str, id: &str| json!({"method": method, "params": {"itemId": id, "delta": "é\n"}});
    keep_one(&mut store, 1, "out", &json!({"method": "turn/started", "params": {"turn": {"id": "t1"}}}));
    keep_one(&mut store, 2, "out", &item("item/started", "c1", "commandExecution"));
    keep_one(&mut store, 3, "out", &item("item/started", "r1", "reasoning"));
    for seq in 4..=50 {
        keep_one(&mut store, seq, "out", &delta("item/reasoning/textDelta", "r1"));
    }
    assert_eq!(page(&mut store, 40, 50).0, 2);
    keep_one(&mut store, 51, "out", &item("item/completed", "r1", "reasoning"));
    assert_eq!(page(&mut store, 51, 51).0, 51);
    keep_one(&mut store, 52, "out", &item("item/started", "m1", "agentMessage"));
    for seq in 53..=100 {
        keep_one(&mut store, seq, "out", &delta("item/agentMessage/delta", "m1"));
    }
    let (after, records) = page(&mut store, 90, 100);
    assert_eq!(after, 51);
    let last = records.last().unwrap();
    assert_eq!(last["seq"], 100);
    assert_eq!(last["out"]["params"]["delta"], json!("é\n".repeat(48)));
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_codex_page_is_of_its_own_thread_whose_items_end_with_the_next() {
    let (dir, mut store) = ring("page-threads", "codex");
    let of = |method: &str, thread: &str, more: Json| {
        let mut out = json!({"method": method, "params": more});
        out["params"]["threadId"] = json!(thread);
        out
    };
    let item = |id: &str| json!({"item": {"id": id, "type": "agentMessage"}});
    let delta = |id: &str| json!({"itemId": id, "delta": "x"});
    keep_one(&mut store, 1, "out", &of("turn/started", "main", json!({"turn": {"id": "t1"}})));
    keep_one(&mut store, 2, "out", &of("item/started", "main", item("a")));
    keep_one(&mut store, 3, "out", &of("turn/started", "sub", json!({"turn": {"id": "t2"}})));
    keep_one(&mut store, 4, "out", &of("item/started", "sub", item("b")));
    for seq in 5..=20 {
        let (thread, id) = if seq % 2 == 0 { ("sub", "b") } else { ("main", "a") };
        keep_one(&mut store, seq, "out", &of("item/agentMessage/delta", thread, delta(id)));
    }
    assert_eq!(page(&mut store, 10, 20).0, 1);
    keep_one(&mut store, 21, "out", &of("item/completed", "main", item("a")));
    // The subagent's goes on: nothing the chat draws.
    assert_eq!(page(&mut store, 22, 22).0, 22);
    // One the harness never ended is over once it streams another.
    keep_one(&mut store, 22, "out", &of("item/started", "main", item("c")));
    keep_one(&mut store, 23, "out", &of("item/agentMessage/delta", "main", delta("c")));
    keep_one(&mut store, 24, "out", &of("item/started", "main", item("d")));
    keep_one(&mut store, 25, "out", &of("item/completed", "main", item("d")));
    assert_eq!(page(&mut store, 23, 25).0, 21);
    assert_eq!(page(&mut store, 26, 26).0, 26);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_codex_turn_is_of_the_thread_it_was_asked_of() {
    let (dir, mut store) = ring("page-asked", "codex");
    let item = |thread: &str, id: &str| {
        json!({"method": "item/started", "params": {"threadId": thread, "item": {"id": id, "type": "agentMessage"}}})
    };
    keep_one(&mut store, 1, "in", &json!({"method": "turn/start", "id": "turn/start:3", "params": {"threadId": "main"}}));
    for (seq, thread) in [(2, "sub"), (3, "main")] {
        let started = json!({"method": "turn/started", "params": {"threadId": thread, "turn": {"id": thread}}});
        keep_one(&mut store, seq, "out", &started);
    }
    keep_one(&mut store, 4, "out", &item("main", "a"));
    keep_one(&mut store, 5, "out", &item("sub", "b"));
    for seq in 6..=9 {
        let delta = json!({"method": "item/agentMessage/delta", "params": {"threadId": "main", "itemId": "a", "delta": "x"}});
        keep_one(&mut store, seq, "out", &delta);
    }
    assert_eq!(page(&mut store, 7, 9).0, 3);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_joined_record_holds_no_more_than_a_remote_client_is_sent_whole() {
    let lines: Vec<String> = (1..=40)
        .map(|seq| json!({"seq": seq, "t": seq, "out": text(0, &"é".repeat(1000))}).to_string())
        .collect();
    let joined: Vec<Json> =
        join_deltas(lines.clone(), 0).iter().map(|line| serde_json::from_str(line).unwrap()).collect();
    let texts: Vec<&str> =
        joined.iter().map(|record| record["out"]["event"]["delta"]["text"].as_str().unwrap()).collect();
    assert_eq!(texts.concat(), "é".repeat(40_000));
    assert!(texts.iter().all(|text| text.len() <= 16 * 1024));
    assert_eq!(seqs(&joined), [8, 16, 24, 32, 40]);
    // What comes only for the page to be decoded is no part of its text.
    let page: Vec<Json> =
        join_deltas(lines[..4].to_vec(), 2).iter().map(|line| serde_json::from_str(line).unwrap()).collect();
    assert_eq!(seqs(&page), [1, 2, 4]);
}
