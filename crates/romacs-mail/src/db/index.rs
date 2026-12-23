//! Parallel initial Maildir indexer and fast mtime-based incremental rescan.

use crate::mime::normalize_address;
use crate::db::authors::{drop_authors, drop_stored_authors};
use crate::db::files::{
    content_message_id, load_dir_mtimes, load_files_in_dir, only_in_archive_export_folders,
    modified, save_dir_mtimes,
};
use crate::db::name::{message_id, name};
use crate::db::schema::{SECONDARY_INDEXES, expand_tilde};
use crate::db::threads::{rebuild_all_threads_in, refresh_one_thread, regroup_threads, resolve_incremental_thread};
use crate::maildir::{
    IgnoreSet, MaildirSubdir, defer_stale_removals, discover_maildir_dirs, indexer_tags,
    is_archive_export_folder, stale_sibling_dirs, tags_from_maildir_flags, try_list_maildir_files,
};
use crate::mime::{ParsedForIndex, parse_for_index};
use crate::model::{MailConfig, MailError, excluded_mask_for_tags};
use crossbeam_channel::bounded;
use rayon::prelude::*;
use rusqlite::{Connection, OptionalExtension, params};
use rustc_hash::{FxHashMap, FxHashSet};
use std::path::{Path, PathBuf};

const PARSE_CHUNK_SIZE: usize = 1024;
const COMMIT_BATCH_SIZE: usize = 4096;

/// The `config` key that stands while messages are in the index without
/// their threads: from before the first bulk batch to the last commit.
const BULK_UNFINISHED: &str = "bulk_index_unfinished";

/// Summary returned by an index or rescan pass.
#[derive(Debug, Clone, Default)]
pub struct IndexStats {
    /// Total files scanned.
    pub files_scanned: u64,
    /// New messages inserted.
    pub messages_added: u64,
    /// Removed file entries cleaned up.
    pub files_removed: u64,
    /// Thread ids affected (populated for incremental rescans).
    pub changed_threads: Vec<i64>,
    /// Every thread was made anew, whatever `changed_threads` names.
    pub rebuilt: bool,
}

/// A message file as it was read, once, for all the index asks of it.
pub struct ParsedFile {
    /// The name of the mail it is.
    pub(super) name: String,
    pub(super) path: String,
    pub(super) folder: String,
    mtime: i64,
    size: i64,
    pub(super) flag_tags: Vec<&'static str>,
    pub(super) parsed: ParsedForIndex,
}

impl ParsedFile {
    /// Where the file is.
    #[must_use]
    pub fn path(&self) -> &Path {
        Path::new(&self.path)
    }

    /// The file was renamed to `path`, whose flags it now has.
    pub fn renamed(&mut self, path: &Path) {
        self.path = path.to_string_lossy().into_owned();
        self.flag_tags = tags_from_maildir_flags(path);
    }
}

/// Index or incrementally rescan `config.root` into `conn`, calling `on_progress`.
///
/// # Errors
/// Returns `MailError::Db` or `MailError::Io` on failure.
pub fn index_maildir<F: Fn(u64, u64) + Sync>(
    conn: &mut Connection,
    config: &MailConfig,
    on_progress: F,
) -> Result<IndexStats, MailError> {
    let recovered = is_bulk_unfinished(conn)?;
    if recovered {
        finish_bulk(conn)?;
    }
    let root = expand_tilde(&config.root);
    let has_msgs: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM messages)", [], |r| r.get(0))?;
    let mut stats = if !root.is_dir() {
        IndexStats::default()
    } else if has_msgs {
        incremental_rescan(conn, &root, config, &on_progress)?
    } else {
        bulk_initial_index(conn, &root, config, &on_progress)?
    };
    stats.rebuilt |= recovered;
    Ok(stats)
}

fn is_bulk_unfinished(conn: &Connection) -> Result<bool, MailError> {
    Ok(conn.query_row("SELECT EXISTS(SELECT 1 FROM config WHERE key = ?1)", [BULK_UNFINISHED], |r| r.get(0))?)
}

fn begin_bulk(conn: &Connection) -> Result<(), MailError> {
    conn.execute("INSERT OR REPLACE INTO config (key, value) VALUES (?1, '')", [BULK_UNFINISHED])?;
    drop_secondary_indexes(conn)
}

/// Thread the messages the bulk batches committed, all of them or some.
fn finish_bulk(conn: &mut Connection) -> Result<(), MailError> {
    conn.execute_batch(SECONDARY_INDEXES)?;
    let tx = conn.transaction()?;
    drop_stored_authors(&tx)?;
    rebuild_all_threads_in(&tx)?;
    tx.execute("DELETE FROM config WHERE key = ?1", [BULK_UNFINISHED])?;
    tx.commit()?;
    Ok(())
}

fn bulk_initial_index<F: Fn(u64, u64) + Sync>(
    conn: &mut Connection,
    root: &Path,
    config: &MailConfig,
    on_progress: &F,
) -> Result<IndexStats, MailError> {
    let ignores = IgnoreSet::new(&config.ignore);
    let subdirs = discover_maildir_dirs(root, &ignores);
    let tagger = Tagger::new(config, indexer_tags);

    let listed: Vec<_> = subdirs
        .into_par_iter()
        .filter_map(|sub| try_list_maildir_files(&sub.dir_path, &ignores).ok().map(|f| (sub, f)))
        .collect();
    let mut ok_subdirs: Vec<MaildirSubdir> = listed.iter().map(|(s, _)| s.clone()).collect();
    let file_jobs: Vec<(String, PathBuf)> = listed
        .into_iter()
        .flat_map(|(sub, paths)| paths.into_iter().map(move |p| (sub.folder.clone(), p)))
        .collect();
    if file_jobs.is_empty() {
        return Ok(IndexStats::default());
    }

    let total = u64::try_from(file_jobs.len()).unwrap_or(0);
    on_progress(0, total);
    begin_bulk(conn)?;

    let (tx_chan, rx_chan) = bounded::<Vec<ParsedFile>>(8);
    let (mut stats, unread) = std::thread::scope(|scope| -> Result<_, MailError> {
        let producer = scope.spawn(|| {
            let mut unread = FxHashSet::default();
            for chunk in file_jobs.chunks(PARSE_CHUNK_SIZE) {
                let (parsed, failed) = parse_files(chunk);
                unread.extend(failed);
                if tx_chan.send(parsed).is_err() {
                    break;
                }
            }
            drop(tx_chan);
            unread
        });
        let result = write_bulk_batches(conn, rx_chan, &tagger, total, on_progress);
        let unread = producer
            .join()
            .map_err(|_| MailError::Internal("indexer producer thread panicked".into()))?;
        Ok((result?, unread))
    })?;

    ok_subdirs.retain(|dir| !unread.contains(&dir.dir_path));
    save_dir_mtimes(conn, &ok_subdirs)?;
    finish_bulk(conn)?;
    stats.rebuilt = true;
    on_progress(total, total);
    Ok(stats)
}

fn write_bulk_batches<F>(
    conn: &mut Connection,
    rx: crossbeam_channel::Receiver<Vec<ParsedFile>>,
    tagger: &Tagger,
    total: u64,
    on_progress: &F,
) -> Result<IndexStats, MailError>
where
    F: Fn(u64, u64),
{
    let mut stats = IndexStats::default();
    let mut seen: FxHashMap<String, (i64, bool)> = FxHashMap::default();
    let mut next_msg_id = 1i64;
    let mut pending: Vec<ParsedFile> = Vec::with_capacity(COMMIT_BATCH_SIZE);

    for batch in rx {
        pending.extend(batch);
        if pending.len() >= COMMIT_BATCH_SIZE {
            flush_bulk_batch(conn, &mut pending, &mut seen, &mut next_msg_id, tagger, &mut stats)?;
            on_progress(stats.files_scanned, total);
        }
    }
    if !pending.is_empty() {
        flush_bulk_batch(conn, &mut pending, &mut seen, &mut next_msg_id, tagger, &mut stats)?;
    }
    Ok(stats)
}

fn flush_bulk_batch(
    conn: &mut Connection,
    batch: &mut Vec<ParsedFile>,
    seen: &mut FxHashMap<String, (i64, bool)>,
    next_msg_id: &mut i64,
    tagger: &Tagger,
    stats: &mut IndexStats,
) -> Result<(), MailError> {
    let tx = conn.transaction()?;
    for item in batch.drain(..) {
        stats.files_scanned += 1;
        let is_archive = is_archive_export_folder(&item.folder);
        if let Some((existing_id, archive_only)) = seen.get_mut(&item.name) {
            let msg_id = *existing_id;
            insert_file_row(&tx, &item, msg_id)?;
            if *archive_only && !is_archive {
                *archive_only = false;
                add_tags_and_flags(&tx, msg_id, &tagger.tags(&item), &item.flag_tags)?;
            }
            continue;
        }
        let db_id = *next_msg_id;
        *next_msg_id += 1;
        seen.insert(item.name.clone(), (db_id, is_archive));
        stats.messages_added += 1;
        insert_message_with_tags(&tx, db_id, &item, &tagger.tags(&item))?;
    }
    tx.commit()?;
    Ok(())
}

pub(super) fn insert_file_row(tx: &Connection, item: &ParsedFile, msg_id: i64) -> Result<(), MailError> {
    let mut stmt = tx.prepare_cached(
        "INSERT OR REPLACE INTO files (path, message_id, folder, mtime, size, sorted)
         VALUES (?1, ?2, ?3, ?4, ?5, 1)",
    )?;
    stmt.execute(params![item.path, msg_id, item.folder, item.mtime, item.size])?;
    Ok(())
}

fn insert_message_with_tags(
    tx: &Connection,
    db_id: i64,
    item: &ParsedFile,
    tags: &[&str],
) -> Result<(), MailError> {
    let excl_mask = i64::from(excluded_mask_for_tags(tags));
    let date = item.parsed.date.unwrap_or(item.mtime);
    let irt = item.parsed.in_reply_to.join(" ");
    let refs = item.parsed.references.join(" ");
    let mut ins_msg = tx.prepare_cached(
        "INSERT INTO messages
         (id, message_id, thread_id, date, from_addr, from_name, to_addr, cc_addr,
          subject, in_reply_to, references_ids, has_attach, encrypted, signed, size, excluded_mask, name)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17)",
    )?;
    ins_msg.execute(params![
        db_id,
        key_of_before(tx, &item.name)?,
        db_id,
        date,
        item.parsed.from_addr,
        item.parsed.from_name,
        item.parsed.to_addr,
        item.parsed.cc_addr,
        item.parsed.subject,
        irt,
        refs,
        i64::from(item.parsed.has_attach),
        i64::from(item.parsed.encrypted),
        i64::from(item.parsed.signed),
        item.size,
        excl_mask,
        item.name
    ])?;
    insert_file_row(tx, item, db_id)?;
    insert_fts_row(tx, db_id, &item.parsed)?;
    let mut ins_tag =
        tx.prepare_cached("INSERT OR IGNORE INTO tags (message_id, tag) VALUES (?1, ?2)")?;
    for tag in tags {
        ins_tag.execute(params![db_id, tag])?;
    }
    Ok(())
}

fn insert_fts_row(tx: &Connection, msg_id: i64, parsed: &ParsedForIndex) -> Result<(), MailError> {
    let to_all = if parsed.cc_addr.is_empty() {
        parsed.to_addr.as_str()
    } else {
        ""
    };
    let combined;
    let to_indexed = if to_all.is_empty() && !parsed.cc_addr.is_empty() {
        combined = format!("{} {}", parsed.to_addr, parsed.cc_addr);
        combined.as_str()
    } else {
        to_all
    };
    let mut ins_fts = tx.prepare_cached(
        "INSERT INTO fts (rowid, subject, from_addr, to_addr, body)
         VALUES (?1, ?2, ?3, ?4, ?5)",
    )?;
    ins_fts.execute(params![
        msg_id,
        parsed.subject,
        parsed.from_addr,
        to_indexed,
        parsed.body_text
    ])?;
    Ok(())
}

fn collect_stable_diff(
    conn: &Connection,
    root: &Path,
    ignores: &IgnoreSet,
    saved_dirs: &FxHashMap<String, (i64, i64)>,
) -> Result<Option<(Vec<MaildirSubdir>, DirDiff)>, MailError> {
    for attempt in 0..2 {
        let subdirs = discover_maildir_dirs(root, ignores);
        let changed: Vec<&MaildirSubdir> = subdirs
            .iter()
            .filter(|d| saved_dirs.get(d.dir_path.to_string_lossy().as_ref()) != Some(&(d.mtime_sec, d.mtime_nsec)))
            .collect();
        if changed.is_empty() {
            return Ok(None);
        }
        let mut diff = diff_changed_dirs(conn, &changed, ignores)?;
        if !diff.failed_dirs.is_empty() {
            let failed = diff.failed_dirs.clone();
            defer_stale_removals(&mut diff.removed_paths, &mut diff.failed_dirs, &failed);
        }
        let stale = stale_sibling_dirs(&diff.removed_paths, &subdirs, ignores);
        if stale.is_empty() {
            return Ok(Some((subdirs, diff)));
        }
        if attempt == 1 {
            defer_stale_removals(&mut diff.removed_paths, &mut diff.failed_dirs, &stale);
            return Ok(Some((subdirs, diff)));
        }
    }
    Ok(None)
}

fn incremental_rescan<F: Fn(u64, u64) + Sync>(
    conn: &mut Connection,
    root: &Path,
    config: &MailConfig,
    on_progress: &F,
) -> Result<IndexStats, MailError> {
    let ignores = IgnoreSet::new(&config.ignore);
    let saved_dirs = load_dir_mtimes(conn)?;
    let Some((subdirs, mut diff)) = collect_stable_diff(conn, root, &ignores, &saved_dirs)? else {
        return Ok(IndexStats::default());
    };
    let tagger = Tagger::new(config, indexer_tags);
    let total = u64::try_from(diff.new_files.len()).unwrap_or(0);
    on_progress(0, total);
    let (parsed, parse_failed) = parse_files(&diff.new_files);
    if !parse_failed.is_empty() {
        defer_stale_removals(&mut diff.removed_paths, &mut diff.failed_dirs, &parse_failed);
    }
    let post_stale = stale_sibling_dirs(&diff.removed_paths, &subdirs, &ignores);
    if !post_stale.is_empty() {
        defer_stale_removals(&mut diff.removed_paths, &mut diff.failed_dirs, &post_stale);
    }
    let mut stats = IndexStats::default();
    let affected =
        apply_incremental_changes(conn, parsed, &diff.removed_paths, &tagger, false, &mut stats)?;
    let ok_subdirs: Vec<MaildirSubdir> =
        subdirs.into_iter().filter(|d| !diff.failed_dirs.contains(&d.dir_path)).collect();
    save_dir_mtimes(conn, &ok_subdirs)?;
    stats.changed_threads = affected;
    on_progress(total, total);
    Ok(stats)
}

/// How a new message's first tags are chosen: from its folder (relative to
/// the root), whether it is from one of the accounts' addresses, and the
/// tags its Maildir flags imply.
pub type TagRule = fn(folder: &str, from_own: bool, flag_tags: &[&'static str]) -> Vec<&'static str>;

/// The accounts' addresses and the rule that tags new messages.
pub struct Tagger {
    own_addrs: FxHashSet<String>,
    rule: TagRule,
}

impl Tagger {
    pub(super) fn new(config: &MailConfig, rule: TagRule) -> Self {
        Self {
            own_addrs: collect_own_addresses(config),
            rule,
        }
    }

    fn tags(&self, item: &ParsedFile) -> Vec<&'static str> {
        let from_own = normalize_address(&item.parsed.from_addr)
            .is_some_and(|addr| self.own_addrs.contains(&addr));
        (self.rule)(&item.folder, from_own, &item.flag_tags)
    }
}

/// Index exactly these files (sync's downloads), skipping paths the index
/// already has; new messages are tagged by `rule`.
///
/// # Errors
/// Returns `MailError::Db` on failure.
pub fn index_files(
    conn: &mut Connection,
    config: &MailConfig,
    mut files: Vec<ParsedFile>,
    rule: TagRule,
) -> Result<IndexStats, MailError> {
    files.retain(|file| {
        conn.query_row("SELECT 1 FROM files WHERE path = ?1", [&file.path], |_| Ok(())).is_err()
    });
    let tagger = Tagger::new(config, rule);
    let mut stats = IndexStats::default();
    stats.changed_threads = apply_incremental_changes(conn, files, &[], &tagger, true, &mut stats)?;
    Ok(stats)
}

/// The indexed `(message, thread)` a message file belongs to, if the index has
/// its mail already.
///
/// # Errors
/// Returns `MailError::Db` on failure.
pub fn indexed_message_of(conn: &Connection, file: &ParsedFile) -> Result<Option<(i64, i64)>, MailError> {
    mail_named(conn, &file.name)
}

struct DirDiff {
    new_files: Vec<(String, PathBuf)>,
    removed_paths: Vec<String>,
    failed_dirs: FxHashSet<PathBuf>,
}

fn diff_changed_dirs(
    conn: &Connection,
    changed_dirs: &[&MaildirSubdir],
    ignores: &IgnoreSet,
) -> Result<DirDiff, MailError> {
    let mut new_files = Vec::new();
    let mut removed_paths = Vec::new();
    let mut failed_dirs = FxHashSet::default();
    for sub in changed_dirs {
        let Ok(listed) = try_list_maildir_files(&sub.dir_path, ignores) else {
            failed_dirs.insert(sub.dir_path.clone());
            continue;
        };
        let on_disk: FxHashSet<String> = listed
            .into_iter()
            .map(|p| p.to_string_lossy().into_owned())
            .collect();
        let in_db = load_files_in_dir(conn, &sub.dir_path)?;
        for path in &on_disk {
            if !in_db.contains(path) {
                new_files.push((sub.folder.clone(), PathBuf::from(path)));
            }
        }
        for path in in_db {
            if !on_disk.contains(&path) {
                removed_paths.push(path);
            }
        }
    }
    Ok(DirDiff {
        new_files,
        removed_paths,
        failed_dirs,
    })
}

fn apply_incremental_changes(
    conn: &mut Connection,
    parsed: Vec<ParsedFile>,
    removed_paths: &[String],
    tagger: &Tagger,
    from_sync: bool,
    stats: &mut IndexStats,
) -> Result<Vec<i64>, MailError> {
    let mut affected_threads: FxHashSet<i64> = FxHashSet::default();
    let tx = conn.transaction()?;

    // Insert new/renamed paths before removing old ones so a renamed file matches
    // its existing message_id and preserves messages.id and all non-flag user tags.
    for mut item in parsed {
        stats.files_scanned += 1;
        let tids = insert_incremental_file(&tx, &mut item, tagger, from_sync, stats)?;
        affected_threads.extend(tids);
    }
    let mut regroup = Vec::new();
    for path in removed_paths {
        affected_threads.extend(remove_file_entry(&tx, path, &mut regroup)?);
        stats.files_removed += 1;
    }
    affected_threads.extend(regroup_threads(&tx, regroup)?);

    let mut changed: Vec<i64> = affected_threads.into_iter().collect();
    changed.sort_unstable();
    for &tid in &changed {
        refresh_one_thread(&tx, tid)?;
    }
    tx.commit()?;
    Ok(changed)
}

/// Forget the file at `path`.  Returns the thread of its message; one to group
/// again, its message being gone, is added to `regroup`.
fn remove_file_entry(tx: &Connection, path: &str, regroup: &mut Vec<i64>) -> Result<Option<i64>, MailError> {
    let gone: Option<(i64, i64, i64, bool)> = tx
        .query_row(
            "SELECT m.id, m.thread_id, f.mtime, f.size = m.size FROM files f JOIN messages m ON m.id = f.message_id WHERE f.path = ?1",
            [path],
            |r| r.try_into(),
        )
        .optional()?;
    tx.execute("DELETE FROM files WHERE path = ?1", [path])?;
    let Some((msg_id, thread_id, mtime, made_row)) = gone else {
        return Ok(None);
    };
    let left = tx
        .prepare_cached("SELECT folder, path, mtime = ?2 AND size = (SELECT size FROM messages WHERE id = ?1) FROM files WHERE message_id = ?1 ORDER BY path")?
        .query_map([msg_id, mtime], |r| r.try_into())?
        .collect::<Result<Vec<(String, String, bool)>, _>>()?;
    if left.is_empty() {
        forget_message(tx, msg_id)?;
        // Kept for what a build from before drops: see `split`.
        tx.execute("DELETE FROM left_tags", [])?;
        regroup.push(thread_id);
    } else if made_row && !left.iter().any(|(_, _, renamed)| *renamed) {
        regroup.push(thread_id);
        regroup.extend(read_again(tx, msg_id, &left)?);
    }
    Ok(Some(thread_id))
}

/// Make the row of message `id` from one of the files `left` that is its mail,
/// the one it was made from being gone.  Returns the threads it links.
fn read_again(tx: &Connection, id: i64, left: &[(String, String, bool)]) -> Result<Vec<i64>, MailError> {
    let name: String = tx.query_row("SELECT name FROM messages WHERE id = ?1", [id], |r| r.get(0))?;
    let mut read = left.iter().filter_map(|(folder, path, _)| parse_one_file(folder, Path::new(path)));
    let Some(mut item) = read.find(|item| item.name == name) else {
        return Ok(Vec::new());
    };
    drop_authors(tx, &mut item.parsed)?;
    delete_from(tx, id, &OF_FILE)?;
    insert_message_with_tags(tx, id, &item, &[])?;
    update_message_excluded_mask(tx, id)?;
    link(tx, id, &item)
}

/// What is known of a message from its file: tables and their column of its number.
const OF_FILE: [(&str, &str); 3] = [("message_refs", "message_id"), ("fts", "rowid"), ("messages", "id")];

fn delete_from(tx: &Connection, id: i64, tables: &[(&str, &str)]) -> Result<(), MailError> {
    for (table, column) in tables {
        tx.prepare_cached(&format!("DELETE FROM {table} WHERE {column} = ?1"))?.execute([id])?;
    }
    Ok(())
}

/// Remove message `id` and all that is known of it.
pub(super) fn forget_message(tx: &Connection, id: i64) -> Result<(), MailError> {
    delete_from(tx, id, &[("tags", "message_id"), ("spam_trained", "message_id")])?;
    delete_from(tx, id, &OF_FILE)
}

fn add_tags_and_flags(
    tx: &Connection,
    msg_id: i64,
    tags: &[&str],
    flag_tags: &[&'static str],
) -> Result<(), MailError> {
    let mut ins = tx.prepare_cached("INSERT OR IGNORE INTO tags (message_id, tag) VALUES (?1, ?2)")?;
    for tag in tags {
        ins.execute(params![msg_id, tag])?;
    }
    sync_maildir_flag_tags(tx, msg_id, flag_tags)
}

pub(super) fn insert_incremental_file(
    tx: &Connection,
    item: &mut ParsedFile,
    tagger: &Tagger,
    from_sync: bool,
    stats: &mut IndexStats,
) -> Result<Vec<i64>, MailError> {
    if let Some((msg_id, thread_id)) = mail_named(tx, &item.name)? {
        let was_archive_only = only_in_archive_export_folders(tx, msg_id)?;
        let is_export = !from_sync && is_archive_export_folder(&item.folder);
        insert_file_row(tx, item, msg_id)?;
        if is_export {
            if was_archive_only {
                sync_maildir_flag_tags(tx, msg_id, &item.flag_tags)?;
            }
            return Ok(vec![thread_id]);
        }
        if was_archive_only {
            let tags = arrival_tags(tx, item, tagger)?;
            add_tags_and_flags(tx, msg_id, &tags, &item.flag_tags)?;
            if tags.contains(&"sent") {
                crate::spam::record_sent_recipients(tx, &item.parsed.to_addr, &item.parsed.cc_addr)?;
            }
        } else {
            sync_maildir_flag_tags(tx, msg_id, &item.flag_tags)?;
        }
        return Ok(vec![thread_id]);
    }
    stats.messages_added += 1;
    if let Some(tags) = crate::db::split::tags_before(tx, item)? {
        return insert_new(tx, item, &tags.iter().map(String::as_str).collect::<Vec<_>>());
    }
    let tags = arrival_tags(tx, item, tagger)?;
    if tags.contains(&"sent") {
        crate::spam::record_sent_recipients(tx, &item.parsed.to_addr, &item.parsed.cc_addr)?;
    }
    insert_new(tx, item, &tags)
}

/// Give the mail `item`, which has none, a message, tagged `tags`.  Returns
/// the threads that changed.
pub(super) fn insert_new(tx: &Connection, item: &mut ParsedFile, tags: &[&str]) -> Result<Vec<i64>, MailError> {
    drop_authors(tx, &mut item.parsed)?;
    let id: i64 = tx.query_row("SELECT COALESCE(MAX(id), 0) + 1 FROM messages", [], |r| r.get(0))?;
    insert_message_with_tags(tx, id, item, tags)?;
    link(tx, id, item)
}

/// Put message `id`, made from `item`, in its thread.  Returns the threads that changed.
fn link(tx: &Connection, id: i64, item: &ParsedFile) -> Result<Vec<i64>, MailError> {
    let (winner, mut merged) = resolve_incremental_thread(
        tx,
        id,
        message_id(&item.name).unwrap_or_default(),
        &item.parsed.in_reply_to,
        &item.parsed.references,
    )?;
    merged.push(winner);
    Ok(merged)
}

/// Index one freshly written sent copy with tag `sent` (never `inbox` or `unread`).
///
/// # Errors
/// Returns `MailError::Io` or `MailError::Db` on failure.
pub fn index_sent_file(
    conn: &mut Connection,
    path: &Path,
    folder: &str,
) -> Result<Vec<i64>, MailError> {
    let Some(mut item) = parse_one_file(folder, path) else {
        return Err(MailError::Io(std::io::Error::new(
            std::io::ErrorKind::NotFound,
            format!("cannot read sent message {}", path.display()),
        )));
    };
    let tx = conn.transaction()?;
    let mut changed = insert_sent_file_tx(&tx, &mut item)?;
    changed.sort_unstable();
    changed.dedup();
    for &tid in &changed {
        refresh_one_thread(&tx, tid)?;
    }
    tx.commit()?;
    Ok(changed)
}

fn insert_sent_file_tx(tx: &Connection, item: &mut ParsedFile) -> Result<Vec<i64>, MailError> {
    if let Some((msg_id, thread_id)) = mail_named(tx, &item.name)? {
        insert_file_row(tx, item, msg_id)?;
        tx.execute(
            "INSERT OR IGNORE INTO tags (message_id, tag) VALUES (?1, 'sent')",
            [msg_id],
        )?;
        tx.execute(
            "DELETE FROM tags WHERE message_id = ?1 AND tag IN ('inbox', 'unread')",
            [msg_id],
        )?;
        update_message_excluded_mask(tx, msg_id)?;
        return Ok(vec![thread_id]);
    }
    crate::spam::record_sent_recipients(tx, &item.parsed.to_addr, &item.parsed.cc_addr)?;
    insert_new(tx, item, &["sent"])
}

/// Compute initial tags for an arriving message, applying the Bayes spam filter
/// (`+spam -inbox`) to incoming inbox mail when the classifier is trained.
fn arrival_tags(
    tx: &Connection,
    item: &ParsedFile,
    tagger: &Tagger,
) -> Result<Vec<&'static str>, MailError> {
    let mut tags = tagger.tags(item);
    let classifiable = tags.contains(&"inbox")
        && !tags.contains(&"sent")
        && !tags.contains(&"draft")
        && !tags.contains(&"spam");
    if classifiable && crate::spam::is_arrival_spam(tx, &item.parsed)? {
        tags.retain(|&t| t != "inbox");
        tags.push("spam");
    }
    Ok(tags)
}

/// The tags Maildir flags say.
pub(super) const FLAGS: [&str; 4] = ["unread", "flagged", "replied", "deleted"];

fn sync_maildir_flag_tags(
    tx: &Connection,
    msg_id: i64,
    flag_tags: &[&'static str],
) -> Result<(), MailError> {
    for synced in FLAGS {
        if flag_tags.contains(&synced) {
            tx.execute(
                "INSERT OR IGNORE INTO tags (message_id, tag) VALUES (?1, ?2)",
                params![msg_id, synced],
            )?;
        } else {
            tx.execute(
                "DELETE FROM tags WHERE message_id = ?1 AND tag = ?2",
                params![msg_id, synced],
            )?;
        }
    }
    update_message_excluded_mask(tx, msg_id)
}

/// Recompute `messages.excluded_mask` for a single message from its current tags.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn update_message_excluded_mask(tx: &Connection, msg_id: i64) -> Result<(), MailError> {
    let mut stmt = tx.prepare_cached("SELECT tag FROM tags WHERE message_id = ?1")?;
    let rows = stmt.query_map([msg_id], |r| r.get::<_, String>(0))?;
    let mut tags = Vec::new();
    for t in rows {
        tags.push(t?);
    }
    let mask = i64::from(excluded_mask_for_tags(&tags));
    tx.execute(
        "UPDATE messages SET excluded_mask = ?1 WHERE id = ?2",
        params![mask, msg_id],
    )?;
    Ok(())
}

/// Parse `(folder, path)` files in parallel: those that could be read, and
/// the directories of those that could not.
pub fn parse_files(files: &[(String, PathBuf)]) -> (Vec<ParsedFile>, FxHashSet<PathBuf>) {
    let read: Vec<Result<ParsedFile, &Path>> = files
        .par_iter()
        .map(|(folder, path)| parse_one_file(folder, path).ok_or(path.as_path()))
        .collect();
    let mut parsed = Vec::with_capacity(read.len());
    let mut failed = FxHashSet::default();
    for item in read {
        match item {
            Ok(file) => parsed.push(file),
            Err(path) => failed.extend(path.parent().map(Path::to_path_buf)),
        }
    }
    (parsed, failed)
}

pub(super) fn parse_one_file(folder: &str, path: &Path) -> Option<ParsedFile> {
    let bytes = std::fs::read(path).ok()?;
    let mtime = modified(&path.to_string_lossy());
    let size = i64::try_from(bytes.len()).unwrap_or(0);
    let flag_tags = tags_from_maildir_flags(path);
    let parsed = parse_for_index(&bytes);
    let id = if parsed.message_id.is_empty() { content_message_id(&bytes) } else { parsed.message_id.clone() };
    Some(ParsedFile {
        name: name(&id, &parsed.senders, parsed.date),
        path: path.to_string_lossy().into_owned(),
        folder: folder.to_owned(),
        mtime,
        size,
        flag_tags,
        parsed,
    })
}

/// The message, and its thread, that is the mail `name`.
pub(super) fn mail_named(conn: &Connection, name: &str) -> Result<Option<(i64, i64)>, MailError> {
    let mut stmt = conn.prepare_cached("SELECT id, thread_id FROM messages WHERE name = ?1")?;
    Ok(stmt.query_row([name], |r| r.try_into()).optional()?)
}

/// What `messages.message_id` holds of the mail `name`.  Builds from before
/// names have no other key and want each once, so only one mail has its plain
/// Message-ID there; no Message-ID starts with a space.  Nothing else reads it.
fn key_of_before(conn: &Connection, name: &str) -> Result<String, MailError> {
    let id = message_id(name).unwrap_or(name);
    let taken = conn.prepare_cached("SELECT 1 FROM messages WHERE message_id = ?1")?.exists([id])?;
    Ok(if taken { format!(" {name}") } else { id.to_owned() })
}

fn collect_own_addresses(config: &MailConfig) -> FxHashSet<String> {
    config
        .account_addresses()
        .iter()
        .filter_map(|addr| normalize_address(addr))
        .collect()
}

fn drop_secondary_indexes(conn: &Connection) -> Result<(), MailError> {
    conn.execute_batch(
        "DROP INDEX IF EXISTS idx_messages_thread;
         DROP INDEX IF EXISTS idx_messages_date;
         DROP INDEX IF EXISTS idx_files_message;
         DROP INDEX IF EXISTS idx_files_folder;
         DROP INDEX IF EXISTS idx_tags_tag_msg;
         DROP INDEX IF EXISTS idx_message_refs_msg;",
    )?;
    Ok(())
}
