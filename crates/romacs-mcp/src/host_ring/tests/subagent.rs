use super::super::*;
use super::{append_log, keep_one, read_status, replay_vec, temp_dir};

fn note(method: &str, thread: &str, more: &Json) -> Json {
    let mut out = json!({"method": method, "params": more});
    out["params"]["threadId"] = json!(thread);
    out
}

fn turn(method: &str, thread: &str, id: &str, status: &str) -> Json {
    note(method, thread, &json!({"turn": {"id": id, "status": status, "rootTurnId": "t1"}}))
}

fn opened(id: &str, thread: &str) -> Json {
    json!({"id": id, "result": {"thread": {"id": thread}, "model": "m"}})
}

fn message(method: &str, thread: &str, id: &str) -> Json {
    note(method, thread, &json!({"item": {"id": id, "type": "agentMessage", "text": "words"}}))
}

/// A session of thread `main` whose turn started a subagent on `sub`.
fn working(name: &str, log: Option<PathBuf>) -> (PathBuf, RingStore) {
    let dir = temp_dir(name);
    let mut store = RingStore::open(&dir, log, 0, "codex".into(), "run".into()).unwrap();
    keep_one(&mut store, 1, "out", &opened("thread/start:2", "main"));
    keep_one(&mut store, 2, "in", &json!({"method": "turn/start", "id": "turn/start:3", "params": {"threadId": "main"}}));
    keep_one(&mut store, 3, "out", &turn("turn/started", "main", "t1", "inProgress"));
    keep_one(&mut store, 4, "out", &turn("turn/started", "sub", "t2", "inProgress"));
    (dir, store)
}

#[test]
fn a_codex_subagents_end_leaves_its_session_at_work() {
    let (dir, mut store) = working("sub-status", None);
    keep_one(&mut store, 5, "out", &note("item/completed", "sub", &json!({"item": {"id": "p", "type": "plan", "text": "a plan"}})));
    keep_one(&mut store, 6, "out", &turn("turn/completed", "sub", "t2", "failed"));
    let status = read_status(&dir);
    assert_eq!(status["state"], "running");
    assert_eq!((&status["doneSeq"], &status["turns"]), (&json!(0), &json!(0)));
    assert!(status["failed"].is_null() && status["planOffer"].is_null());
    // What it asks its user waits all the same, and is answered.
    let ask = json!({"method": "item/commandExecution/requestApproval", "id": 9, "params": {"threadId": "sub"}});
    keep_one(&mut store, 7, "out", &ask);
    assert_eq!(read_status(&dir)["state"], "ask");
    keep_one(&mut store, 8, "out", &note("serverRequest/resolved", "sub", &json!({"requestId": 9})));
    assert_eq!(read_status(&dir)["state"], "running");
    keep_one(&mut store, 9, "out", &turn("turn/completed", "main", "t1", "completed"));
    let status = read_status(&dir);
    assert_eq!(status["state"], "idle");
    assert_eq!((&status["doneSeq"], &status["turns"]), (&json!(9), &json!(1)));
    // One that begins or ends past the turn is no turn of the session's.
    keep_one(&mut store, 10, "out", &turn("turn/started", "sub", "t4", "inProgress"));
    keep_one(&mut store, 11, "out", &turn("turn/completed", "sub", "t4", "completed"));
    let status = read_status(&dir);
    assert_eq!((&status["state"], &status["doneSeq"]), (&json!("idle"), &json!(9)));
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_ring_holds_its_turn_past_a_codex_subagents_end() {
    let logs = temp_dir("sub-ring-log");
    std::fs::create_dir_all(&logs).unwrap();
    let log = logs.join("rollout.jsonl");
    let (dir, mut store) = working("sub-ring", Some(log.clone()));
    append_log(&log, &json!({"type": "event_msg", "payload": {"type": "task_started", "turn_id": "t1"}}));
    keep_one(&mut store, 5, "out", &turn("turn/completed", "sub", "t2", "completed"));
    keep_one(&mut store, 6, "out", &message("item/started", "main", "a"));
    keep_one(&mut store, 7, "out", &message("item/completed", "main", "a"));
    let held = |store: &mut RingStore| store.chat_snapshot().0.len();
    assert_eq!(held(&mut store), replay_vec(&mut store, 2).len());
    assert_eq!(replay_vec(&mut store, 6).len(), 2);
    keep_one(&mut store, 8, "out", &turn("turn/completed", "main", "t1", "completed"));
    // Its own end lets it go, once logged.
    assert!(held(&mut store) > 0);
    append_log(&log, &json!({"type": "event_msg", "payload": {"type": "task_complete", "turn_id": "t1"}}));
    assert_eq!(held(&mut store), 0);
    std::fs::remove_dir_all(dir).unwrap();
    std::fs::remove_dir_all(logs).unwrap();
}

#[test]
fn a_codex_session_goes_on_in_the_thread_it_was_renewed_in() {
    let (dir, mut store) = working("sub-renew", None);
    keep_one(&mut store, 5, "out", &turn("turn/completed", "main", "t1", "completed"));
    // A thread being prepared is not the session's until it is chosen.
    keep_one(&mut store, 6, "out", &opened("renew:commit:thread/start:x", "next"));
    keep_one(&mut store, 7, "out", &turn("turn/started", "main", "t5", "inProgress"));
    assert_eq!(read_status(&dir)["state"], "running");
    keep_one(&mut store, 8, "out", &turn("turn/completed", "main", "t5", "completed"));
    keep_one(&mut store, 9, "note", &json!({"type": "renew", "from": "main", "to": "next"}));
    // Its goal goes on unasked.
    keep_one(&mut store, 10, "out", &turn("turn/started", "next", "t6", "inProgress"));
    assert_eq!(read_status(&dir)["state"], "running");
    keep_one(&mut store, 11, "out", &turn("turn/completed", "next", "t6", "completed"));
    assert_eq!(read_status(&dir)["doneSeq"], 11);
    std::fs::remove_dir_all(dir).unwrap();
}
