//! An index pass that was cut short, or could not read a file, leaves
//! nothing missing for good.

use romacs_mail::db::index::index_maildir;
use romacs_mail::db::schema::open_writer;
use romacs_mail::db::threads::rebuild_thread_rollups;
use romacs_mail::model::MailConfig;
use rusqlite::Connection;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use tempfile::TempDir;

/// Messages 0..COUNT in `Inbox/cur`, each odd one a reply to the one before.
fn write_mail(root: &Path, count: usize) -> MailConfig {
    let cur = root.join("Inbox/cur");
    std::fs::create_dir_all(&cur).expect("mkdir");
    for n in 0..count {
        let reply = if n % 2 == 1 { format!("In-Reply-To: <m{}@example.org>\n", n - 1) } else { String::new() };
        let text = format!("Message-ID: <m{n}@example.org>\nFrom: a@example.org\nSubject: s{n}\n{reply}\nbody\n");
        std::fs::write(cur.join(format!("{n}:2,")), text).expect("write");
    }
    MailConfig { root: root.to_string_lossy().into_owned(), ..MailConfig::default() }
}

fn index(dir: &Path, name: &str) -> Connection {
    open_writer(&dir.join(name)).expect("open")
}

/// Each message with its thread's first message and rollup, by name: what a
/// search that joins `threads` can show.
fn threaded(conn: &Connection) -> Vec<(String, String, i64, i64, String)> {
    let mut stmt = conn
        .prepare(
            "SELECT m.message_id, (SELECT MIN(x.message_id) FROM messages x WHERE x.thread_id = m.thread_id),
                    t.total, t.unread, t.tags
             FROM messages m JOIN threads t ON t.id = m.thread_id ORDER BY m.message_id",
        )
        .expect("sql");
    let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)));
    rows.expect("rows").collect::<Result<_, _>>().expect("row")
}

/// Index COUNT messages, cut short where TRIGGER raises, then again.
fn recovers(count: usize, trigger: &str, committed: i64) {
    let tmp = TempDir::new().expect("tempdir");
    let config = write_mail(&tmp.path().join("Mail"), count);
    let mut whole = index(tmp.path(), "whole.sqlite");
    index_maildir(&mut whole, &config, |_, _| {}).expect("whole");
    assert_eq!(threaded(&whole).len(), count);

    let mut cut = index(tmp.path(), "cut.sqlite");
    cut.execute_batch(&format!("CREATE TRIGGER cut BEFORE INSERT ON {trigger} BEGIN SELECT RAISE(ABORT, 'cut'); END;"))
        .expect("trigger");
    index_maildir(&mut cut, &config, |_, _| {}).expect_err("cut short");
    let kept: i64 = cut.query_row("SELECT COUNT(*) FROM messages", [], |r| r.get(0)).expect("count");
    assert_eq!(kept, committed);
    cut.execute_batch("DROP TRIGGER cut; INSERT INTO tags (message_id, tag) VALUES (1, 'mine');").expect("drop");
    drop(cut);

    let mut cut = index(tmp.path(), "cut.sqlite");
    assert!(index_maildir(&mut cut, &config, |_, _| {}).expect("again").rebuilt);
    // The same tag on the same message of the whole index: only that one's
    // rollups are made here.
    let mine: String = cut
        .query_row("SELECT m.message_id FROM messages m JOIN tags t ON t.message_id = m.id WHERE t.tag = 'mine'", [], |r| r.get(0))
        .expect("a tag given in between stays");
    whole
        .execute("INSERT INTO tags (message_id, tag) SELECT id, 'mine' FROM messages WHERE message_id = ?1", [mine])
        .expect("tag");
    rebuild_thread_rollups(&mut whole).expect("rollups");
    assert!(threaded(&cut) == threaded(&whole), "the recovered index differs from the whole one");
    assert!(!index_maildir(&mut cut, &config, |_, _| {}).expect("third").rebuilt);
}

#[test]
fn a_first_pass_cut_after_a_batch_is_finished() {
    recovers(4099, "messages WHEN NEW.id > 4096", 4096);
}

#[test]
fn a_first_pass_cut_before_its_threads_is_finished() {
    recovers(3, "threads", 3);
}

#[test]
fn a_file_the_first_pass_could_not_read_is_found_later() {
    let tmp = TempDir::new().expect("tempdir");
    let root = tmp.path().join("Mail");
    let config = write_mail(&root, 3);
    let locked: PathBuf = root.join("Inbox/cur/2:2,");
    let mode = |bits| std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(bits)).expect("chmod");
    let mut conn = index(tmp.path(), "index.sqlite");
    mode(0o000);
    index_maildir(&mut conn, &config, |_, _| {}).expect("first");
    assert_eq!(threaded(&conn).len(), 2);
    // Its directory's time stays as it was.
    mode(0o644);
    index_maildir(&mut conn, &config, |_, _| {}).expect("second");
    assert_eq!(threaded(&conn).len(), 3);
}
