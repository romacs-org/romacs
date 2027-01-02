//! The mails an index has: each its own row, also in an index from before
//! names, and nothing kept of one that went.

use romacs_mail::db::eval::Clock;
use romacs_mail::db::index::index_maildir;
use romacs_mail::db::name::name;
use romacs_mail::db::schema::open_writer;
use romacs_mail::db::search::execute_search;
use romacs_mail::db::threads::{rebuild_all_threads_in, resolve_incremental_thread};
use romacs_mail::model::MailConfig;
use romacs_mail::spam::{SpamClass, retrain_messages};
use rusqlite::Connection;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use tempfile::TempDir;

/// When every mail here was sent.
const DATE: Option<i64> = Some(1_796_292_000);

struct Mail {
    dir: TempDir,
    conn: Connection,
}

impl Mail {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        let conn = open_writer(&dir.path().join("index.sqlite")).expect("open");
        Self { dir, conn }
    }

    /// The file `name`, which starts with its folder.
    fn file(&self, name: &str) -> PathBuf {
        let (folder, name) = name.split_once('/').expect("folder");
        self.dir.path().join(format!("Mail/{folder}/cur/{name}:2,S"))
    }

    fn put(&self, name: &str, id: &str, who: &str, more: &str, body: &str) {
        let file = self.file(name);
        std::fs::create_dir_all(file.parent().expect("parent")).expect("mkdir");
        std::fs::write(file, format!("Message-ID: <{id}>\r\nFrom: {who}@example.org\r\nDate: Thu, 03 Dec 2026 10:00:00 +0000\r\n{more}Subject: S\r\n\r\n{body}\r\n")).expect("write");
    }

    fn remove(&self, name: &str) {
        std::fs::remove_file(self.file(name)).expect("remove");
    }

    fn index(&mut self) {
        std::thread::sleep(std::time::Duration::from_millis(20));
        self.index_of(&self.dir.path().join("Mail"));
    }

    fn index_of(&mut self, root: &std::path::Path) {
        let root = root.to_string_lossy().into_owned();
        let config = MailConfig { root, ignore: Vec::new(), readonly: true, accounts: Vec::new(), extra: serde_json::Map::new() };
        index_maildir(&mut self.conn, &config, |_, _| {}).expect("index");
    }

    /// The daemon started again.
    fn open_again(self) -> Self {
        let Self { dir, conn } = self;
        drop(conn);
        let conn = open_writer(&dir.path().join("index.sqlite")).expect("open");
        Self { dir, conn }
    }

    fn id(&self, name: &str) -> i64 {
        self.conn.query_row("SELECT id FROM messages WHERE name = ?1", [name], |r| r.get(0)).expect("message")
    }

    /// Each message with its thread, and the mails that are missing.
    fn threads(&self) -> (Vec<(String, i64)>, Vec<String>) {
        let mut messages = self.conn.prepare("SELECT message_id, thread_id FROM messages ORDER BY 1").expect("sql");
        let mut missing = self.conn.prepare("SELECT DISTINCT ref_mid FROM message_refs ORDER BY 1").expect("sql");
        (
            messages.query_map([], |r| r.try_into()).expect("rows").collect::<Result<_, _>>().expect("row"),
            missing.query_map([], |r| r.get(0)).expect("rows").collect::<Result<_, _>>().expect("row"),
        )
    }

    /// The files of the mails that stand for all that link to `missing`.
    fn waiting_for(&self, missing: &str) -> Vec<PathBuf> {
        let mut stmt = self
            .conn
            .prepare("SELECT MIN(f.path) FROM message_refs r JOIN files f ON f.message_id = r.message_id WHERE r.ref_mid = ?1 GROUP BY r.message_id")
            .expect("sql");
        stmt.query_map([missing], |r| r.get::<_, String>(0)).expect("rows").map(|path| path.expect("row").into()).collect()
    }

    /// Mails are grouped, and others missing, as if all were threaded anew.
    fn assert_as_rebuilt(&self, when: &str) {
        let is = self.threads();
        let tx = self.conn.unchecked_transaction().expect("begin");
        rebuild_all_threads_in(&tx).expect("rebuild");
        assert_eq!(is, self.threads(), "{when}");
        tx.rollback().expect("rollback");
    }

    /// How many spam mails had `word`.
    fn spam(&self, word: &str) -> i64 {
        self.conn.query_row("SELECT COALESCE(SUM(spam), 0) FROM spam_tokens WHERE token LIKE '%' || ?1", [word], |r| r.get(0)).expect("sum")
    }
}

/// `parent` goes together with one of its replies: what is left is grouped as
/// an index made anew has it, and a later mail finds it by what is missing.
#[test]
fn the_replies_to_a_mail_that_went_still_ask_for_it() {
    // Folders are read in order, so this is also the order files go in.
    for (parent, child) in [("A/1", "B/1"), ("B/1", "A/1")] {
        let mut mail = Mail::new();
        let to = |id: &str| format!("In-Reply-To: <{id}>\r\n");
        mail.put(parent, "parent@x", "ann", &to("elder@x"), "text");
        mail.put(child, "child@x", "bob", &to("parent@x"), "text");
        for (name, id, irt) in [("C/1", "second@x", "parent@x"), ("C/2", "third@x", "parent@x"), ("C/3", "uncle@x", "elder@x")] {
            mail.put(name, id, "cid", &to(irt), "text");
        }
        mail.index();
        mail.remove(parent);
        mail.remove(child);
        mail.index();

        let is = mail.threads();
        rebuild_all_threads_in(&mail.conn).expect("rebuild");
        assert_eq!(is, mail.threads(), "{parent} {child}");
        assert_eq!(is.1, ["elder@x", "parent@x"]);

        mail.put("C/4", "late@x", "dan", &to("parent@x"), "text");
        mail.put("C/5", "elder@x", "eli", "", "text");
        mail.index();
        let is = mail.threads();
        rebuild_all_threads_in(&mail.conn).expect("rebuild");
        assert_eq!(is.0, mail.threads().0, "{parent} {child}");
        assert_eq!(is.0[1].1, is.0[2].1, "late with second: {is:?}");
    }
}

/// How many steps `SQLite` takes for `work`: they grow with the rows it visits.
pub fn sqlite_steps(conn: &Connection, work: impl FnOnce()) -> u64 {
    let steps = Arc::new(AtomicU64::new(0));
    let taken = Arc::clone(&steps);
    let count = move || {
        taken.fetch_add(1, Ordering::Relaxed);
        false
    };
    conn.progress_handler(1, Some(count)).expect("count");
    work();
    conn.progress_handler(0, None::<fn() -> bool>).expect("stop");
    steps.load(Ordering::Relaxed)
}

const TO_GONE: &str = "In-Reply-To: <gone@x>\r\nReferences: <gone@x>\r\n";

/// An index with a mail, to which `replies` to one it lacks came later.
fn replies_to_a_missing_mail(replies: usize) -> Mail {
    let mut mail = Mail::new();
    mail.put("A/0", "seed@x", "ann", "", "text");
    mail.index();
    for n in 1..=replies {
        mail.put(&format!("B/{n}"), &format!("reply{n}@x"), "bob", TO_GONE, "text");
    }
    mail.index();
    mail
}

/// Another reply to the missing mail is put with the others.
fn assert_late_reply_joins(mail: &mut Mail, when: &str) {
    mail.put("E/1", "late@x", "dan", TO_GONE, "text");
    mail.index();
    mail.assert_as_rebuilt(when);
}

#[test]
fn one_reply_stands_for_all_to_a_missing_mail() {
    let mut mail = replies_to_a_missing_mail(12);
    assert_eq!(mail.waiting_for("gone@x").len(), 1);
    mail.assert_as_rebuilt("came");
    assert_late_reply_joins(&mut mail, "late");
    assert_eq!(mail.waiting_for("gone@x").len(), 1);
}

#[test]
fn another_reply_stands_in_for_one_that_went_or_changed() {
    let mut mail = replies_to_a_missing_mail(4);
    std::fs::remove_file(&mail.waiting_for("gone@x")[0]).expect("remove");
    mail.index();
    assert_eq!(mail.waiting_for("gone@x").len(), 1);
    mail.assert_as_rebuilt("went");
    assert_late_reply_joins(&mut mail, "late, one went");

    // Each has a copy that links to another mail, read once its file goes.
    let mut mail = replies_to_a_missing_mail(4);
    for n in 1..=4 {
        mail.put(&format!("C/{n}"), &format!("reply{n}@x"), "bob", "In-Reply-To: <other@x>\r\n", "text and more");
    }
    mail.index();
    let first = mail.waiting_for("gone@x").remove(0);
    std::fs::remove_file(&first).expect("remove");
    mail.index();
    assert_eq!(mail.waiting_for("other@x").len(), 1);
    assert_eq!(mail.waiting_for("gone@x").len(), 1);
    assert_ne!(mail.waiting_for("gone@x")[0], first);
    mail.assert_as_rebuilt("changed");
    assert_late_reply_joins(&mut mail, "late, one changed");
}

#[test]
fn a_missing_mail_that_comes_late_is_with_its_replies() {
    let mut mail = replies_to_a_missing_mail(4);
    mail.put("D/1", "gone@x", "ann", "", "text");
    mail.index();
    assert!(mail.waiting_for("gone@x").is_empty());
    mail.assert_as_rebuilt("came");
    mail.remove("D/1");
    mail.index();
    assert_eq!(mail.waiting_for("gone@x").len(), 1);
    assert_late_reply_joins(&mut mail, "went again");
}

/// Builds from before kept a row for each reply, here also in two threads.
#[test]
fn an_index_with_a_row_for_each_reply_gets_no_more() {
    let mut mail = replies_to_a_missing_mail(4);
    mail.conn
        .execute_batch("INSERT OR IGNORE INTO message_refs SELECT 'gone@x', id FROM messages WHERE id > 1; UPDATE messages SET thread_id = 4 WHERE id > 3")
        .expect("as before");
    assert_late_reply_joins(&mut mail, "late");
    assert_eq!(mail.waiting_for("gone@x").len(), 4);
    mail.put("D/1", "gone@x", "ann", "", "text");
    mail.index();
    assert!(mail.waiting_for("gone@x").is_empty());
    mail.assert_as_rebuilt("came");
}

/// A build from before that dropped a mail kept no row for its replies, so the
/// next one was put in a thread of its own.
#[test]
fn a_reply_joins_every_thread_that_lacks_the_same_mail() {
    let mut mail = replies_to_a_missing_mail(3);
    mail.conn.execute("DELETE FROM message_refs", []).expect("as before");
    mail.put("D/1", "apart@x", "cid", TO_GONE, "text");
    mail.index();
    mail.remove("B/1");
    mail.index();
    assert_eq!(mail.waiting_for("gone@x").len(), 2);
    assert_late_reply_joins(&mut mail, "late");
}

#[test]
fn each_reply_to_a_missing_mail_costs_the_same() {
    let steps = |replies: i64| {
        let mail = Mail::new();
        for id in 1..=replies {
            let named = name(&format!("reply{id}@x"), "bob@example.org", DATE);
            let sql = "INSERT INTO messages (id, message_id, name, thread_id, date, from_addr, from_name, to_addr, cc_addr, subject, size)
                       VALUES (?1, ?2, ?2, ?1, 0, '', '', '', '', '', 0)";
            mail.conn.execute(sql, rusqlite::params![id, named]).expect("insert");
        }
        sqlite_steps(&mail.conn, || {
            for id in 1..=replies {
                resolve_incremental_thread(&mail.conn, id, &format!("reply{id}@x"), &["gone@x".to_owned()], &[]).expect("thread");
            }
        })
    };
    let (some, twice) = (steps(200), steps(400));
    println!("SQLite steps: {some} for 200 replies, {twice} for 400");
    assert!(twice * 2 < some * 5, "{some} steps for 200 replies, {twice} for 400");
}

/// Two mails with one Message-ID: the filter learns from the one that is spam.
#[test]
fn training_reads_the_mail_that_is_spam() {
    let mut mail = Mail::new();
    mail.put("A/1", "one@x", "ann", "", "annword");
    mail.put("A/2", "one@x", "eve", "", "eveword");
    mail.index();
    let eve = mail.id(&name("one@x", "eve@example.org", DATE));
    retrain_messages(&mut mail.conn, &[eve], SpamClass::Spam).expect("train");
    assert!(mail.spam("eveword") > 0 && mail.spam("annword") == 0);
}

/// The index as the build from before names had it: one row for each
/// Message-ID, which the file indexed first made, and all its files.
fn index_of_before(mail: &mut Mail) {
    mail.conn
        .execute_batch(
            "UPDATE files SET sorted = 0, message_id = (SELECT MIN(b.id) FROM messages a JOIN messages b
                 ON substr(a.name, 1, instr(a.name, '~')) = substr(b.name, 1, instr(b.name, '~')) WHERE a.id = files.message_id);
             DELETE FROM tags WHERE message_id NOT IN (SELECT message_id FROM files);
             DELETE FROM message_refs WHERE message_id NOT IN (SELECT message_id FROM files);
             DELETE FROM fts WHERE rowid NOT IN (SELECT message_id FROM files);
             DELETE FROM messages WHERE id NOT IN (SELECT message_id FROM files);",
        )
        .expect("undo");
    rebuild_all_threads_in(&mail.conn).expect("threads");
    mail.conn.execute("UPDATE messages SET name = NULL", []).expect("unname");
}

/// Of each mail its name's Message-ID and sender, tags and files.
fn mails(mail: &Mail) -> Vec<(String, String, String, i64)> {
    let mut stmt = mail
        .conn
        .prepare(
            "SELECT substr(name, 1, instr(name, '~') - 1), from_addr,
                    COALESCE((SELECT group_concat(tag, ' ' ORDER BY tag) FROM tags WHERE message_id = m.id), ''),
                    (SELECT COUNT(*) FROM files WHERE message_id = m.id AND sorted = 1)
             FROM messages m ORDER BY 1, 2",
        )
        .expect("sql");
    stmt.query_map([], |r| r.try_into()).expect("rows").collect::<Result<_, _>>().expect("row")
}

/// Everything in the index but what rows are numbered.
fn all(mail: &Mail) -> Vec<String> {
    let mut stmt = mail
        .conn
        .prepare(
            "SELECT m.name || '|' || m.from_addr || '|' || m.subject || '|' || m.date || '|' || m.excluded_mask || '|' || first.name
                 || '|' || (SELECT group_concat(path, ' ' ORDER BY path) FROM files WHERE message_id = m.id)
                 || '|' || COALESCE((SELECT group_concat(tag, ' ' ORDER BY tag) FROM tags WHERE message_id = m.id), '')
                 || '|' || t.total || ' ' || t.unread || ' ' || t.tags || ' ' || t.authors || ' ' || t.visible
             FROM messages m JOIN threads t ON t.id = m.thread_id JOIN messages first ON first.id = m.thread_id ORDER BY 1",
        )
        .expect("sql");
    stmt.query_map([], |r| r.get(0)).expect("rows").collect::<Result<_, _>>().expect("row")
}

fn mixed() -> Mail {
    let mut mail = Mail::new();
    mail.put("A/1", "copied@x", "ann", "", "text");
    mail.put("B/1", "copied@x", "ann", "", "text");
    mail.put("A/2", "two@x", "ann", "", "annword");
    mail.put("B/2", "two@x", "eve", "", "eveword");
    mail.put("C/2", "two@x", "eve", "", "eveword");
    mail.put("A/3", "reply@x", "bob", "In-Reply-To: <two@x>\r\n", "text");
    mail.put("A/4", "gone@x", "ann", "", "text");
    mail.put("A/5", "undated@x", "ann", "", "text");
    for (file, date) in [("A/3", "Fri, 04 Dec 2026"), ("A/5", "some day")] {
        let dated = std::fs::read_to_string(mail.file(file)).expect("read").replace("Thu, 03 Dec 2026", date);
        std::fs::write(mail.file(file), dated).expect("write");
    }
    mail.index();
    mail
}

#[test]
fn an_index_from_before_names_becomes_what_one_made_anew_is() {
    let mut mail = mixed();
    let made = all(&mail);
    index_of_before(&mut mail);
    let mail = mail.open_again();
    assert_eq!(all(&mail), made);
    let changes = mail.conn.total_changes();
    let mail = mail.open_again();
    assert_eq!((all(&mail), changes > 0), (made, true));
}

/// Each keeps the tags the row had, for no one can tell whose they were: a
/// mail is not taken out of the trash, nor one lost from a search.
#[test]
fn mails_that_were_one_row_keep_its_tags() {
    let mut mail = mixed();
    index_of_before(&mut mail);
    mail.conn
        .execute("INSERT INTO tags SELECT id, 'mine' FROM messages WHERE message_id IN ('two@x', 'gone@x', 'undated@x', 'copied@x')", [])
        .expect("tag");
    // Its name comes from what the index has.
    std::fs::remove_file(mail.file("A/4")).expect("remove");
    let mail = mail.open_again();
    let row = |id: &str, who: &str, tags: &str, files: i64| (id.to_owned(), format!("{who}@example.org"), tags.to_owned(), files);
    assert_eq!(
        mails(&mail),
        [
            row("copied@x", "ann", "mine", 2),
            row("gone@x", "ann", "mine", 0),
            row("reply@x", "bob", "", 1),
            row("two@x", "ann", "mine", 1),
            row("two@x", "eve", "mine", 2),
            row("undated@x", "ann", "mine", 1),
        ]
    );
    let undated: String = mail.conn.query_row("SELECT name FROM messages WHERE from_addr LIKE 'ann%' AND name LIKE 'undated%'", [], |r| r.get(0)).expect("name");
    assert_eq!(undated, name("undated@x", "ann@example.org", None), "its date is not its file's");
}

/// A build from before knows a mail that was split off by its file alone: it
/// drops the row of one that was renamed, and makes another when no mail has
/// the plain Message-ID.  Its tags come back also then.
#[test]
fn a_mail_a_build_from_before_took_for_new_has_its_tags_again() {
    let mut mail = mixed();
    index_of_before(&mut mail);
    let mut mail = mail.open_again();
    let (id, who): (i64, String) = mail.conn.query_row("SELECT id, from_addr FROM messages WHERE message_id LIKE ' two@x~%'", [], |r| r.try_into()).expect("split off");
    let (own, others): (_, &[_]) = if who == "ann@example.org" { ("A/2", &["B/2", "C/2"]) } else { ("B/2", &["A/2"]) };
    if who == "eve@example.org" {
        mail.remove("C/2");
    }
    for other in others {
        mail.remove(other);
    }
    mail.index();
    mail.conn.execute("INSERT INTO tags VALUES (?1, 'mine')", [id]).expect("tag");
    // As that build does.
    for (table, column) in [("files", "message_id"), ("tags", "message_id"), ("fts", "rowid"), ("messages", "id")] {
        mail.conn.execute(&format!("DELETE FROM {table} WHERE {column} = ?1"), [id]).expect("drop");
    }
    std::fs::rename(mail.file(own), mail.file(own).with_file_name("2:2,FS")).expect("rename");
    mail.index();
    let anew = mail.conn.execute_batch("UPDATE files SET sorted = 0 WHERE path LIKE '%/2:2,FS'; UPDATE messages SET name = NULL WHERE message_id = 'two@x'");
    anew.expect("unname");
    let mail = mail.open_again();
    assert!(mails(&mail).contains(&("two@x".to_owned(), who, "flagged mine".to_owned(), 1)), "{:?}", mails(&mail));
}

/// All of it is done or nothing, and the next start does what is left.
#[test]
fn an_upgrade_that_breaks_off_changed_nothing() {
    let mut mail = mixed();
    let made = all(&mail);
    index_of_before(&mut mail);
    let count = "SELECT COUNT(*) FROM messages WHERE name IS NOT NULL";
    mail.conn.execute_batch("CREATE TRIGGER broken BEFORE INSERT ON messages BEGIN SELECT RAISE(ABORT, 'broken'); END").expect("trigger");
    let path = mail.dir.path().join("index.sqlite");
    assert!(open_writer(&path).is_err());
    assert_eq!(mail.conn.query_row(count, [], |r| r.get::<_, i64>(0)).expect("count"), 0);
    mail.conn.execute_batch("DROP TRIGGER broken").expect("drop");
    let mail = mail.open_again();
    rebuild_all_threads_in(&mail.conn).expect("threads");
    assert_eq!(all(&mail), made);
}

/// A file that cannot be read then is told apart once it can be.
#[test]
fn a_file_that_cannot_be_read_waits_for_the_next_start() {
    use std::os::unix::fs::PermissionsExt;
    let mut mail = mixed();
    index_of_before(&mut mail);
    // The row is of the one whose file was indexed first; the other's cannot be read.
    let row: String = mail.conn.query_row("SELECT from_addr FROM messages WHERE message_id = 'two@x'", [], |r| r.get(0)).expect("row");
    let (file, other) = if row == "ann@example.org" { ("B/2", "eve@example.org") } else { ("A/2", "ann@example.org") };
    let set = |mode| std::fs::set_permissions(mail.file(file), std::fs::Permissions::from_mode(mode)).expect("chmod");
    set(0o000);
    let conn = open_writer(&mail.dir.path().join("index.sqlite")).expect("open");
    let of = |conn: &Connection| -> String {
        conn.query_row("SELECT from_addr FROM messages WHERE id = (SELECT message_id FROM files WHERE path = ?1)", [mail.file(file).to_string_lossy()], |r| r.get(0)).expect("row")
    };
    assert_eq!(of(&conn), row);
    drop(conn);
    set(0o644);
    let conn = open_writer(&mail.dir.path().join("index.sqlite")).expect("open");
    assert_eq!(of(&conn), other);
}

/// Copies of a mail can differ in all else, as one a mailing list sent does.
#[test]
fn a_mail_is_known_by_a_file_it_still_has() {
    for (first, last) in [("A/1", "B/1"), ("B/1", "A/1")] {
        let mut mail = Mail::new();
        mail.put(first, "one@x", "ann", "In-Reply-To: <old@x>\r\nTo: old@example.org\r\n", "oldword");
        mail.index();
        mail.put(last, "one@x", "ann", "In-Reply-To: <new@x>\r\nTo: new@example.org\r\n", "newword and more");
        mail.put("C/1", "two@x", "bob", "In-Reply-To: <one@x>\r\n", "text");
        mail.put("C/2", "three@x", "cid", "In-Reply-To: <new@x>\r\n", "text");
        mail.index();
        mail.conn.execute("INSERT INTO tags SELECT id, 'mine' FROM messages WHERE message_id = 'one@x'", []).expect("tag");
        mail.remove(first);
        mail.index();
        let found = |word: &str| -> i64 { mail.conn.query_row("SELECT COUNT(*) FROM fts WHERE fts MATCH ?1", [word], |r| r.get(0)).expect("fts") };
        assert_eq!((found("oldword"), found("newword")), (0, 1), "{first}");
        let row: (String, String) = mail
            .conn
            .query_row("SELECT to_addr, (SELECT group_concat(tag, ' ' ORDER BY tag) FROM tags WHERE message_id = m.id) FROM messages m WHERE message_id = 'one@x'", [], |r| r.try_into())
            .expect("row");
        assert_eq!(row, ("new@example.org".to_owned(), "mine".to_owned()));
        let (threads, missing) = mail.threads();
        assert_eq!(missing, ["new@x"]);
        assert!(threads.iter().all(|(_, thread)| *thread == threads[0].1), "{threads:?}");
    }
}

/// What an index says of mail and threads, but for what rows are numbered.
fn known(conn: &Connection) -> (Vec<String>, Vec<String>) {
    let list = |sql: &str| conn.prepare(sql).expect("sql").query_map([], |r| r.get(0)).expect("rows").collect::<Result<_, _>>().expect("row");
    (
        list("SELECT m.name || '|' || m.from_addr || '|' || m.subject || '|' || m.date || '|' || m.in_reply_to || '|' || m.references_ids
                  || '|' || (SELECT group_concat(path, ' ' ORDER BY path) FROM files WHERE message_id = m.id AND sorted = 1)
                  || '|' || (SELECT group_concat(name, ' ' ORDER BY name) FROM messages WHERE thread_id = m.thread_id)
                  || '|' || (SELECT total FROM threads WHERE id = m.thread_id)
              FROM messages m ORDER BY 1"),
        list("SELECT DISTINCT ref_mid FROM message_refs ORDER BY 1"),
    )
}

/// The same of an index made anew of the files there are.
fn known_anew(mail: &Mail) -> (Vec<String>, Vec<String>) {
    let conn = open_writer(&mail.dir.path().join("anew.sqlite")).expect("open");
    let mut anew = Mail { dir: tempfile::tempdir().expect("tempdir"), conn };
    anew.index_of(&mail.dir.path().join("Mail"));
    for suffix in ["", "-wal", "-shm"] {
        let _ = std::fs::remove_file(mail.dir.path().join(format!("anew.sqlite{suffix}")));
    }
    known(&anew.conn)
}

/// Write the file `name` as it is, dated `mtime`.
fn write(mail: &Mail, name: &str, text: &str, mtime: u64) {
    let file = mail.file(name);
    std::fs::create_dir_all(file.parent().expect("parent")).expect("mkdir");
    std::fs::write(&file, text).expect("write");
    touch(&file, mtime);
}

fn touch(file: &std::path::Path, mtime: u64) {
    let time = std::time::UNIX_EPOCH + std::time::Duration::from_secs(mtime);
    std::fs::File::open(file).expect("open").set_modified(time).expect("date");
}

const DATED: &str = "Date: Thu, 03 Dec 2026 10:00:00 +0000\r\n";

/// Have `file`, which the index has, dated `mtime` on disk and as the build
/// from before found it then.
fn dated_anew(mail: &Mail, name: &str, mtime: u64) {
    touch(&mail.file(name), mtime);
    mail.conn
        .execute(&format!("UPDATE files SET mtime = {mtime} WHERE path = ?1"), [mail.file(name).to_string_lossy()])
        .expect("mtime");
}

/// Mails a row can be wrong about: each file says what mail it is.
#[test]
fn an_upgraded_index_knows_what_one_made_anew_does() {
    let mut mail = mixed();
    // An address with a comma or a space in it, and names that look like one.
    let senders = [
        "ann@bank.example",
        "\"ann@bank.example,\" <\"a b\"@evil.example>",
        "\"x <ann@bank.example>, y\" <\"c d\"@evil.example>",
        "\"Doe, Ann\" <ann@bank.example>, bob@bank.example",
    ];
    for (n, from) in senders.iter().enumerate() {
        write(&mail, &format!("A/1{n}"), &format!("Message-ID: <who@x>\r\nFrom: {from}\r\n{DATED}Subject: {n}\r\n\r\ntext\r\n"), 1000);
    }
    // One split off is in another's thread, and names an author as a parent.
    mail.put("A/20", "root@x", "ann", "", "text");
    mail.put("A/21", "split@x", "ann", "", "text");
    mail.put("B/21", "split@x", "eve", "In-Reply-To: <root@x>\r\nReferences: <bob@example.org> <nowhere@x>\r\n", "text");
    mail.put("C/21", "split@x", "cid", "In-Reply-To: <later@x>\r\n", "text");
    mail.put("A/22", "later@x", "bob", "", "text");
    // No date, and a file that is not the one indexed first.
    write(&mail, "A/30", "Message-ID: <undated2@x>\r\nFrom: ann@example.org\r\nSubject: S\r\n\r\ntext\r\n", 1000);
    // Of one size, the first of which goes.
    write(&mail, "A/31", &format!("Message-ID: <same@x>\r\nFrom: ann@example.org\r\n{DATED}Subject: AAA\r\n\r\ntext\r\n"), 1000);
    write(&mail, "B/31", &format!("Message-ID: <same@x>\r\nFrom: eve@example.org\r\n{DATED}Subject: EEE\r\n\r\ntext\r\n"), 1000);
    // A copy with other links than the one that goes.
    mail.put("A/32", "copy@x", "ann", "In-Reply-To: <gone@x>\r\n", "text");
    mail.put("B/32", "copy@x", "ann", "In-Reply-To: <root@x>\r\n", "text and a footer");
    write(&mail, "A/33", "From: ann@example.org\r\nSubject: no ID\r\n\r\ntext\r\n", 1000);
    mail.index();
    index_of_before(&mut mail);
    dated_anew(&mail, "A/30", 2000);
    for name in ["A/31", "A/32"] {
        mail.conn.execute("DELETE FROM files WHERE path = ?1", [mail.file(name).to_string_lossy()]).expect("forget");
        mail.remove(name);
    }
    let mut mail = mail.open_again();
    let is = known(&mail.conn);
    assert_eq!(is, known_anew(&mail));
    mail.index();
    assert_eq!(known(&mail.conn), is);
}

/// Another program renames the file: it is the mail it was.
#[test]
fn mail_keeps_its_tags_when_its_file_is_renamed_after_an_upgrade() {
    let text = "Message-ID: <undated@x>\r\nFrom: \"Doe, Ann\" <ann@example.org>\r\nSubject: S\r\n\r\ntext\r\n";
    for renamed in ["after", "before", "before, and another mail comes"] {
        let mut mail = Mail::new();
        write(&mail, "A/1", text, 1000);
        mail.index();
        index_of_before(&mut mail);
        dated_anew(&mail, "A/1", 2000);
        mail.conn.execute_batch("INSERT INTO tags SELECT id, 'mine' FROM messages").expect("tag");
        let rename = |mail: &Mail| std::fs::rename(mail.file("A/1"), mail.file("A/1").with_file_name("1:2,FS")).expect("rename");
        if renamed != "after" {
            rename(&mail);
        }
        let mut mail = mail.open_again();
        if renamed == "after" {
            rename(&mail);
        } else if renamed != "before" {
            write(&mail, "B/1", &text.replace("ann@", "eve@"), 1000);
        }
        mail.index();
        let ann: Vec<_> = mails(&mail).into_iter().filter(|(_, from, ..)| from.contains("ann@")).map(|(_, _, tags, _)| tags).collect();
        assert_eq!(ann, ["flagged mine"], "{renamed}");
        assert_eq!(mails(&mail).iter().filter(|(_, from, tags, _)| from.contains("eve@") && tags.contains("mine")).count(), 0);
    }
}

/// A build from before gives a copy a row of its own when no mail has the
/// plain Message-ID.  Whether its file can be read or not, each row has a name.
#[test]
fn no_row_is_left_without_a_name() {
    use std::os::unix::fs::PermissionsExt;
    for from in ["eve@example.org", "\"Doe, Eve\" <eve@example.org>"] {
        for unreadable in ["", "gone", "locked"] {
            let mut mail = Mail::new();
            let text = format!("Message-ID: <one@x>\r\nFrom: {from}\r\n{DATED}Subject: S\r\n\r\ntext\r\n");
            write(&mail, "A/1", &text, 1000);
            write(&mail, "C/1", &text, 1000);
            mail.index();
            let copy = mail.file("C/1");
            mail.conn
                .execute_batch(
                    "UPDATE messages SET message_id = ' ' || name;
                     INSERT INTO messages (id, message_id, thread_id, date, from_addr, from_name, to_addr, cc_addr, subject, size)
                         SELECT 9, 'one@x', 9, date, from_addr, from_name, to_addr, cc_addr, subject, size FROM messages;
                     UPDATE files SET message_id = 9, sorted = 0 WHERE path LIKE '%/C/%';
                     INSERT INTO tags VALUES (9, 'unread'), (9, 'later'), (1, 'mine')",
                )
                .expect("as before");
            match unreadable {
                "gone" => std::fs::remove_file(&copy).expect("remove"),
                "locked" => std::fs::set_permissions(&copy, std::fs::Permissions::from_mode(0o000)).expect("chmod"),
                _ => {}
            }
            let mail = mail.open_again();
            let nameless: i64 = mail.conn.query_row("SELECT COUNT(*) FROM messages WHERE name IS NULL", [], |r| r.get(0)).expect("count");
            assert_eq!(nameless, 0, "{from} {unreadable}");
            if unreadable != "gone" {
                std::fs::set_permissions(&copy, std::fs::Permissions::from_mode(0o644)).expect("chmod");
                let mail = mail.open_again();
                let row = mails(&mail);
                assert_eq!(row.len(), 1, "{row:?}");
                assert_eq!((row[0].2.as_str(), row[0].3), ("later mine", 2), "{from} {unreadable}");
            }
        }
    }
}

/// The tags of a row go to each mail that was in it; what flags say is as
/// each one's file has it, unless the files agree and the row says otherwise.
#[test]
fn mails_that_were_one_row_are_not_tagged_as_each_other() {
    for (tags, ann, eve, folder, anns, eves) in [
        // Tagged in the index alone.
        ("deleted flagged mine", "S", "S", "B", "deleted flagged mine", "deleted flagged mine"),
        ("flagged mine unread", "S", "", "old-archive", "flagged mine unread", "flagged mine unread"),
        // One of the two was thrown away, flagged or read.
        ("deleted mine", "S", "ST", "B", "mine", "deleted mine"),
        ("mine", "S", "ST", "B", "mine", "deleted mine"),
        ("inbox mine unread", "FS", "", "B", "flagged inbox mine", "inbox mine unread"),
    ] {
        let mut mail = Mail::new();
        for (who, folder, flags) in [("ann", "A", ann), ("eve", folder, eve)] {
            mail.put(&format!("{folder}/1"), "one@x", who, "", "text");
            let file = mail.file(&format!("{folder}/1"));
            std::fs::rename(&file, file.with_file_name(format!("1:2,{flags}"))).expect("flags");
        }
        mail.index();
        index_of_before(&mut mail);
        mail.conn.execute("DELETE FROM tags", []).expect("untag");
        for tag in tags.split(' ') {
            mail.conn.execute("INSERT INTO tags SELECT id, ?1 FROM messages", [tag]).expect("tag");
        }
        let mail = mail.open_again();
        let said: Vec<_> = mails(&mail).into_iter().map(|(_, _, tags, _)| tags).collect();
        assert_eq!(said, [anns, eves], "{tags}: {ann}, {eve} in {folder}");
    }
}

/// A mail's files decide a flag when they agree on it, and else its row does.
#[test]
fn files_of_one_mail_that_disagree_leave_a_flag_as_it_was() {
    let mut mail = Mail::new();
    for (who, folder, flags) in [("ann", "A", "S"), ("ann", "B", "FST"), ("eve", "C", "S")] {
        mail.put(&format!("{folder}/1"), "one@x", who, "", "text");
        let file = mail.file(&format!("{folder}/1"));
        std::fs::rename(&file, file.with_file_name(format!("1:2,{flags}"))).expect("flags");
    }
    mail.index();
    index_of_before(&mut mail);
    mail.conn
        .execute_batch("DELETE FROM tags; INSERT INTO tags SELECT m.id, t.value FROM messages m, json_each('[\"deleted\", \"flagged\", \"mine\"]') t")
        .expect("tag");
    let mail = mail.open_again();
    let said: Vec<_> = mails(&mail).into_iter().map(|(_, _, tags, _)| tags).collect();
    assert_eq!(said, ["deleted flagged mine", "mine"]);
}

/// A build from before makes a row for a copy of a mail that was split off,
/// and a reply is put with that one: both are in the mail's own thread again.
#[test]
fn a_reply_to_a_copy_goes_to_the_thread_of_its_mail() {
    let mut mail = Mail::new();
    mail.put("A/1", "dup@x", "ann", "", "text");
    mail.index();
    mail.put("B/1", "dup@x", "eve", "", "text");
    mail.index();
    mail.remove("A/1");
    mail.index();
    mail.put("C/1", "dup@x", "eve", "", "text");
    mail.put("C/2", "reply@x", "bob", "In-Reply-To: <dup@x>\r\n", "text");
    mail.index();
    mail.conn
        .execute_batch(
            "INSERT INTO messages (id, message_id, thread_id, date, from_addr, from_name, to_addr, cc_addr, subject, size)
                 SELECT 9, 'dup@x', 9, date, from_addr, from_name, to_addr, cc_addr, subject, size FROM messages WHERE from_addr LIKE 'eve%';
             UPDATE files SET message_id = 9 WHERE path LIKE '%/C/cur/1:%';
             UPDATE messages SET thread_id = 9, name = NULL WHERE message_id = 'reply@x';
             UPDATE files SET sorted = 0 WHERE path LIKE '%/C/%'",
        )
        .expect("as before");
    let mail = mail.open_again();
    assert_eq!(known(&mail.conn), known_anew(&mail));
}

/// What is kept of a dropped row is for the build from before to have done.
#[test]
fn mail_this_build_drops_leaves_no_tags_behind() {
    let mut mail = mixed();
    let split: i64 = mail.conn.query_row("SELECT COUNT(*) FROM messages WHERE message_id LIKE ' two@x~%'", [], |r| r.get(0)).expect("count");
    assert_eq!(split, 1);
    for file in ["A/2", "B/2", "C/2"] {
        mail.remove(file);
    }
    mail.index();
    let left: i64 = mail.conn.query_row("SELECT COUNT(*) FROM left_tags", [], |r| r.get(0)).expect("count");
    assert_eq!(left, 0);
}

/// A build from before put a copy of a mail in another's row, or dropped the
/// row of one without tags and did so with all: it takes none of that other's.
#[test]
fn a_mail_that_had_its_own_row_keeps_its_own_tags() {
    for dropped in [false, true] {
        let mut mail = Mail::new();
        mail.put("A/1", "one@x", "ann", "", "text");
        mail.index();
        mail.put("B/1", "one@x", "eve", "", "text");
        mail.put("C/1", "one@x", "eve", "", "text");
        mail.index();
        mail.conn.execute_batch("DELETE FROM tags; INSERT INTO tags SELECT id, 'deleted' FROM messages WHERE from_addr LIKE 'ann%'").expect("tag");
        let lost = if dropped { "%" } else { "%/C/%" };
        mail.conn
            .execute_batch(&format!(
                "CREATE TEMP TABLE was AS SELECT * FROM files WHERE path LIKE '{lost}' AND path NOT LIKE '%/A/%';
                 DELETE FROM files WHERE path IN (SELECT path FROM was);
                 DELETE FROM messages WHERE id NOT IN (SELECT message_id FROM files);
                 INSERT INTO files (path, message_id, folder, mtime, size)
                     SELECT path, (SELECT id FROM messages WHERE from_addr LIKE 'ann%'), folder, mtime, size FROM was"
            ))
            .expect("as before");
        let mail = mail.open_again();
        let row = |who: &str, tags: &str, files: i64| ("one@x".to_owned(), format!("{who}@example.org"), tags.to_owned(), files);
        assert_eq!(mails(&mail), [row("ann", "deleted", 1), row("eve", "", 2)], "{dropped}");
    }
}

/// Nothing is written to an index that is as it should be.
#[test]
fn a_start_with_nothing_to_do_waits_for_no_one() {
    let mail = mixed();
    let writer = Connection::open(mail.dir.path().join("index.sqlite")).expect("open");
    writer.execute_batch("BEGIN IMMEDIATE").expect("hold");
    drop(open_writer(&mail.dir.path().join("index.sqlite")).expect("open"));
    let plan: String = writer.query_row("EXPLAIN QUERY PLAN SELECT message_id FROM files WHERE sorted = 0", [], |r| r.get(3)).expect("plan");
    assert!(plan.contains("INDEX"), "{plan}");
}

/// Every kind of answer says how to find the row a mail's thread is now, also
/// by a mail that is not the thread's first.
#[test]
fn a_search_finds_the_thread_of_a_name() {
    let mut mail = Mail::new();
    mail.put("A/1", "other@x", "eve", "", "text");
    mail.put("A/2", "start@x", "ann", "", "text");
    mail.put("A/3", "reply@x", "bob", "In-Reply-To: <start@x>\r\n", "text");
    mail.index();
    mail.conn.execute_batch("INSERT INTO tags SELECT id, 'held' FROM messages").expect("tag");
    rebuild_all_threads_in(&mail.conn).expect("threads");
    let thread: i64 = mail.conn.query_row("SELECT thread_id FROM messages WHERE message_id = 'start@x'", [], |r| r.get(0)).expect("thread");
    let index = crate::support::loaded(&mail.conn);
    for query in ["*", "tag:held", "from:bob"] {
        let clock = Clock { now: 1_796_300_000, utc_offset: 0 };
        let found = execute_search(&mut mail.conn, &index, query, clock, 1, None).expect("search");
        for id in ["start@x", "reply@x"] {
            let name: String = mail.conn.query_row("SELECT name FROM messages WHERE message_id = ?", [id], |r| r.get(0)).expect("name");
            let sql = format!("SELECT id FROM {} WHERE id = ({})", found.from, found.thread);
            assert_eq!(mail.conn.query_row(&sql, [name], |r| r.get::<_, i64>(0)), Ok(thread), "{query} {id}");
        }
    }
}
