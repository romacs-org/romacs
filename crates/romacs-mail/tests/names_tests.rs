//! The mails an index has: each its own row, also in an index from before
//! names, and nothing kept of one that went.

use romacs_mail::db::index::index_maildir;
use romacs_mail::db::name::name;
use romacs_mail::db::schema::open_writer;
use romacs_mail::db::threads::rebuild_all_threads;
use romacs_mail::model::MailConfig;
use romacs_mail::spam::{SpamClass, retrain_messages};
use rusqlite::Connection;
use std::path::PathBuf;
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
        let root = self.dir.path().join("Mail").to_string_lossy().into_owned();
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
        rebuild_all_threads(&mut mail.conn).expect("rebuild");
        assert_eq!(is, mail.threads(), "{parent} {child}");
        assert_eq!(is.1, ["elder@x", "parent@x"]);

        mail.put("C/4", "late@x", "dan", &to("parent@x"), "text");
        mail.put("C/5", "elder@x", "eli", "", "text");
        mail.index();
        let is = mail.threads();
        rebuild_all_threads(&mut mail.conn).expect("rebuild");
        assert_eq!(is.0, mail.threads().0, "{parent} {child}");
        assert_eq!(is.0[1].1, is.0[2].1, "late with second: {is:?}");
    }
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
                 ON substr(a.name, 1, length(a.name) - 21) = substr(b.name, 1, length(b.name) - 21) WHERE a.id = files.message_id);
             DELETE FROM tags WHERE message_id NOT IN (SELECT message_id FROM files);
             DELETE FROM message_refs WHERE message_id NOT IN (SELECT message_id FROM files);
             DELETE FROM fts WHERE rowid NOT IN (SELECT message_id FROM files);
             DELETE FROM messages WHERE id NOT IN (SELECT message_id FROM files);",
        )
        .expect("undo");
    rebuild_all_threads(&mut mail.conn).expect("threads");
    mail.conn.execute("UPDATE messages SET name = NULL", []).expect("unname");
}

/// Of each mail its name's Message-ID and sender, tags and files.
fn mails(mail: &Mail) -> Vec<(String, String, String, i64)> {
    let mut stmt = mail
        .conn
        .prepare(
            "SELECT substr(name, 1, length(name) - 21), from_addr,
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
            row("gone@x", "ann", "mine", 1),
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
    let mut mail = mail.open_again();
    rebuild_all_threads(&mut mail.conn).expect("threads");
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
