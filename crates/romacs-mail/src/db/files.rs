//! Reading message files: a file's head, and many files at once, as a
//! cold page cache waits on the disk once per file.

use crate::maildir::{MaildirSubdir, is_archive_export_folder};
use crate::model::MailError;
use rusqlite::{Connection, OptionalExtension, params};
use rustc_hash::{FxHashMap, FxHashSet};
use std::io::Read;
use std::path::Path;

/// Threads reading files at once.
const READERS: usize = 16;

/// The paths of message `m`, as [`paths`] takes them: in one order, for every
/// reader to come upon the same copy first.
pub const PATHS: &str = "(SELECT json_group_array(f.path ORDER BY f.path) FROM files f WHERE f.message_id = m.id)";

/// The paths that [`PATHS`] gave.
#[must_use]
pub fn paths(listed: &str) -> Vec<String> {
    serde_json::from_str(listed).unwrap_or_default()
}

/// The paths of message `id`.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn paths_of(conn: &Connection, id: i64) -> Result<Vec<String>, MailError> {
    let mut stmt = conn.prepare_cached(&format!("SELECT {PATHS} FROM messages m WHERE id = ?1"))?;
    let listed: Option<String> = stmt.query_row([id], |r| r.get(0)).optional()?;
    Ok(listed.map_or_else(Vec::new, |listed| paths(&listed)))
}

/// The first of `paths` that can be read, and its first `max` bytes.
#[must_use]
pub fn read_first(paths: &[String], max: u64) -> Option<(&str, Vec<u8>)> {
    paths.iter().find_map(|path| Some((path.as_str(), read_head(path, max)?)))
}

/// The first `max` bytes of the file at `path`, when it can be read.
#[must_use]
pub fn read_head(path: &str, max: u64) -> Option<Vec<u8>> {
    let mut head = Vec::with_capacity(4096);
    std::fs::File::open(path).ok()?.take(max).read_to_end(&mut head).ok()?;
    Some(head)
}

/// The headers of the file at `path`, and some of what follows.
#[must_use]
pub fn read_headers(path: &str) -> Option<Vec<u8>> {
    let ends = |head: &[u8]| [&b"\n\r\n"[..], b"\n\n"].iter().any(|end| memchr::memmem::find(head, end).is_some());
    // Few have more than 8 KB of them, which need no whole attachments either.
    for max in [8 * 1024, 256 * 1024] {
        let head = read_head(path, max)?;
        if ends(&head) {
            return Some(head);
        }
    }
    read_head(path, u64::MAX)
}

/// When the file at `path` was written, which dates a message without `Date`.
#[must_use]
pub fn modified(path: &str) -> i64 {
    let time = std::fs::metadata(path).and_then(|meta| meta.modified()).unwrap_or(std::time::UNIX_EPOCH);
    time.duration_since(std::time::UNIX_EPOCH).map_or(0, |age| i64::try_from(age.as_secs()).unwrap_or(0))
}

/// Return true if every indexed file of `msg_id` lives in a standalone
/// top-level `*-archive` export folder.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn only_in_archive_export_folders(conn: &Connection, msg_id: i64) -> Result<bool, MailError> {
    let mut stmt = conn.prepare_cached("SELECT folder FROM files WHERE message_id = ?1")?;
    let folders = stmt
        .query_map([msg_id], |r| r.get::<_, String>(0))?
        .collect::<Result<Vec<_>, _>>()?;
    Ok(!folders.is_empty() && folders.iter().all(|f| is_archive_export_folder(f)))
}

/// Return true when `msg_id` has managed copies, all in `Spam` or `Junk`.
/// Standalone archive exports do not participate in server-side moves.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn only_in_spam_folders(conn: &Connection, msg_id: i64) -> Result<bool, MailError> {
    let mut stmt = conn.prepare_cached("SELECT folder FROM files WHERE message_id = ?1")?;
    let mut found = false;
    let mut rows = stmt.query([msg_id])?;
    while let Some(row) = rows.next()? {
        let folder: String = row.get(0)?;
        if is_archive_export_folder(&folder) {
            continue;
        }
        let leaf = folder.rsplit('/').next().unwrap_or(&folder);
        if !leaf.eq_ignore_ascii_case("spam") && !leaf.eq_ignore_ascii_case("junk") {
            return Ok(false);
        }
        found = true;
    }
    Ok(found)
}

/// Load saved Maildir subdirectory mtimes from `dirs`.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn load_dir_mtimes(conn: &Connection) -> Result<FxHashMap<String, (i64, i64)>, MailError> {
    let mut map = FxHashMap::default();
    let mut stmt = conn.prepare("SELECT path, mtime_sec, mtime_nsec FROM dirs")?;
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        map.insert(row.get(0)?, (row.get(1)?, row.get(2)?));
    }
    Ok(map)
}

/// Persist discovered Maildir subdirectory mtimes into `dirs`.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn save_dir_mtimes(conn: &mut Connection, subdirs: &[MaildirSubdir]) -> Result<(), MailError> {
    let tx = conn.transaction()?;
    {
        let mut stmt = tx.prepare_cached(
            "INSERT OR REPLACE INTO dirs (path, mtime_sec, mtime_nsec) VALUES (?1, ?2, ?3)",
        )?;
        for sub in subdirs {
            stmt.execute(params![
                sub.dir_path.to_string_lossy().as_ref(),
                sub.mtime_sec,
                sub.mtime_nsec
            ])?;
        }
    }
    tx.commit()?;
    Ok(())
}

/// Load indexed file paths directly inside Maildir subdirectory `dir`.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn load_files_in_dir(conn: &Connection, dir: &Path) -> Result<FxHashSet<String>, MailError> {
    let prefix = format!("{}/", dir.to_string_lossy());
    let upper = format!("{}0", &prefix[..prefix.len() - 1]);
    let mut stmt = conn.prepare("SELECT path FROM files WHERE path >= ?1 AND path < ?2")?;
    let rows = stmt.query_map(params![prefix, upper], |r| r.get::<_, String>(0))?;
    let mut set = FxHashSet::default();
    for r in rows {
        set.insert(r?);
    }
    Ok(set)
}

/// The id notmuch gives a message without a Message-ID: the SHA-1 of the file.
/// Stable across flag renames, and it matches a notmuch dump.
#[must_use]
pub fn content_message_id(bytes: &[u8]) -> String {
    format!("notmuch-sha1-{}", digest(bytes))
}

/// The SHA-1 of a file's `bytes`, which says it is the file that was read.
#[must_use]
pub fn digest(bytes: &[u8]) -> String {
    use sha1::Digest;
    data_encoding::HEXLOWER.encode(&sha1::Sha1::digest(bytes))
}

/// `f` over `items` on up to `READERS` threads, results in order.
pub fn par_map<T: Sync, R: Send + Default + Clone>(items: &[T], f: impl Fn(&T) -> R + Sync) -> Vec<R> {
    let per = items.len().div_ceil(READERS).max(1);
    std::thread::scope(|scope| {
        let chunks: Vec<_> = items
            .chunks(per)
            .map(|chunk| (chunk.len(), scope.spawn(|| chunk.iter().map(&f).collect::<Vec<R>>())))
            .collect();
        chunks
            .into_iter()
            .flat_map(|(len, h)| h.join().unwrap_or_else(|_| vec![R::default(); len]))
            .collect()
    })
}

#[cfg(test)]
mod tests {
    #[test]
    fn content_message_id_matches_notmuch() {
        assert_eq!(
            super::content_message_id(b"abc"),
            "notmuch-sha1-a9993e364706816aba3e25717850c26c9cd0d89d"
        );
    }
}
