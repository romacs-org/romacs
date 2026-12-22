//! What a request must not do to mail it does not name: a filter that names
//! nothing selects nothing, and no file takes the place of another.

use romacs_mail::client::MailClient;
use romacs_mail::db::eval::Clock;
use romacs_mail::db::index::index_maildir;
use romacs_mail::db::schema::open_writer;
use romacs_mail::db::search::{execute_count, execute_search};
use romacs_mail::db::tag::apply_tags;
use romacs_mail::maildir::{list_message_files, stage_delivery};
use romacs_mail::model::MailConfig;
use romacs_mail::server::{ServerPaths, start_server};
use romacs_mail::sync::flags::Flags;
use romacs_mail::sync::plan::Pair;
use romacs_mail::sync::store::{FlagPull, SyncCommit, apply_commit, load_folder};
use rusqlite::Connection;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use tempfile::TempDir;

fn mail(id: &str) -> String {
    format!("Message-ID: <{id}@example.org>\r\nFrom: {id}@example.org\r\nSubject: {id}\r\n\r\nbody {id}\r\n")
}

/// Write mail `id` as `Inbox/cur/name` below `root`.
fn put(root: &Path, name: &str, id: &str) -> PathBuf {
    let dir = root.join("Inbox/cur");
    std::fs::create_dir_all(&dir).expect("mkdir");
    let path = dir.join(name);
    std::fs::write(&path, mail(id)).expect("write");
    path
}

/// Every mail file below `root/Inbox`, with its text.
fn files(root: &Path) -> BTreeMap<String, String> {
    let read = |path: &PathBuf| std::fs::read_to_string(path).expect("read");
    list_message_files(&root.join("Inbox")).iter().map(|path| (path.to_string_lossy().into_owned(), read(path))).collect()
}

/// The files the index has, with the text of the mail it has them for.
fn indexed(conn: &Connection) -> BTreeMap<String, String> {
    let mut stmt = conn.prepare("SELECT f.path, m.subject FROM files f JOIN messages m ON m.id = f.message_id").expect("sql");
    let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, mail(&r.get::<_, String>(1)?)))).expect("rows");
    rows.collect::<Result<_, _>>().expect("row")
}

fn tags_of(conn: &Connection, id: &str) -> String {
    conn.query_row(
        "SELECT group_concat(tag, ' ') FROM (SELECT tag FROM tags t JOIN messages m ON m.id = t.message_id
         WHERE m.subject = ?1 ORDER BY tag)",
        [id],
        |r| r.get(0),
    )
    .expect("tags")
}

fn index(root: &Path) -> Connection {
    let mut conn = open_writer(&root.join("i.sqlite")).expect("open");
    let config = MailConfig { root: root.to_string_lossy().into_owned(), ..MailConfig::default() };
    index_maildir(&mut conn, &config, |_, _| {}).expect("index");
    conn
}

fn delete(conn: &mut Connection, query: &str) -> Result<u64, String> {
    apply_tags(conn, query, &["deleted".into()], &[], 1_800_000_000, 0, false)
        .map(|done| done.messages_changed)
        .map_err(|err| format!("{}: {err}", err.kind()))
}

/// A daemon that has indexed `messages` mails of `root`.
fn daemon(dir: &Path, root: &Path, messages: u64) -> MailClient {
    let paths = ServerPaths {
        index_path: dir.join("data/index.sqlite"),
        socket_path: dir.join("run/mail.sock"),
        tmp_dir: dir.join("run/tmp"),
    };
    // The handle stops the daemon when dropped: keep it for the test process.
    std::mem::forget(start_server(paths.clone()).expect("start").expect("bind"));
    let mut client = MailClient::connect(&paths.socket_path).expect("connect");
    client.call("configure", &json!({"root": root.to_string_lossy(), "accounts": []})).expect("configure");
    for _ in 0..300 {
        let status = client.call("status", &json!({})).expect("status");
        if status["index"]["messages"] == messages && status["index"]["indexing"].is_null() {
            return client;
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    panic!("not indexed");
}

/// Values that are nothing once normalised, hold nothing the index can search
/// or that no mail can have, by prefix ("" is a free word or phrase).
const NOTHING: [(&[&str], &[&str]); 6] = [
    (&["", "from:", "to:", "subject:"], &["", " ", "<>", "< >", "@", "---", "**", "/", "\u{2014}"]),
    (&["id:"], &["", " ", "<>", "< >", "<<>>"]),
    (&["thread:"], &["", " ", "<>", "---", "0", "-1", "00"]),
    (&["folder:"], &["", " ", "/", "//", "/ /", "Inbox//x", "../Inbox", "."]),
    (&["tag:", "is:"], &["", " "]),
    (&["date:"], &["", " ", "..", " .. ", "2026-12-03..2026-11-30", "today..yesterday", "now..1d", "..99999y", "99999y..99998y"]),
];

/// Every query of `NOTHING`: plain, quoted, negated both ways and in a group.
fn queries_for_nothing() -> Vec<String> {
    let mut out = Vec::new();
    for (prefixes, values) in NOTHING {
        for (prefix, value) in prefixes.iter().flat_map(|p| values.iter().map(move |v| (*p, *v))) {
            let plain = (!value.contains(' ') && prefix.len() + value.len() > 0).then(|| format!("{prefix}{value}"));
            for term in plain.into_iter().chain([format!("{prefix}\"{value}\"")]) {
                out.extend([format!("not {term}"), format!("tag:inbox or (not {term})"), term.clone()]);
                // A free word takes its minus as text.
                if !prefix.is_empty() {
                    out.push(format!("-{term}"));
                }
            }
        }
    }
    out
}

#[test]
fn a_term_that_names_nothing_is_an_error_in_every_request() {
    let tmp = TempDir::new().expect("tempdir");
    let root = tmp.path().join("Mail");
    put(&root, "one:2,", "one");
    put(&root, "two:2,", "two");
    let before = files(&root);
    let mut client = daemon(tmp.path(), &root, 2);
    let mut wrong = Vec::new();
    for query in queries_for_nothing() {
        for (method, params) in [
            ("tag", json!({"query": query, "add": ["deleted"], "remove": ["inbox"]})),
            ("tag", json!({"query": query, "add": ["deleted"], "shown": true})),
            ("search", json!({"query": query})),
            ("count", json!({"query": query})),
            ("tree", json!({"thread": 1, "query": query})),
            ("hits", json!({"query": query, "threads": [1]})),
        ] {
            match client.call(method, &params) {
                Err(err) if err.kind() == "query" => {}
                other => wrong.push(format!("{method} {query}: {other:?}")),
            }
        }
    }
    assert!(wrong.is_empty(), "{} wrong:\n{}", wrong.len(), wrong.join("\n"));
    assert_eq!(files(&root), before);
}

#[test]
fn a_term_that_names_nothing_is_an_error_without_the_index_in_memory() {
    let tmp = TempDir::new().expect("tempdir");
    put(tmp.path(), "one:2,", "one");
    put(tmp.path(), "two:2,", "two");
    let before = files(tmp.path());
    let mut conn = index(tmp.path());
    let clock = Clock { now: 1_800_000_000, utc_offset: 0 };
    let mut wrong = Vec::new();
    for query in queries_for_nothing() {
        let said = [
            ("tag", delete(&mut conn, &query).map(|n| n.to_string())),
            ("count", execute_count(&conn, None, &query, clock).map(|n| n.to_string()).map_err(|e| e.kind().into())),
            ("search", execute_search(&mut conn, None, &query, clock, 1, None).map(|r| format!("{:?}", r.total)).map_err(|e| e.kind().into())),
        ];
        wrong.extend(said.into_iter().filter(|(_, r)| !matches!(r, Err(kind) if kind.starts_with("query"))).map(|r| format!("{query}: {r:?}")));
    }
    assert!(wrong.is_empty(), "{} wrong:\n{}", wrong.len(), wrong.join("\n"));
    assert_eq!(files(tmp.path()), before);
}

#[test]
fn a_change_without_a_filter_is_refused() {
    let tmp = TempDir::new().expect("tempdir");
    let root = tmp.path().join("Mail");
    put(&root, "one:2,", "one");
    let before = files(&root);
    let mut client = daemon(tmp.path(), &root, 1);
    for query in [json!(""), json!("  \n"), Value::Null, json!(["*"]), json!("()"), json!("not")] {
        client.call("tag", &json!({"query": query, "add": ["deleted"]})).expect_err("a blank query");
    }
    client.call("tag", &json!({"add": ["deleted"]})).expect_err("no query");
    // Another request that acts on all when it names none.
    for account in [json!(""), json!(5), json!(["Work"])] {
        assert_eq!(client.call("sync", &json!({"account": account})).expect_err("no such account").kind(), "invalid");
    }
    client.call("sync", &json!({"account": null})).expect("all accounts");
    // The root has no mail of its own: its folder names nothing here.
    assert_eq!(client.call("tag", &json!({"query": "not folder:", "add": ["deleted"]})).expect_err("no such folder").kind(), "query");
    assert_eq!(files(&root), before);
    assert_eq!(client.call("tag", &json!({"query": "not tag:x", "add": ["kept"]})).expect("negation")["messages"], 1);
    assert_eq!(client.call("tag", &json!({"query": "*", "add": ["deleted"]})).expect("everything")["messages"], 1);
}

/// Whoever changes mail by `change` cannot mean all of it.
#[test]
fn a_change_of_named_mail_has_no_star() {
    let tmp = TempDir::new().expect("tempdir");
    let root = tmp.path().join("Mail");
    put(&root, "one:2,", "one");
    let before = files(&root);
    let mut client = daemon(tmp.path(), &root, 1);
    for query in ["*", "(*)", "not not *", "tag:x or *", "tag:x or\n*", "tag:x or\r*\n", "tag:x or\t*", "*\"x\"", "", "  "] {
        for (method, add) in [("tag", json!(["deleted"])), ("search", json!([]))] {
            let said = client.call(method, &json!({"change": query, "add": add})).expect_err(query);
            assert_eq!(said.kind(), "query", "{method} {query:?}");
        }
    }
    assert_eq!(files(&root), before);
    assert_eq!(client.call("tag", &json!({"change": "subject:o* or \" * one\"", "add": ["kept"]})).expect("a word")["messages"], 1);
}

/// The next request selects by the tags as they are.
#[test]
fn a_change_stands_when_the_spam_filter_cannot_learn_from_it() {
    let tmp = TempDir::new().expect("tempdir");
    let root = tmp.path().join("Mail");
    put(&root, "one:2,", "one");
    put(&root, "two:2,", "two");
    let mut client = daemon(tmp.path(), &root, 2);
    let index = Connection::open(tmp.path().join("data/index.sqlite")).expect("open");
    index.busy_timeout(std::time::Duration::from_secs(5)).expect("timeout");
    index
        .execute_batch("CREATE TRIGGER fail BEFORE INSERT ON spam_trained BEGIN SELECT RAISE(ABORT, 'full'); END;")
        .expect("trigger");
    let said = client.call("tag", &json!({"query": "subject:one", "add": ["spam", "flagged"]}));
    assert_eq!(client.call("count", &json!({"query": "tag:spam and tag:flagged"})).expect("count")["count"], 1);
    assert_eq!(client.call("tag", &json!({"query": "not tag:flagged", "add": ["other"]})).expect("tag")["messages"], 1);
    assert_eq!(tags_of(&index, "one"), "flagged inbox spam unread");
    assert_eq!(said.expect("the change is made")["messages"], 1);
}

#[test]
fn the_folder_without_a_name_is_the_mail_of_the_root() {
    let tmp = TempDir::new().expect("tempdir");
    put(tmp.path(), "one:2,", "one");
    std::fs::create_dir_all(tmp.path().join("cur")).expect("mkdir");
    std::fs::write(tmp.path().join("cur/top:2,"), mail("top")).expect("write");
    let mut conn = index(tmp.path());
    assert_eq!(delete(&mut conn, "folder:"), Ok(1));
    assert_eq!(tags_of(&conn, "top"), "deleted inbox unread");
    assert_eq!(delete(&mut conn, "not folder:"), Ok(1));
}

#[test]
fn a_flag_rename_replaces_no_other_mail() {
    let tmp = TempDir::new().expect("tempdir");
    put(tmp.path(), "one:2,", "one");
    put(tmp.path(), "one:2,T", "two");
    let before = files(tmp.path());
    let mut conn = index(tmp.path());
    assert_eq!(indexed(&conn), before);
    let said = delete(&mut conn, "subject:one").expect_err("a clash");
    assert_eq!(files(tmp.path()), before);
    assert_eq!(indexed(&conn), before);
    assert!(said.contains("one:2,T"), "{said}");
    assert_eq!(tags_of(&conn, "one"), "inbox unread");
}

#[test]
fn a_clash_amid_many_mails_changes_none() {
    let tmp = TempDir::new().expect("tempdir");
    for name in ["a", "b", "c"] {
        put(tmp.path(), &format!("{name}:2,"), name);
    }
    put(tmp.path(), "b:2,T", "other");
    // One mail still in new/, which moves to cur/.
    std::fs::create_dir_all(tmp.path().join("Inbox/new")).expect("mkdir");
    std::fs::write(tmp.path().join("Inbox/new/n"), mail("n")).expect("write");
    let before = files(tmp.path());
    let mut conn = index(tmp.path());
    delete(&mut conn, "not subject:other").expect_err("a clash");
    assert_eq!(files(tmp.path()), before);
    assert_eq!(indexed(&conn), before);
    for name in ["a", "b", "c", "n"] {
        assert_eq!(tags_of(&conn, name), "inbox unread");
    }
    // Without the one that clashes the rest goes through.
    assert_eq!(delete(&mut conn, "not subject:other and not subject:b"), Ok(3));
    assert_eq!(indexed(&conn), files(tmp.path()));
}

#[test]
fn a_delivery_replaces_no_other_mail() {
    let tmp = TempDir::new().expect("tempdir");
    put(tmp.path(), "one:2,S", "one");
    let before = files(tmp.path());
    let mut staged = stage_delivery(&tmp.path().join("Inbox"), "one", "S", mail("two").as_bytes()).expect("stage");
    staged.publish().expect_err("a clash");
    drop(staged);
    assert_eq!(files(tmp.path()), before);
    assert_eq!(std::fs::read_dir(tmp.path().join("Inbox/tmp")).expect("tmp").count(), 0);
}

#[test]
fn flags_from_the_server_replace_no_other_mail_and_hold_up_no_sync() {
    let tmp = TempDir::new().expect("tempdir");
    let one = put(tmp.path(), "one:2,", "one");
    put(tmp.path(), "one:2,S", "two");
    let three = put(tmp.path(), "three:2,", "three");
    let mut conn = index(tmp.path());
    let before = files(tmp.path());
    let seen = Flags::from_letters("S");
    let pull = |base: &str, path: PathBuf| FlagPull { base: base.into(), path, flags: seen };
    let row = |base: &str, uid, flags| Pair { uid, base: base.into(), flags };
    let mut commit = SyncCommit {
        account: "A".into(),
        folder: "INBOX".into(),
        local_folder: "Inbox".into(),
        uidvalidity: 1,
        highest: 2,
        rows: vec![row("one", 1, seen), row("three", 2, seen)],
        flag_pulls: vec![pull("one", one), pull("three", three)],
        ..SyncCommit::default()
    };
    apply_commit(&mut conn, &MailConfig::default(), &mut commit).expect("the rest of the pass");
    let after = files(tmp.path());
    assert_eq!(indexed(&conn), after);
    assert_eq!(after.values().collect::<std::collections::BTreeSet<_>>(), before.values().collect());
    assert!(tmp.path().join("Inbox/cur/three:2,S").is_file());
    assert_eq!(tags_of(&conn, "one"), "inbox unread");
    // Not agreed on, so the next pass tries again.
    let agreed = load_folder(&conn, "A", "INBOX").expect("load").expect("state").pairs;
    assert_eq!(agreed, vec![row("three", 2, seen)]);
}
