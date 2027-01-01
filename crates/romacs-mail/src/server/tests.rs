//! Exercise the wire, including replies delivered by other threads.

use super::{ServerHandle, ServerPaths, start_server};
use crate::db::fast_index::FastIndex;
use crate::db::index::index_maildir;
use crate::db::schema::open_writer;
use crate::model::{MailConfig, MailError};
use crate::proto::{format_error_line, format_event_line, format_result_line, make_hello};
use crate::sync::{SyncHost, store::SyncCommit};
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

fn paths(dir: &Path) -> ServerPaths {
    ServerPaths {
        index_path: dir.join("index.sqlite"),
        socket_path: dir.join("mail.sock"),
        tmp_dir: dir.join("tmp"),
    }
}

fn indexed(dir: &Path) -> (ServerPaths, MailConfig) {
    let paths = paths(dir);
    let cur = dir.join("Inbox/cur");
    std::fs::create_dir_all(&cur).unwrap();
    std::fs::write(
        cur.join("1:2,"),
        "Message-ID: <one@example.test>\r\nFrom: A <a@example.test>\r\nSubject: One\r\n\r\nA blue bird.\r\n",
    )
    .unwrap();
    let mut conn = open_writer(&paths.index_path).unwrap();
    let config = MailConfig {
        root: dir.to_string_lossy().into_owned(),
        ..MailConfig::default()
    };
    index_maildir(&mut conn, &config, |_, _| {}).unwrap();
    (paths, config)
}

pub(super) fn serve(dir: &Path) -> ServerHandle {
    let (paths, _) = indexed(dir);
    start_server(paths).unwrap().unwrap()
}

pub(super) fn line(socket: &mut BufReader<UnixStream>) -> String {
    let mut frame = String::new();
    assert_ne!(socket.read_line(&mut frame).unwrap(), 0);
    frame
}

pub(super) fn connect(handle: &ServerHandle) -> BufReader<UnixStream> {
    let paths = &handle.shared.paths;
    let stream = UnixStream::connect(&paths.socket_path).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    let mut socket = BufReader::new(stream);
    let banner = make_hello(&paths.index_path.to_string_lossy());
    assert_eq!(
        line(&mut socket),
        serde_json::to_string(&banner).unwrap() + "\n"
    );
    socket
}

pub(super) fn call(socket: &mut BufReader<UnixStream>, request: &Value) -> String {
    writeln!(socket.get_mut(), "{request}").unwrap();
    line(socket)
}

#[test]
fn rpc_tree_rows_precede_private_snippets_and_failed_requests_have_one_reply() {
    let tmp = tempfile::tempdir().unwrap();
    let handle = serve(tmp.path());
    let mut observer = connect(&handle);
    let mut socket = connect(&handle);
    let request = json!({"method":"tree","id":"view","params":{"thread":1,"query":"blue"}});
    let rows: Value = serde_json::from_str(&call(&mut socket, &request)).unwrap();
    assert_eq!(rows["id"], "view");
    assert_eq!(rows["result"]["rows"][0]["id"], 1);
    assert_eq!(rows["result"]["matches"], json!([1]));
    assert_eq!(rows["result"]["terms"], json!(["blue"]));
    let event = json!({"thread":1,"snippets":{(rows["result"]["rows"][0]["mail"].as_str().expect("mail")):"A blue bird."}});
    assert_eq!(line(&mut socket), format_event_line("snippets", &event));

    let invalid = MailError::Invalid("missing integer parameter 'thread'".into());
    for method in ["tree", "filter", "show"] {
        let reply = call(&mut socket, &json!({"method":method, "id":method}));
        assert_eq!(reply, format_error_line(&json!(method), &invalid));
    }
    let count = json!({"method":"count","params":{"query":"*"}});
    for client in [&mut socket, &mut observer] {
        assert_eq!(
            call(client, &count),
            format_result_line(&Value::Null, &json!({"count":1}))
        );
    }
    handle.stop();
}

#[test]
fn rpc_an_existing_reader_sees_the_write_after_changed_and_disconnect_is_local() {
    let tmp = tempfile::tempdir().unwrap();
    let handle = serve(tmp.path());
    let mut observer = connect(&handle);
    let count = json!({"method":"count","id":9,"params":{"query":"tag:test"}});
    assert_eq!(
        call(&mut observer, &count),
        format_result_line(&json!(9), &json!({"count":0}))
    );
    let mut client = crate::client::MailClient::connect(&handle.shared.paths.socket_path).unwrap();
    assert_eq!(
        client
            .call("tag", &json!({"query":"*","add":["test"]}))
            .unwrap(),
        json!({"messages":1})
    );
    drop(client);
    assert_eq!(
        line(&mut observer),
        format_event_line("changed", &json!({"threads":[1]}))
    );
    assert_eq!(
        call(&mut observer, &count),
        format_result_line(&json!(9), &json!({"count":1}))
    );
    handle.shared.emit_changed(&(1..=180_000).collect::<Vec<_>>());
    assert_eq!(line(&mut observer), format_event_line("changed", &json!({"threads":[]})));
    handle.stop();
    assert!(!tmp.path().join("mail.sock").exists());
}

#[test]
fn rpc_stop_releases_the_index_after_the_last_client() {
    let tmp = tempfile::tempdir().unwrap();
    let handle = serve(tmp.path());
    let _client = connect(&handle);
    let state = Arc::downgrade(&handle.shared);
    handle.stop();
    assert!(
        state.upgrade().is_none(),
        "stopped daemon retained its index"
    );
    let late = state.commit(SyncCommit::default()).unwrap_err();
    assert_eq!(late.to_string(), "writer thread unavailable");
}

#[test]
fn sync_commit_waits_for_its_writer_and_reports_a_lost_reply() {
    let tmp = tempfile::tempdir().unwrap();
    let paths = paths(tmp.path());
    let (writer, pending) = crossbeam_channel::unbounded();
    let shared = super::SharedState::new(
        paths,
        writer,
        MailConfig::default(),
        (0, 0),
        FastIndex::default(),
    );
    let host = Arc::downgrade(&shared);
    let account = std::thread::spawn(move || host.commit(SyncCommit::default()));
    let request = pending.recv_timeout(Duration::from_secs(5)).unwrap();
    drop(pending);
    let host = Arc::downgrade(&shared);
    let late = host.commit(SyncCommit::default()).unwrap_err();
    assert_eq!(late.to_string(), "writer thread unavailable");
    drop(shared);
    assert!(host.upgrade().is_some(), "in-flight commit lost its host");
    drop(request);
    let error = account.join().unwrap().unwrap_err();
    assert_eq!(error.to_string(), super::unfinished::error("").to_string());
    assert!(host.upgrade().is_none());
}

/// Mail the server took is never answered with an error, which offers to
/// send it again, and stays in its spool until it has its Sent copy.
#[test]
fn accepted_mail_without_its_sent_copy_is_sent_and_kept() {
    let tmp = tempfile::tempdir().unwrap();
    let handle = serve(tmp.path());
    let account: crate::net::AccountConfig = serde_json::from_value(json!({
        "name": "Work", "address": "a@example.test", "maildir": "Work", "sent": "Sent",
    }))
    .unwrap();
    let config = MailConfig { root: tmp.path().to_string_lossy().into_owned(), ..MailConfig::default() };
    let raw = b"Message-ID: <sent@example.test>\nFrom: a@example.test\nSubject: S\n\nbody\n";
    let spool = tmp.path().join("spool.eml");
    std::fs::write(&spool, raw).unwrap();
    std::fs::create_dir(tmp.path().join("Work")).unwrap();
    // A file where the folder goes.
    let folder = tmp.path().join("Work/Sent");
    std::fs::write(&folder, "").unwrap();
    let send = || {
        let sent = handle.shared.sync.sent_folder(&config.root, &account);
        let copied = super::keep_sent_copy(&config, &account, sent, raw, &handle.shared);
        super::accepted(Some("sent@example.test".into()), copied, &spool)
    };

    // What Lisp trusts the errors of `send` by.
    assert!(crate::proto::CAPABILITIES.contains(&"sent_copy_error"));
    let reply = send();
    assert_eq!(reply["message_id"], "sent@example.test");
    assert!(!reply["sent_copy_error"].as_str().unwrap().is_empty());
    assert_eq!(std::fs::read(&spool).unwrap(), raw);

    std::fs::remove_file(&folder).unwrap();
    assert_eq!(send(), json!({"message_id": "sent@example.test"}));
    assert!(!spool.exists());
    assert_eq!(std::fs::read_dir(folder.join("cur")).unwrap().count(), 1);
    handle.stop();
}

#[test]
fn a_warm_thread_filter_follows_the_surviving_copy() {
    let dir = tempfile::tempdir().unwrap();
    let (paths, config) = indexed(dir.path());
    let (mut conn, _, index, counts) = super::open_index(&paths.index_path, || {}).unwrap();
    // A live daemon could commit a training result during our rescan. Keep one writer.
    let (writer, _pending) = crossbeam_channel::unbounded();
    let shared = super::SharedState::new(paths, writer, config.clone(), counts, index);
    let thread: i64 = conn.query_row("SELECT thread_id FROM messages", [], |row| row.get(0)).unwrap();
    let matches = |word: &str| {
        let params = json!({"thread": thread, "words": [word]});
        let answer = super::find::handle_filter(&params, &shared).unwrap();
        answer["matches"].as_array().unwrap().len()
    };
    let mut rescan = || {
        let mut failure = None;
        super::rescan::run_index_pass(&mut conn, &config, &shared, false, &mut failure);
        assert_eq!(failure, None);
    };
    let original = dir.path().join("Inbox/cur/1:2,");
    let other = dir.path().join("Other/cur/2:2,");
    let body = std::fs::read_to_string(&original).unwrap();
    std::fs::create_dir_all(other.parent().unwrap()).unwrap();
    std::fs::write(&other, body.replace("blue", "jade")).unwrap();
    rescan();
    assert_eq!((matches("blue"), matches("jade")), (1, 0));
    std::fs::remove_file(original).unwrap();
    rescan();
    assert_eq!((matches("blue"), matches("jade")), (0, 1));
}

#[test]
fn ambiguous_sent_folder_keeps_the_accepted_spool() {
    let tmp = tempfile::tempdir().unwrap();
    let handle = serve(tmp.path());
    let account = serde_json::from_value(json!({
        "name": "Work", "address": "a@example.test", "maildir": "Work", "sent": "INBOX/Sent",
        "imap": {"host":"imap.example.test","user":"a","port":993,"sync":"two-way",
                 "folders":[["*",null],["INBOX.Sent","pull-push"]]}
    })).unwrap();
    let config = MailConfig { root: tmp.path().to_string_lossy().into_owned(), ..MailConfig::default() };
    let raw = b"Subject: S\n\nbody\n";
    let spool = tmp.path().join("spool.eml");
    let before = handle.shared.sync.sent_folder(&config.root, &account);
    let ctx = crate::sync::account::AccountCtx::new(&account, tmp.path().into(), paths(tmp.path()).index_path).unwrap();
    let (stream, mut peer) = UnixStream::pair().unwrap();
    peer.write_all(b"* OK ready\r\n* LIST () \".\" INBOX\r\nA0001 OK listed\r\n").unwrap();
    peer.write_all(b"* LIST () \".\" INBOX.Sent\r\nA0002 OK listed\r\n").unwrap();
    peer.shutdown(std::net::Shutdown::Write).unwrap();
    let (mut client, _) = crate::net::ImapClient::from_connected_stream(stream, Duration::from_secs(5)).unwrap();
    let jobs = crate::sync::account::list_jobs(&mut client, &ctx).unwrap();
    assert_eq!(jobs.len(), 1);
    let dir = tmp.path().join("Work/INBOX/Sent");
    let after = before.after_list(&dir, &jobs);
    for sent in [before, after] {
        std::fs::write(&spool, raw).unwrap();
        let copied = super::keep_sent_copy(&config, &account, sent, raw, &handle.shared);
        let reply = super::accepted(Some("sent@example.test".into()), copied, &spool);
        assert_eq!(reply["message_id"], "sent@example.test");
        assert!(reply["sent_copy_error"].is_string(), "{reply}");
        assert_eq!(std::fs::read(&spool).unwrap(), raw);
    }
    let jobs = crate::sync::account::list_jobs(&mut client, &ctx).unwrap();
    let mapped = before.after_list(&dir, &jobs);
    let copied = super::keep_sent_copy(&config, &account, mapped, raw, &handle.shared);
    let reply = super::accepted(None, copied, &spool);
    assert!(reply.get("sent_copy_error").is_none());
    assert!(!spool.exists());
    assert_eq!(std::fs::read_dir(dir.join("cur")).unwrap().count(), 1);
    handle.stop();
}

#[test]
fn sent_copy_before_first_list_follows_the_configured_mode() {
    use crate::net::SyncMode;
    use crate::sync::SentFolder::{Mapped, Uncertain};
    let tmp = tempfile::tempdir().unwrap();
    let handle = serve(tmp.path());
    let config = MailConfig { root: tmp.path().to_string_lossy().into_owned(), ..MailConfig::default() };
    let raw = b"Message-ID: <local@example.test>\nSubject: S\n\nbody\n";
    for mode in ["pull-push", "two-way"] {
        let account = serde_json::from_value(json!({
            "name": "Work", "address": "a@example.test", "maildir": "Work", "sent": "Sent",
            "imap": {"host":"imap.example.test","user":"a","port":993,"sync":mode}
        })).unwrap();
        let before = handle.shared.sync.sent_folder(&config.root, &account);
        let sent = tmp.path().join("Work/Sent");
        std::fs::create_dir_all(sent.join("cur")).unwrap();
        let spool = tmp.path().join("spool.eml");
        let local = mode == "pull-push";
        for (folder, copy, retain) in [
            (before, local, false),
            (before.after_list(&sent, &[]), local, false),
            (Mapped(SyncMode::PullPush), true, false),
            (Mapped(SyncMode::TwoWay), false, false),
            (Mapped(SyncMode::Pull), false, false),
            (Uncertain, false, true),
        ] {
            std::fs::write(&spool, raw).unwrap();
            let copied = super::keep_sent_copy(&config, &account, folder, raw, &handle.shared);
            let reply = super::accepted(None, copied, &spool);
            assert_eq!(reply["sent_copy_error"].is_string(), retain);
            assert_eq!(spool.exists(), retain);
            let files = std::fs::read_dir(sent.join("cur")).unwrap().collect::<Vec<_>>();
            assert_eq!(files.len(), usize::from(copy));
            for file in files {
                let path = file.unwrap().path();
                assert_eq!(std::fs::read(&path).unwrap(), raw);
                std::fs::remove_file(path).unwrap();
            }
        }
    }
    handle.stop();
}
