//! Names for the mails of an index from before names, whose rows can hold
//! files of different mails.  A row that a build from before adds has no name
//! and a file it adds is not `sorted`, so this also puts right an index that
//! was used with one in between.
//!
//! What a mail is comes from its file, never from what the index has: a row
//! keeps the files of the mail it was made from, and each other file goes in
//! anew, as one that arrives does.

use crate::db::files::{par_map, read_headers};
use crate::db::index::{
    IndexStats, ParsedFile, Tagger, forget_message, insert_file_row, insert_incremental_file, insert_new, mail_named,
    parse_one_file,
};
use crate::db::name::{mails_with_id, message_id, name};
use crate::db::tags::{FLAGS, update_message_excluded_mask};
use crate::db::threads::{refresh_one_thread, regroup_threads};
use crate::maildir::{indexer_tags, is_archive_export_folder, split_maildir_info, tags_from_maildir_flags};
use crate::mime::{headers_for_index, senders_of_stored};
use crate::model::{MailConfig, MailError};
use rusqlite::{Connection, TransactionBehavior, params};
use rustc_hash::FxHashSet;
use std::path::Path;

/// Rows held at once: an index can have a million.
const BATCH: usize = 4096;

/// Tags mail gets as it comes, which say nothing of what a user did.
const ARRIVED: [&str; 2] = ["inbox", "unread"];

/// A build from before takes a renamed file of a mail for one of the mail that
/// has the plain Message-ID, and drops the row left without files.  What tags
/// that row had is kept here, by name, for this build to give them back; an
/// empty one says that it had no other.
const LEFT_TAGS: &str = "
CREATE TABLE IF NOT EXISTS left_tags (name TEXT NOT NULL, tag TEXT NOT NULL);
CREATE TRIGGER IF NOT EXISTS keep_left_tags AFTER DELETE ON files
WHEN NOT EXISTS (SELECT 1 FROM files WHERE message_id = OLD.message_id)
BEGIN
    INSERT INTO left_tags SELECT m.name, '' FROM messages m WHERE m.id = OLD.message_id AND m.message_id LIKE ' %'
    UNION SELECT m.name, t.tag FROM messages m JOIN tags t ON t.message_id = m.id
    WHERE m.id = OLD.message_id AND m.message_id LIKE ' %';
END;
";

/// Files not known to be of the mail whose row has them, for a start with
/// none to find that at once.
pub const UNSORTED_INDEX: &str = "CREATE INDEX IF NOT EXISTS idx_files_unsorted ON files (message_id) WHERE sorted = 0";

/// Add what an index from before names lacks.  Builds from then leave it empty.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn add_columns(conn: &Connection) -> Result<(), MailError> {
    for (table, column, kind) in [("messages", "name", "TEXT"), ("files", "sorted", "INTEGER NOT NULL DEFAULT 0")] {
        if !has_column(conn, table, column)? {
            conn.execute_batch(&format!("ALTER TABLE {table} ADD COLUMN {column} {kind}"))?;
        }
    }
    conn.execute_batch(LEFT_TAGS)?;
    Ok(())
}

pub(super) fn has_column(conn: &Connection, table: &str, column: &str) -> Result<bool, MailError> {
    Ok(conn.prepare("SELECT 1 FROM pragma_table_info(?1) WHERE name = ?2")?.exists([table, column])?)
}

/// A row without a name, or with files not known to be of its mail.
struct Row {
    id: i64,
    thread: i64,
    message_id: String,
    name: Option<String>,
    from: String,
    date: i64,
    files: Vec<File>,
    /// Whether the file it was made from is gone, by its size.
    stale: bool,
}

#[derive(serde::Deserialize)]
struct File {
    folder: String,
    path: String,
    mtime: i64,
    sorted: u8,
}

/// Which mail a file is, and what of it dates and heads a row.
#[derive(Clone)]
struct Mail {
    name: String,
    from: String,
    date: Option<i64>,
}

impl Row {
    /// The name of the mail this row was made from, or nothing when that has
    /// no file.  `mails` are those of its files, none for one that cannot be
    /// read, which can then be it.  The name it has can be from before that
    /// file could be read.
    fn own(&self, mails: &[Option<Mail>]) -> Option<String> {
        let id = self.name.as_deref().and_then(message_id).unwrap_or(&self.message_id);
        let read: Vec<_> = self.files.iter().zip(mails).filter_map(|(file, mail)| Some((file, mail.as_ref()?))).collect();
        let made = |(file, mail): &&(&File, &Mail)| {
            mail.from == self.from && mail.date.unwrap_or(file.mtime) == self.date && message_id(&mail.name) == Some(id)
        };
        let named = read.iter().find(|(_, mail)| self.name.as_ref() == Some(&mail.name));
        if !self.stale && let Some((_, mail)) = named.or_else(|| read.iter().find(made)) {
            return Some(mail.name.clone());
        }
        let unread = mails.iter().any(Option::is_none);
        unread.then(|| self.name.clone().unwrap_or_else(|| name(&self.message_id, &senders_of_stored(&self.from), Some(self.date))))
    }
}

/// Name every mail that has no name, and give different mails in one row a
/// row each, all in one transaction, or do nothing when all is so.
/// A file that cannot be read stays where it is, for the next start to try.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn name_mails(conn: &mut Connection) -> Result<(), MailError> {
    if unsorted(conn, "LIMIT 1")?.is_empty() {
        return Ok(());
    }
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let mut several = Vec::new();
    for batch in unsorted(&tx, "")?.chunks(BATCH) {
        let rows = rows(&tx, batch)?;
        for (row, mails) in rows.iter().zip(par_map(&rows, |row| row.files.iter().map(|file| read(&file.path)).collect::<Vec<_>>())) {
            if !name_row(&tx, row, &mails)? {
                several.push(row.id);
            }
        }
    }
    let mut threads = Vec::new();
    for batch in several.chunks(BATCH) {
        for row in rows(&tx, batch)? {
            separate(&tx, &row, &mut threads)?;
        }
    }
    for thread in regroup_threads(&tx, threads)? {
        refresh_one_thread(&tx, thread)?;
    }
    tx.execute("DELETE FROM left_tags", [])?;
    tx.commit()?;
    Ok(())
}

/// The numbers of the rows to name or sort, or some, by `limit`.
fn unsorted(conn: &Connection, limit: &str) -> Result<Vec<i64>, MailError> {
    let mut stmt = conn.prepare(&format!("SELECT id FROM messages WHERE name IS NULL UNION SELECT message_id FROM files WHERE sorted = 0 {limit}"))?;
    Ok(stmt.query_map([], |r| r.get(0))?.collect::<Result<_, _>>()?)
}

fn rows(conn: &Connection, ids: &[i64]) -> Result<Vec<Row>, MailError> {
    let mut stmt = conn.prepare_cached(
        "SELECT m.id, m.thread_id, m.message_id, m.name, m.from_addr, m.date,
                json_group_array(json_object('folder', f.folder, 'path', f.path, 'mtime', f.mtime, 'sorted', f.sorted) ORDER BY f.path)
                    FILTER (WHERE f.path IS NOT NULL),
                TOTAL(f.size = m.size) = 0
         FROM messages m LEFT JOIN files f ON f.message_id = m.id
         WHERE m.id IN (SELECT value FROM json_each(?1))
         GROUP BY m.id",
    )?;
    let rows = stmt.query_map([serde_json::to_string(ids)?], |r| {
        Ok(Row {
            id: r.get(0)?,
            thread: r.get(1)?,
            message_id: r.get(2)?,
            name: r.get(3)?,
            from: r.get(4)?,
            date: r.get(5)?,
            files: serde_json::from_str(&r.get::<_, String>(6)?).unwrap_or_default(),
            stale: r.get(7)?,
        })
    })?;
    Ok(rows.collect::<Result<_, _>>()?)
}

/// The mail in the file at `path`, as an index made anew has it.
fn read(path: &str) -> Option<Mail> {
    let said = headers_for_index(&read_headers(path)?);
    if said.message_id.is_empty() {
        // Its name is of the whole file.
        return parse_one_file("", Path::new(path)).as_ref().map(mail_of);
    }
    Some(Mail { name: name(&said.message_id, &said.senders, said.date), from: said.from_addr, date: said.date })
}

fn mail_of(item: &ParsedFile) -> Mail {
    Mail { name: item.name.clone(), from: item.parsed.from_addr.clone(), date: item.parsed.date }
}

/// Name `row`, and mark its files as sorted.  Whether that is all: a file can
/// be of another mail, another row the same mail, or tags be kept for it.
fn name_row(tx: &Connection, row: &Row, mails: &[Option<Mail>]) -> Result<bool, MailError> {
    let Some(own) = row.own(mails) else {
        return Ok(false);
    };
    if !take_name(tx, row, &own)? {
        return Ok(false);
    }
    let mut one = !tx.prepare_cached("SELECT 1 FROM left_tags WHERE name = ?1")?.exists([&own])?;
    for (file, mail) in row.files.iter().zip(mails) {
        match mail {
            Some(mail) if mail.name == own => {
                tx.prepare_cached("UPDATE files SET sorted = 1 WHERE path = ?1")?.execute([&file.path])?;
            }
            Some(_) => one = false,
            None => {}
        }
    }
    Ok(one)
}

/// Whether `row` has the name `own` now, for another row can have it.
fn take_name(tx: &Connection, row: &Row, own: &str) -> Result<bool, MailError> {
    if mail_named(tx, own)?.is_none() {
        tx.prepare_cached("UPDATE messages SET name = ?1 WHERE id = ?2")?.execute(params![own, row.id])?;
    }
    Ok(mail_named(tx, own)?.is_some_and(|(id, _)| id == row.id))
}

/// Leave to `row` its own mail and put each other among its files in anew.
/// What threads that changes is added to `threads`.
fn separate(tx: &Connection, row: &Row, threads: &mut Vec<i64>) -> Result<(), MailError> {
    let items: Vec<_> = row.files.iter().map(|file| parse_one_file(&file.folder, Path::new(&file.path))).collect();
    let own = row.own(&items.iter().map(|item| item.as_ref().map(mail_of)).collect::<Vec<_>>());
    let tags = tags_of(tx, row.id)?;
    let flags = flags_of(row, &items, own.as_deref());
    threads.push(row.thread);
    match &own {
        Some(name) if take_name(tx, row, name)? => {
            let left = left_tags(tx, name)?.map(|left| [left, by_user(&tags)].concat());
            tx.execute("DELETE FROM tags WHERE message_id = ?1", [row.id])?;
            add_tags(tx, row.id, &tags_for(name, &tags, &flags, left))?;
        }
        Some(name) => threads.extend(join(tx, row, name, &by_user(&tags))?),
        None => forget_message(tx, row.id)?,
    }
    let mut made: FxHashSet<String> = own.into_iter().collect();
    for mut item in items.into_iter().flatten() {
        match mail_named(tx, &item.name)? {
            Some((id, _)) if made.contains(&item.name) => insert_file_row(tx, &item, id)?,
            Some(_) => {
                let tagger = Tagger::new(&MailConfig::default(), indexer_tags);
                threads.extend(insert_incremental_file(tx, &mut item, &tagger, false, &mut IndexStats::default())?);
            }
            None => {
                let tags = tags_for(&item.name, &tags, &flags, left_tags(tx, &item.name)?);
                made.insert(item.name.clone());
                threads.extend(insert_new(tx, &mut item, &tags.iter().map(String::as_str).collect::<Vec<_>>())?);
            }
        }
    }
    Ok(())
}

/// Give what `row` has to the mail `name`, which has a row and is the same.
/// Returns that one's thread.
fn join(tx: &Connection, row: &Row, name: &str, tags: &[String]) -> Result<Option<i64>, MailError> {
    let Some((id, thread)) = mail_named(tx, name)? else {
        return Ok(None);
    };
    tx.execute("UPDATE files SET message_id = ?1 WHERE message_id = ?2", [id, row.id])?;
    add_tags(tx, id, tags)?;
    forget_message(tx, row.id)?;
    Ok(Some(thread))
}

/// Whose each file of a row is, by its mail's name, and the tags its Maildir
/// flags say.  Those of an export say what the mail was when it was exported,
/// so they are left out.
type FileFlags = Vec<(String, Vec<&'static str>)>;

fn flags_of(row: &Row, items: &[Option<ParsedFile>], own: Option<&str>) -> FileFlags {
    let managed = row.files.iter().zip(items).filter(|(file, _)| !is_archive_export_folder(&file.folder));
    let flags = managed.filter_map(|(file, item)| {
        let whose = item.as_ref().map(|item| item.name.as_str()).or(own)?;
        Some((whose.to_owned(), tags_from_maildir_flags(Path::new(&file.path))))
    });
    flags.collect()
}

/// The tags of the mail `name`, which was in a row tagged `tags` with `files`.
/// It has what it was `left` with, when a build from before dropped its row,
/// and else what the row had.  What flags say is as its own files have it, if
/// they agree on it, but where all files of the row do the row is right: the
/// user changed it in the index alone, as in one that is read-only.
fn tags_for(name: &str, tags: &[String], files: &FileFlags, left: Option<Vec<String>>) -> Vec<String> {
    let its: Vec<_> = files.iter().filter(|(whose, _)| whose == name).collect();
    let all: Vec<_> = files.iter().collect();
    let shared = left.is_none();
    let had = left.unwrap_or_else(|| tags.to_vec());
    let by_file = |flag: &str| agreed(&its, flag).filter(|_| !shared || agreed(&all, flag).is_none());
    let mut out: Vec<String> = had.iter().filter(|tag| !FLAGS.contains(&tag.as_str())).cloned().collect();
    out.extend(FLAGS.iter().filter(|flag| by_file(flag).unwrap_or_else(|| had.iter().any(|tag| tag == *flag))).map(|flag| (*flag).to_owned()));
    out
}

/// Whether `files` have `flag`, if they agree on it.
fn agreed(files: &[&(String, Vec<&'static str>)], flag: &str) -> Option<bool> {
    let has = files.first()?.1.contains(&flag);
    files.iter().all(|(_, flags)| flags.contains(&flag) == has).then_some(has)
}

/// The tags for `item`, a mail without a row, when the index had its file
/// while that could not be read: under this name but for its flags, or in a
/// row like this mail's.  So a mail whose name was not known keeps its tags.
pub(super) fn tags_before(tx: &Connection, item: &ParsedFile) -> Result<Option<Vec<String>>, MailError> {
    let base = |path: &str| Path::new(path).file_name().map(|name| split_maildir_info(&name.to_string_lossy()).0.to_owned());
    let ids: Vec<i64> = mails_with_id(tx, message_id(&item.name).unwrap_or_default())?.into_iter().map(|(id, _)| id).collect();
    for row in rows(tx, &ids)? {
        let alike = row.from == item.parsed.from_addr && item.parsed.date.is_none_or(|date| date == row.date);
        if row.files.iter().any(|file| file.sorted == 0 && (alike || file.folder == item.folder && base(&file.path) == base(&item.path))) {
            let flags = vec![(item.name.clone(), item.flag_tags.clone())];
            return Ok(Some(tags_for(&item.name, &[], &flags, Some(tags_of(tx, row.id)?))));
        }
    }
    Ok(None)
}

fn by_user(tags: &[String]) -> Vec<String> {
    tags.iter().filter(|tag| !ARRIVED.contains(&tag.as_str())).cloned().collect()
}

fn tags_of(tx: &Connection, id: i64) -> Result<Vec<String>, MailError> {
    let mut stmt = tx.prepare_cached("SELECT tag FROM tags WHERE message_id = ?1")?;
    Ok(stmt.query_map([id], |r| r.get(0))?.collect::<Result<_, _>>()?)
}

fn add_tags(tx: &Connection, id: i64, tags: &[String]) -> Result<(), MailError> {
    for tag in tags {
        tx.prepare_cached("INSERT OR IGNORE INTO tags (message_id, tag) VALUES (?1, ?2)")?.execute(params![id, tag])?;
    }
    update_message_excluded_mask(tx, id)
}

/// What the mail `name` was tagged when a build from before dropped its row.
fn left_tags(tx: &Connection, name: &str) -> Result<Option<Vec<String>>, MailError> {
    let mut stmt = tx.prepare_cached("SELECT tag FROM left_tags WHERE name = ?1")?;
    let left: Vec<String> = stmt.query_map([name], |r| r.get(0))?.collect::<Result<_, _>>()?;
    Ok((!left.is_empty()).then(|| left.into_iter().filter(|tag| !tag.is_empty()).collect()))
}
