use super::*;

#[test]
fn codex_elicitation_needs_attention_and_replays_while_idle_or_running() {
    for active in [false, true] {
        let dir = temp_dir("elicitation");
        let mut ring = RingStore::open(&dir, None, 0, "codex".into(), "run".into()).unwrap();
        if active {
            keep_one(&mut ring, 1, "in", &json!({"method":"turn/start"}));
        }
        let ask = json!({"method":"mcpServer/elicitation/request","id":7,"params":{"threadId":"child","mode":"form"}});
        keep_one(&mut ring, 2, "out", &ask);
        let status = read_status(&dir);
        assert_eq!(status["state"], "ask");
        assert_eq!(status["attention"], 1);
        assert_eq!(replay_vec(&mut ring, 0).iter().filter(|r| r["out"] == ask).count(), 1);
        keep_one(&mut ring, 3, "in", &json!({"id":7,"result":{}}));
        assert_eq!(read_status(&dir)["attention"], 0);
        std::fs::remove_dir_all(dir).unwrap();
    }
}

#[test]
fn agy_retires_only_the_ended_prompts_permissions() {
    let dir = temp_dir("agy-asks");
    let mut ring = RingStore::open(&dir, None, 0, "agy".into(), "run".into()).unwrap();
    let prompt = |id| json!({"method":"session/prompt","id":id});
    let ask = |id| json!({"method":"session/request_permission","id":id});
    let cancel = |id| json!({"id":id,"result":{"stopReason":"cancelled"}});
    keep_one(&mut ring, 1, "out", &ask("detached"));
    keep_one(&mut ring, 2, "in", &prompt("session/prompt:1"));
    keep_one(&mut ring, 3, "out", &ask("first"));
    keep_one(&mut ring, 4, "in", &prompt("session/prompt:2"));
    keep_one(&mut ring, 5, "out", &ask("second"));
    assert_eq!(read_status(&dir)["attention"], 3);
    keep_one(&mut ring, 6, "out", &cancel("session/prompt:1"));
    assert_eq!(read_status(&dir)["attention"], 2);
    assert!(ring.status.in_turn);
    assert!(ring.status.asks.contains_key("second"));
    keep_one(&mut ring, 7, "out", &cancel("session/prompt:2"));
    assert_eq!(read_status(&dir)["attention"], 1);
    assert_eq!(read_status(&dir)["state"], "ask");
    // A cold attach replays the last completed turn as history. Move past
    // the cancellation so only independently retained asks can reappear.
    keep_one(&mut ring, 8, "in", &prompt("session/prompt:3"));
    keep_one(&mut ring, 9, "out", &json!({"id":"session/prompt:3","result":{"stopReason":"end_turn"}}));
    let asks: Vec<_> = replay_vec(&mut ring, 0).into_iter()
        .filter(|r| r["out"]["method"] == "session/request_permission").collect();
    assert_eq!(asks.len(), 1);
    assert_eq!(asks[0]["out"], ask("detached"));
    keep_one(&mut ring, 10, "in", &json!({"id":"detached","result":{}}));
    assert_eq!(read_status(&dir)["state"], "idle");
    assert_eq!(read_status(&dir)["attention"], 0);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn unanswered_requests_survive_their_turn_once_and_clear_on_reply_or_exit() {
    let dir = temp_dir("requests");
    let mut ring = RingStore::open(&dir, None, 0, "codex".into(), "run".into()).unwrap();
    keep_one(&mut ring, 1, "in", &json!({"method": "turn/start"}));
    let ask = json!({"method":"item/commandExecution/requestApproval", "id":9});
    keep_one(&mut ring, 2, "out", &ask);
    keep_one(&mut ring, 3, "out", &ask);
    keep_one(&mut ring, 4, "out", &json!({"method": "turn/completed"}));

    let (snapshot, meta) = ring.chat_snapshot();
    assert_eq!(meta["state"], "ask");
    assert_eq!(snapshot, [rec(3, "out", &ask).2]);
    let status = read_status(&dir);
    assert_eq!(status["attention"], 1);
    assert_eq!(status["asksBytes"], snapshot[0].len());
    assert_eq!(replay_vec(&mut ring, 3).len(), 2);

    keep_one(&mut ring, 5, "in", &json!({"id":9, "result":{}}));
    assert!(ring.chat_snapshot().0.is_empty());
    assert_eq!(read_status(&dir)["state"], "idle");
    keep_one(&mut ring, 6, "out", &ask);
    keep_one(&mut ring, 7, "exit", &json!(5));
    assert!(ring.chat_snapshot().0.is_empty());
    let status = read_status(&dir);
    assert_eq!(status["state"], "exited");
    assert_eq!(status["failed"], "exited 5");
    assert_eq!(status["attention"], 0);
    assert_eq!(status["asksBytes"], 0);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn claude_cancel_retires_only_the_named_request() {
    let dir = temp_dir("cancel");
    let mut ring = RingStore::open(&dir, None, 0, "claude".into(), "run".into()).unwrap();
    keep_one(&mut ring, 1, "in", &json!({"type":"user","uuid":"u"}));
    for (seq, id) in [(2, "one"), (3, "two")] {
        keep_one(&mut ring, seq, "out", &json!({"type":"control_request","request_id":id,"request":{"subtype":"can_use_tool"}}));
    }
    keep_one(&mut ring, 4, "out", &json!({"type":"control_cancel_request","request_id":"one"}));
    assert_eq!(read_status(&dir)["attention"], 1);
    keep_one(&mut ring, 5, "out", &json!({"type":"control_cancel_request","request_id":"two"}));
    assert_eq!(read_status(&dir)["state"], "running");
    keep_one(&mut ring, 6, "out", &json!({"type":"result"}));
    assert_eq!(read_status(&dir)["state"], "idle");
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn claude_hooks_survive_replay_without_attention() {
    let dir = temp_dir("hook");
    let mut ring = RingStore::open(&dir, None, 0, "claude".into(), "run".into()).unwrap();
    let hook = json!({"type":"control_request","request_id":"h","request":{"subtype":"hook_callback"}});
    keep_one(&mut ring, 1, "out", &hook);
    assert_eq!(ring.chat_snapshot().0, [rec(1, "out", &hook).2]);
    assert_eq!(read_status(&dir)["attention"], 0);
    keep_one(&mut ring, 2, "in", &json!({"type":"user","uuid":"u"}));
    keep_one(&mut ring, 3, "out", &json!({"type":"control_request","request_id":"a","request":{"subtype":"can_use_tool"}}));
    assert_eq!(read_status(&dir)["attention"], 1);
    keep_one(&mut ring, 4, "in", &json!({"type":"control_response","response":{"request_id":"a"}}));
    assert_eq!(read_status(&dir)["state"], "running");
    keep_one(&mut ring, 5, "out", &json!({"type":"result"}));
    assert_eq!(read_status(&dir)["state"], "idle");
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn claude_late_cancel_reaches_cold_and_warm_replay() {
    for held in [false, true] {
        let dir = temp_dir("late-cancel");
        let log = held.then(|| dir.join("unflushed"));
        let mut ring = RingStore::open(&dir, log, 0, "claude".into(), "run".into()).unwrap();
        let ask = json!({"type":"control_request","request_id":"q","request":{"subtype":"can_use_tool"}});
        keep_one(&mut ring, 1, "in", &json!({"type":"user","uuid":"u"}));
        keep_one(&mut ring, 2, "out", &ask);
        keep_one(&mut ring, 3, "out", &json!({"type":"result"}));
        keep_one(&mut ring, 4, "note", &json!({"type":"title","title":"new"}));
        let cancel = json!({"type":"control_cancel_request","request_id":"q"});
        keep_one(&mut ring, 5, "out", &cancel);
        assert_eq!(read_status(&dir)["attention"], 0);
        for from in [0, 5] {
            assert_eq!(replay_vec(&mut ring, from).last().map(|line| &line["out"]), Some(&cancel));
        }
        if held {
            assert_eq!(ring.chat_snapshot().0.last(), Some(&rec(5, "out", &cancel).2));
        }
        std::fs::remove_dir_all(dir).unwrap();
    }
}

#[test]
fn idle_cancellations_do_not_extend_the_finished_turn() {
    let dir = temp_dir("idle-cancellations");
    let mut ring = RingStore::open(&dir, None, 0, "claude".into(), "run".into()).unwrap();
    keep_one(&mut ring, 1, "in", &json!({"type":"user","uuid":"u"}));
    keep_one(&mut ring, 2, "out", &json!({"type":"result"}));
    let before = ring.last_finished.as_ref().unwrap().records.len();
    for i in 0..1024 {
        let id = format!("e{i}");
        let ask = json!({"type":"control_request","request_id":id,"request":{"subtype":"elicitation"}});
        keep_one(&mut ring, 3 + 2 * i, "out", &ask);
        keep_one(&mut ring, 4 + 2 * i, "out", &json!({"type":"control_cancel_request","request_id":id}));
    }
    std::fs::remove_dir_all(dir).unwrap();
    assert_eq!(ring.last_finished.as_ref().unwrap().records.len(), before);
    assert!(replay_vec(&mut ring, 3).len() <= PENDING_CAP);
}

#[test]
fn attach_reports_outstanding_requests_after_idle_cancellation_eviction() {
    let dir = temp_dir("evicted-cancel");
    let mut ring = RingStore::open(&dir, None, 0, "claude".into(), "run".into()).unwrap();
    let ask = json!({"type":"control_request","request_id":"q","request":{"subtype":"can_use_tool"}});
    keep_one(&mut ring, 1, "out", &ask);
    let open = ring.ack_json(1, true, "ring");
    keep_one(&mut ring, 2, "out", &json!({"type":"control_cancel_request","request_id":"q"}));
    for seq in 3..3 + PENDING_CAP as u64 {
        keep_one(&mut ring, seq, "note", &json!({"type":"title","title":"new"}));
    }
    let closed = ring.ack_json(2, true, "ring");
    assert!(replay_vec(&mut ring, 2).iter().all(|line| line["note"].is_object()));
    std::fs::remove_dir_all(dir).unwrap();
    assert_eq!(open["attention"], 1);
    assert_eq!(open["asksBytes"], rec(1, "out", &ask).2.len());
    assert_eq!(closed["attention"], 0);
    assert_eq!(closed["asksBytes"], 0);
}
