use super::*;
use rustix::fs::{Timespec, Timestamps};
use serde_json::json;
use tempfile::TempDir;

fn read_one(root: &Path, id: &str) -> io::Result<Option<SessionRow>> {
    super::read_one(root, id, romacs_keeper::process::alive)
}

fn set_mtime(path: &Path, secs: i64, nsec: i64) {
    let ts = Timespec { tv_sec: secs, tv_nsec: nsec };
    let times = Timestamps { last_access: ts, last_modification: ts };
    rustix::fs::utimensat(rustix::fs::CWD, path, &times, rustix::fs::AtFlags::empty()).unwrap();
}

fn write_session(
    root: &Path,
    id: &str,
    harness: &str,
    parent: Option<&str>,
    settled: Option<i64>,
    status: Option<Json>,
    mtime: i64,
) {
    let dir = root.join(id);
    std::fs::create_dir_all(&dir).unwrap();
    let mut options = json!({"model": format!("{harness}-model"), "effort": "high", "plan": false});
    if let Some(p) = parent {
        options["parent"] = json!(p);
    }
    let manifest = json!({
        "id": id,
        "harness": harness,
        "provider": harness,
        "cwd": "/work/proj",
        "title": format!("Title {id}"),
        "created": stamp_secs((mtime - 10, 0)),
        "options": options,
        "seenSeq": 3,
        "settledSeq": settled,
    });
    let mpath = dir.join("manifest.json");
    std::fs::write(&mpath, manifest.to_string()).unwrap();
    set_mtime(&mpath, mtime, 0);
    if let Some(st) = status {
        let spath = dir.join("status.json");
        std::fs::write(&spath, st.to_string()).unwrap();
        set_mtime(&spath, mtime, 0);
    }
}

#[test]
fn status_validation_accepts_all_harnesses_and_derives_legacy_fallback() {
    let tmp = TempDir::new().unwrap();
    // Valid Claude ring host.
    write_session(
        tmp.path(),
        "s-claude",
        "claude",
        None,
        Some(6),
        Some(json!({"harness": "claude", "hostRun": "r1", "state": "idle", "seq": 12, "turnSeq": 5, "doneSeq": 6, "turns": 3, "failed": null, "updated": 1_700_000_100.5})),
        1_700_000_100,
    );
    std::fs::write(tmp.path().join("s-claude/host.json"), json!({"ring": true, "hostRun": "r1"}).to_string()).unwrap();

    // Valid non-ring Codex and agy hosts (no `ring: true`).
    write_session(
        tmp.path(),
        "s-codex",
        "codex",
        None,
        None,
        Some(json!({"harness": "codex", "hostRun": "rc", "state": "ask", "seq": 7, "turnSeq": 6, "doneSeq": 4, "attention": 1, "updated": 1_700_000_200.0})),
        1_700_000_200,
    );
    std::fs::write(tmp.path().join("s-codex/host.json"), json!({"hostRun": "rc"}).to_string()).unwrap();
    write_session(
        tmp.path(),
        "s-agy",
        "agy",
        None,
        None,
        Some(json!({"harness": "agy", "hostRun": "ra", "state": "running", "seq": 9, "turnSeq": 8, "doneSeq": 4, "updated": 1_700_000_210.0})),
        1_700_000_210,
    );
    std::fs::write(tmp.path().join("s-agy/host.json"), json!({"hostRun": "ra"}).to_string()).unwrap();

    // Pre-ring legacy dir without status.json -> derived from manifest + journal/markers.
    write_session(tmp.path(), "s-legacy", "codex", None, None, None, 1_700_000_050);
    let jpath = tmp.path().join("s-legacy/journal.jsonl");
    std::fs::write(&jpath, "{\"seq\":1}\n").unwrap();
    set_mtime(&jpath, 1_700_000_055, 0);

    // Notes-only host invalidates stale status.json -> falls back to derived idle (not ask).
    write_session(
        tmp.path(),
        "s-notes",
        "claude",
        None,
        None,
        Some(json!({"harness": "claude", "hostRun": "r3", "state": "ask", "seq": 4, "doneSeq": 4, "attention": 1})),
        1_700_000_090,
    );
    std::fs::write(tmp.path().join("s-notes/host.json"), json!({"notesOnly": true}).to_string()).unwrap();

    // Mismatched harness or hostRun -> falls back to derived state (not stale status).
    write_session(
        tmp.path(),
        "s-stale",
        "codex",
        None,
        None,
        Some(json!({"harness": "claude", "hostRun": "old", "state": "ask", "seq": 4, "doneSeq": 4, "asksBytes": 145})),
        1_700_000_070,
    );
    std::fs::write(tmp.path().join("s-stale/host.json"), json!({"hostRun": "new"}).to_string()).unwrap();

    let claude = read_one(tmp.path(), "s-claude").unwrap().unwrap();
    assert_eq!(claude.input_seq, Some(5));
    assert_eq!(claude.done_seq, 6);
    assert_eq!(claude.settled_seq, Some(6));
    assert_eq!(claude.turns, Some(3));
    assert_eq!(claude.status_seq, Some(12));
    assert!(!claude.attention);
    let codex = read_one(tmp.path(), "s-codex").unwrap().unwrap();
    assert_eq!(codex.state, SessionState::WaitingApproval);
    assert_eq!(codex.harness, "codex");
    assert_eq!(codex.turns, None, "a status with no count says none");
    assert_eq!(codex.status_seq, Some(7));
    assert!(codex.attention);
    let agy = read_one(tmp.path(), "s-agy").unwrap().unwrap();
    assert_eq!(agy.state, SessionState::Running);
    assert_eq!(agy.harness, "agy");
    assert_eq!(agy.status_seq, Some(9));
    assert!(!agy.attention);
    let legacy = read_one(tmp.path(), "s-legacy").unwrap().unwrap();
    assert_eq!(legacy.state, SessionState::Idle);
    assert_eq!(legacy.last_time, Some(1_700_000_055.0));
    assert_eq!(legacy.status_seq, None);
    assert!(!legacy.attention);
    let notes = read_one(tmp.path(), "s-notes").unwrap().unwrap();
    assert_eq!(notes.state, SessionState::Idle);
    assert_eq!(notes.status_seq, None);
    assert!(!notes.attention);
    let stale = read_one(tmp.path(), "s-stale").unwrap().unwrap();
    assert_eq!(stale.state, SessionState::Idle);
    assert_eq!(stale.status_seq, None);
    assert!(!stale.attention);
}

#[test]
fn status_seq_and_attention_reflect_validated_status_fields() {
    let tmp = TempDir::new().unwrap();
    // Both attention and asksBytes zero -> attention is false.
    write_session(
        tmp.path(),
        "s-quiet",
        "claude",
        None,
        None,
        Some(json!({"harness": "claude", "hostRun": "r1", "state": "idle", "seq": 14, "attention": 0, "asksBytes": 0})),
        1_700_000_100,
    );
    std::fs::write(tmp.path().join("s-quiet/host.json"), json!({"ring": true, "hostRun": "r1"}).to_string()).unwrap();

    // attention != 0 -> attention is true.
    write_session(
        tmp.path(),
        "s-attn",
        "claude",
        None,
        None,
        Some(json!({"harness": "claude", "hostRun": "r2", "state": "idle", "seq": 15, "attention": 2, "asksBytes": 0})),
        1_700_000_101,
    );
    std::fs::write(tmp.path().join("s-attn/host.json"), json!({"ring": true, "hostRun": "r2"}).to_string()).unwrap();

    // asksBytes != 0 with attention == 0 -> attention is true.
    write_session(
        tmp.path(),
        "s-asks",
        "claude",
        None,
        None,
        Some(json!({"harness": "claude", "hostRun": "r3", "state": "idle", "seq": 16, "attention": 0, "asksBytes": 145})),
        1_700_000_102,
    );
    std::fs::write(tmp.path().join("s-asks/host.json"), json!({"ring": true, "hostRun": "r3"}).to_string()).unwrap();

    // Missing host.json -> status_seq is None and attention is false even when status.json has them.
    write_session(
        tmp.path(),
        "s-no-host",
        "claude",
        None,
        None,
        Some(json!({"harness": "claude", "hostRun": "r4", "state": "idle", "seq": 17, "attention": 1, "asksBytes": 64})),
        1_700_000_103,
    );

    let quiet = read_one(tmp.path(), "s-quiet").unwrap().unwrap();
    assert_eq!(quiet.status_seq, Some(14));
    assert!(!quiet.attention);

    let attn = read_one(tmp.path(), "s-attn").unwrap().unwrap();
    assert_eq!(attn.status_seq, Some(15));
    assert!(attn.attention);

    let asks = read_one(tmp.path(), "s-asks").unwrap().unwrap();
    assert_eq!(asks.status_seq, Some(16));
    assert!(asks.attention);

    let no_host = read_one(tmp.path(), "s-no-host").unwrap().unwrap();
    assert_eq!(no_host.status_seq, None);
    assert!(!no_host.attention);
}

#[test]
fn dead_and_reused_host_pid_resolves_to_ended() {
    let tmp = TempDir::new().unwrap();
    // Dead PID -> ended.
    write_session(
        tmp.path(),
        "s-dead",
        "codex",
        None,
        None,
        Some(json!({"harness": "codex", "hostRun": "999999999-1", "state": "running", "seq": 5, "doneSeq": 0})),
        1_700_000_100,
    );
    std::fs::write(tmp.path().join("s-dead/host.json"), json!({"pid": 999_999_999_u32, "hostRun": "999999999-1"}).to_string()).unwrap();
    assert_eq!(read_one(tmp.path(), "s-dead").unwrap().unwrap().state, SessionState::Ended);

    // Reused PID (our own PID, wrong startTime) -> ended.
    let pid = std::process::id();
    write_session(
        tmp.path(),
        "s-reused",
        "agy",
        None,
        None,
        Some(json!({"harness": "agy", "hostRun": format!("{pid}-1"), "state": "ask", "seq": 5, "doneSeq": 0})),
        1_700_000_100,
    );
    std::fs::write(tmp.path().join("s-reused/host.json"), json!({"pid": pid, "startTime": u64::MAX, "hostRun": format!("{pid}-1")}).to_string()).unwrap();
    assert_eq!(read_one(tmp.path(), "s-reused").unwrap().unwrap().state, SessionState::Ended);

    // Live PID with matching startTime -> running.
    let started_at = romacs_keeper::process::start(pid).unwrap();
    write_session(
        tmp.path(),
        "s-live",
        "claude",
        None,
        None,
        Some(json!({"harness": "claude", "hostRun": format!("{pid}-1"), "state": "running", "seq": 5, "doneSeq": 0})),
        1_700_000_100,
    );
    std::fs::write(tmp.path().join("s-live/host.json"), json!({"pid": pid, "startTime": started_at, "hostRun": format!("{pid}-1")}).to_string()).unwrap();
    assert_eq!(read_one(tmp.path(), "s-live").unwrap().unwrap().state, SessionState::Running);
}

#[test]
fn row_projects_native_identity_and_owner_lock_excludes_second_open() {
    let tmp = TempDir::new().unwrap();
    let d1 = tmp.path().join("aa000001");
    std::fs::create_dir_all(&d1).unwrap();
    std::fs::write(
        d1.join("manifest.json"),
        json!({"id": "aa000001", "harness": "claude", "configDir": "/c", "harnessSession": "nat-1", "imported": {"path": "/p/1.jsonl"}}).to_string(),
    ).unwrap();
    let row = read_one(tmp.path(), "aa000001").unwrap().unwrap();
    assert_eq!(row.config_dir.as_deref(), Some("/c"));
    assert_eq!(row.harness_session.as_deref(), Some("nat-1"));
    assert_eq!(row.imported_path.as_deref(), Some("/p/1.jsonl"));

    let lock1 = try_lock_owner(tmp.path()).unwrap();
    assert!(lock1.is_some());
    assert!(try_lock_owner(tmp.path()).unwrap().is_none());
    drop(lock1);
    assert!(try_lock_owner(tmp.path()).unwrap().is_some());
}

#[test]
fn markers_clear_status_seq_so_quiet_checks_fall_back() {
    let tmp = TempDir::new().unwrap();
    let pid = std::process::id();
    let started_at = romacs_keeper::process::start(pid).unwrap();
    for (id, marker_file, marker_body, status_state) in [
        ("s-stop", "stopped", "", "idle"),
        ("s-reap", "stopped", "reaped", "running"),
        ("s-cancel", "cancelled", "", "running"),
    ] {
        write_session(
            tmp.path(),
            id,
            "claude",
            None,
            None,
            Some(json!({"harness": "claude", "hostRun": format!("{pid}-1"), "state": status_state, "seq": 12, "doneSeq": 12})),
            1_700_000_200,
        );
        std::fs::write(
            tmp.path().join(id).join("host.json"),
            json!({"pid": pid, "startTime": started_at, "hostRun": format!("{pid}-1")}).to_string(),
        )
        .unwrap();
        assert_eq!(read_one(tmp.path(), id).unwrap().unwrap().status_seq, Some(12), "{id} before marker");
        std::fs::write(tmp.path().join(id).join(marker_file), marker_body).unwrap();
        assert_eq!(read_one(tmp.path(), id).unwrap().unwrap().status_seq, None, "{id} with marker");
    }
}
