//! Names for the mails of an index from before names, whose rows can hold
//! files of different mails.  A row that a build from before adds has no name
//! and a file it adds is not `sorted`, so this also puts right an index that
//! was used with one in between.

use crate::db::files::{par_map, read_headers};
use crate::db::index::{forget_message, insert_message_with_tags, mail_named, parse_one_file, sync_maildir_flag_tags};
use crate::db::name::{message_id, name};
use crate::db::threads::{refresh_one_thread, regroup_threads};
use crate::maildir::{is_archive_export_folder, tags_from_maildir_flags};
use crate::mime::envelope_in;
use crate::model::MailError;
use rusqlite::{Connection, TransactionBehavior, params};
use rustc_hash::FxHashSet;
use std::path::Path;

/// Rows held at once: an index can have a million.
const BATCH: usize = 4096;

/// A build from before takes a renamed file of a mail for one of the mail that
/// has the plain Message-ID, and drops the row left without files.  What tags
/// that row had is kept here, by name, for this build to give them back.
const LEFT_TAGS: &str = "
CREATE TABLE IF NOT EXISTS left_tags (name TEXT NOT NULL, tag TEXT NOT NULL);
CREATE TRIGGER IF NOT EXISTS keep_left_tags AFTER DELETE ON files
WHEN NOT EXISTS (SELECT 1 FROM files WHERE message_id = OLD.message_id)
BEGIN
    INSERT INTO left_tags SELECT m.name, t.tag FROM messages m JOIN tags t ON t.message_id = m.id
    WHERE m.id = OLD.message_id AND m.message_id LIKE ' %';
END;
";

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
    /// Folder and path of each file.
    files: Vec<(String, String)>,
    /// Whether its one file is, by its size, what the row was made from, and
    /// is not what dates it.
    plain: bool,
}

/// A row's name, and of each of its files its mail's, if it can be read.
#[derive(Clone, Default)]
struct Told {
    row: String,
    files: Vec<Option<String>>,
}

/// Name every mail that has no name, and give different mails in one row a
/// row each, all in one transaction.
/// A file that cannot be read stays where it is, for the next start to try.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn name_mails(conn: &mut Connection) -> Result<(), MailError> {
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let ids = unsorted(&tx)?;
    let mut several = Vec::new();
    for batch in ids.chunks(BATCH) {
        for (row, told) in rows(&tx, batch)? {
            if !name_row(&tx, &row, &told)? {
                several.push(row.id);
            }
        }
    }
    let mut threads = Vec::new();
    for batch in several.chunks(BATCH) {
        for (row, told) in rows(&tx, batch)? {
            threads.push(row.thread);
            separate(&tx, &row, &told, &mut threads)?;
        }
    }
    for thread in regroup_threads(&tx, threads)? {
        refresh_one_thread(&tx, thread)?;
    }
    tx.execute("DELETE FROM left_tags", [])?;
    tx.commit()?;
    Ok(())
}

/// The numbers of the rows to name or sort.
fn unsorted(conn: &Connection) -> Result<Vec<i64>, MailError> {
    let mut stmt = conn.prepare("SELECT id FROM messages WHERE name IS NULL UNION SELECT message_id FROM files WHERE sorted = 0")?;
    Ok(stmt.query_map([], |r| r.get(0))?.collect::<Result<_, _>>()?)
}

/// The rows `ids`, and what their files tell.
fn rows(conn: &Connection, ids: &[i64]) -> Result<Vec<(Row, Told)>, MailError> {
    let mut stmt = conn.prepare_cached(
        "SELECT m.id, m.thread_id, m.message_id, m.name, m.from_addr, m.date,
                json_group_array(json_array(f.folder, f.path) ORDER BY f.path) FILTER (WHERE f.path IS NOT NULL),
                COUNT(f.path) <= 1 AND TOTAL(f.size <> m.size OR f.mtime = m.date) = 0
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
            plain: r.get(7)?,
        })
    })?;
    let rows: Vec<Row> = rows.collect::<Result<_, _>>()?;
    let told = par_map(&rows, tell);
    Ok(rows.into_iter().zip(told).collect())
}

fn tell(row: &Row) -> Told {
    let id = row.name.as_deref().and_then(message_id).unwrap_or(&row.message_id);
    let dated = name(id, &row.from, Some(row.date));
    if row.plain && row.name.as_ref().is_none_or(|name| *name == dated) {
        return Told { files: vec![Some(dated.clone()); row.files.len()], row: dated };
    }
    let undated = name(id, &row.from, None);
    let of_file = |(_, path): &(String, String)| {
        let said = envelope_in(&read_headers(path)?);
        Some(name(id, &said.from, said.date))
    };
    let files: Vec<_> = row.files.iter().map(of_file).collect();
    let has = |name: &String| files.iter().flatten().any(|file| file == name);
    let own = if !has(&dated) && has(&undated) { undated } else { dated };
    Told { row: row.name.clone().unwrap_or(own), files }
}

/// Name `row`, and mark its files as sorted.  Whether that is all: a file can
/// be of another mail, another row the same mail, or tags be kept for it.
fn name_row(tx: &Connection, row: &Row, told: &Told) -> Result<bool, MailError> {
    if row.name.is_none() {
        tx.prepare_cached("UPDATE OR IGNORE messages SET name = ?1 WHERE id = ?2")?.execute(params![told.row, row.id])?;
    }
    let kept = tx.prepare_cached("SELECT 1 FROM left_tags WHERE name = ?1")?.exists([&told.row])?;
    let mut one = !kept && mail_named(tx, &told.row)?.is_some_and(|(id, _)| id == row.id);
    for ((_, path), name) in row.files.iter().zip(&told.files) {
        match name {
            Some(name) if *name == told.row => {
                tx.prepare_cached("UPDATE files SET sorted = 1 WHERE path = ?1")?.execute([path])?;
            }
            Some(_) => one = false,
            None => {}
        }
    }
    Ok(one)
}

/// Give each mail among the files of `row` its row, tagged as its files say
/// and else as `row` was.  `row` stays while a file can be its own.  A new row
/// is a thread for now, added to `threads`.
fn separate(tx: &Connection, row: &Row, told: &Told, threads: &mut Vec<i64>) -> Result<(), MailError> {
    let mut seen = FxHashSet::default();
    for name in told.files.iter().flatten().filter(|name| seen.insert(*name)) {
        let files: Vec<_> = row.files.iter().zip(&told.files).filter(|(_, is)| is.as_ref() == Some(name)).map(|(file, _)| file).collect();
        let id = match mail_named(tx, name)? {
            Some((id, _)) => id,
            None => match files.iter().find_map(|(folder, path)| parse_one_file(folder, Path::new(path))) {
                Some(file) => {
                    let id = tx.query_row("SELECT MAX(id) + 1 FROM messages", [], |r| r.get(0))?;
                    insert_message_with_tags(tx, id, &file, &[])?;
                    threads.push(id);
                    id
                }
                None => continue,
            },
        };
        for (_, path) in &files {
            tx.prepare_cached("UPDATE files SET message_id = ?1, sorted = 1 WHERE path = ?2")?.execute(params![id, path])?;
        }
        take_tags(tx, id, name, row.id)?;
        // What an export says is what the mail was when it was exported.
        if let Some((_, path)) = files.iter().find(|(folder, _)| !is_archive_export_folder(folder)) {
            sync_maildir_flag_tags(tx, id, &tags_from_maildir_flags(Path::new(path)))?;
        }
    }
    if !tx.prepare_cached("SELECT 1 FROM files WHERE message_id = ?1")?.exists([row.id])? {
        forget_message(tx, row.id)?;
    }
    Ok(())
}

/// Tag message `id`, the mail `name`: as it was when a build from before
/// dropped it, or as message `from` is when it has no tags itself.
fn take_tags(tx: &Connection, id: i64, name: &str, from: i64) -> Result<(), MailError> {
    let mut take = tx.prepare_cached(
        "INSERT OR IGNORE INTO tags (message_id, tag)
         SELECT ?1, tag FROM left_tags WHERE name = ?2
         UNION SELECT ?1, tag FROM tags WHERE message_id = ?3 AND NOT EXISTS (SELECT 1 FROM left_tags WHERE name = ?2)
                                              AND NOT EXISTS (SELECT 1 FROM tags WHERE message_id = ?1)",
    )?;
    take.execute(params![id, name, from])?;
    crate::db::index::update_message_excluded_mask(tx, id)
}
