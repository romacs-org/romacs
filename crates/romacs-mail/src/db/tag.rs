//! Tag mutation in `SQLite` and Maildir flag mirroring (honoring `readonly`).

use crate::db::eval::{self, Clock};
use crate::db::fast_index::FastIndex;
use crate::db::bitset::Bitset;
use crate::db::name::{mark, refuse_gone, refuse_several};
use crate::db::search::{params_to_values, parse_for};
use crate::db::tags::update_message_excluded_mask;
use crate::db::threads::refresh_one_thread;
use crate::maildir::{FlagRenames, is_archive_export_folder, plan_flag_rename};
use crate::model::MailError;
use crate::query::compiler::compile_message_where;
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use rustc_hash::FxHashSet;
use std::path::Path;

const SYNCED_FLAG_TAGS: [&str; 4] = ["unread", "flagged", "replied", "deleted"];

/// Outcome of a `tag` operation.
#[derive(Debug, Clone)]
pub struct TagResult {
    /// Number of messages whose tags changed.
    pub messages_changed: u64,
    /// Sorted list of thread ids whose rollup rows were updated.
    pub changed_threads: Vec<i64>,
    /// Why the spam filter did not learn from the change, which stands.
    pub not_learnt: Option<String>,
}

/// Apply `add` and `remove` tags to messages matching `query` (no default spam/deleted/muted exclusion).
///
/// When `readonly` is false and any of `unread`, `flagged`, `replied`, `deleted` is changed,
/// the message's Maildir files are renamed on disk and updated in `files`.
///
/// # Errors
/// Returns `MailError::Query`, `MailError::Db`, or `MailError::Io`.
pub fn apply_tags(
    conn: &mut Connection,
    query: &str,
    add: &[String],
    remove: &[String],
    now_unix: i64,
    utc_offset: i64,
    readonly: bool,
) -> Result<TagResult, MailError> {
    apply_tags_shown(conn, query, false, add, remove, now_unix, utc_offset, readonly)
}

/// Parameters for a tag mutation over a query.
#[derive(Debug, Clone, Copy)]
pub struct TagEdit<'a> {
    /// Query selecting messages to mutate.
    pub query: &'a str,
    /// When true, exclude default `spam`/`deleted`/`muted` unless named in `query`.
    pub shown: bool,
    /// The messages that were shown (`FastIndex::seen`): with other ones matching, change none.
    pub seen: Option<&'a str>,
    /// `query` is a `change`: with a mail or thread it names gone, change none.
    pub change: bool,
    /// Tags to add to matching messages.
    pub add: &'a [String],
    /// Tags to remove from matching messages.
    pub remove: &'a [String],
    /// Clock for resolving relative date terms in `query`.
    pub clock: Clock,
    /// When true, skip Maildir flag mirroring on disk.
    pub readonly: bool,
}

/// [`apply_tags`], but with `shown` the messages a view shows: those
/// `query` matches less the default spam/deleted/muted exclusions it
/// does not name, as a search applies them.
///
/// # Errors
/// Returns `MailError::Query`, `MailError::Db`, or `MailError::Io`.
#[allow(clippy::too_many_arguments)]
pub fn apply_tags_shown(
    conn: &mut Connection,
    query: &str,
    shown: bool,
    add: &[String],
    remove: &[String],
    now_unix: i64,
    utc_offset: i64,
    readonly: bool,
) -> Result<TagResult, MailError> {
    let edit = TagEdit {
        query,
        shown,
        seen: None,
        change: false,
        add,
        remove,
        clock: Clock { now: now_unix, utc_offset },
        readonly,
    };
    apply_tags_with_index(conn, None, &edit)
}

/// Apply tags using `fast` in memory to find matching messages when available,
/// falling back to `SQLite` otherwise.
///
/// # Errors
/// Returns `MailError::Query`, `MailError::Db`, or `MailError::Io`.
pub fn apply_tags_with_index(
    conn: &mut Connection,
    fast: Option<&FastIndex>,
    edit: &TagEdit<'_>,
) -> Result<TagResult, MailError> {
    change_tags(conn, |conn| targets(conn, fast, edit), edit.add, edit.remove, edit.readonly)
}

/// The `(message, thread)` ids `edit` is for as `conn` is now, or why it is for none.
fn targets(conn: &Connection, fast: Option<&FastIndex>, edit: &TagEdit<'_>) -> Result<Vec<(i64, i64)>, MailError> {
    let expr = parse_for(conn, edit.query, edit.clock)?;
    let named = if edit.change { refuse_gone(conn, &expr)? } else { Vec::new() };
    refuse_several(conn, &expr)?;
    if let Some(fi) = fast {
        // One the index in memory has not would be passed over.
        if named.iter().any(|&id| !usize::try_from(id).is_ok_and(|id| fi.is_live(id))) {
            return Err(MailError::Changed);
        }
        let set = eval::matching(fi, conn, &expr, edit.clock, edit.shown)?;
        if let Some(seen) = edit.seen {
            refuse_changed(conn, fi, &set, seen)?;
        }
        Ok(set
            .iter()
            .filter(|&id| fi.is_live(id))
            .filter_map(|id| i64::try_from(id).ok().map(|mid| (mid, fi.thread_of(id))))
            .collect())
    } else {
        let (msg_where, args) = compile_message_where(
            edit.query,
            edit.clock.now,
            edit.clock.utc_offset,
            edit.shown,
        )?;
        find_matching_messages(conn, &msg_where, &args)
    }
}

/// Refuse a change to `set` unless it is what was `seen`, and still that mail:
/// what goes from the database leaves its number to other mail.
fn refuse_changed(conn: &Connection, fi: &FastIndex, set: &Bitset, seen: &str) -> Result<(), MailError> {
    if fi.seen(set) != seen {
        return Err(MailError::Changed);
    }
    let mut name = conn.prepare_cached("SELECT name FROM messages WHERE id = ?1")?;
    for id in set.iter().filter(|&id| fi.is_live(id)) {
        let now = name.query_row([i64::try_from(id).unwrap_or(0)], |row| Ok(mark(row.get_ref(0)?.as_str_or_null()?.unwrap_or_default())));
        if now.optional()? != fi.mark_of(id) {
            return Err(MailError::Changed);
        }
    }
    Ok(())
}

/// Apply `add` and `remove` tags to the given `(message, thread)` ids, mirroring
/// Maildir flags as [`apply_tags`] does.  All change or, on an error, none:
/// neither in the index nor on disk.
///
/// # Errors
/// Returns `MailError::Db` or `MailError::Io`.
pub fn apply_tags_to(
    conn: &mut Connection,
    targets: Vec<(i64, i64)>,
    add: &[String],
    remove: &[String],
    readonly: bool,
) -> Result<TagResult, MailError> {
    change_tags(conn, |_| Ok(targets), add, remove, readonly)
}

/// [`apply_tags_to`] what `targets` finds in the transaction that changes it.
fn change_tags(
    conn: &mut Connection,
    targets: impl FnOnce(&Connection) -> Result<Vec<(i64, i64)>, MailError>,
    add: &[String],
    remove: &[String],
    readonly: bool,
) -> Result<TagResult, MailError> {
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let targets = targets(&tx)?;
    if targets.is_empty() || (add.is_empty() && remove.is_empty()) {
        return Ok(TagResult {
            messages_changed: 0,
            changed_threads: Vec::new(),
            not_learnt: None,
        });
    }

    let touches_maildir_flags = !readonly
        && add
            .iter()
            .chain(remove.iter())
            .any(|t| SYNCED_FLAG_TAGS.contains(&t.as_str()));

    let spam_target = spam_retrain_target(add, remove);
    let mut changed_msgs = Vec::new();
    let mut spam_retrain_msgs = Vec::new();
    let mut changed_threads = FxHashSet::default();
    let mut renames = FlagRenames::default();
    for (msg_id, thread_id) in targets {
        let (any_changed, spam_changed) = mutate_message_tags(&tx, msg_id, add, remove)?;
        if any_changed {
            update_message_excluded_mask(&tx, msg_id)?;
            changed_msgs.push(msg_id);
            changed_threads.insert(thread_id);
        }
        if spam_changed {
            spam_retrain_msgs.push(msg_id);
        }
    }
    if touches_maildir_flags {
        for &msg_id in &changed_msgs {
            mirror_maildir_flags(&tx, msg_id, &mut renames)?;
        }
    }
    let mut thread_list: Vec<i64> = changed_threads.into_iter().collect();
    thread_list.sort_unstable();
    for &tid in &thread_list {
        refresh_one_thread(&tx, tid)?;
    }
    tx.commit()?;
    renames.keep();

    let learnt = spam_target.map_or(Ok(0), |target| crate::spam::retrain_messages(conn, &spam_retrain_msgs, target));

    Ok(TagResult {
        messages_changed: u64::try_from(changed_msgs.len()).unwrap_or(0),
        changed_threads: thread_list,
        not_learnt: learnt.err().map(|err| err.to_string()),
    })
}

fn spam_retrain_target(add: &[String], remove: &[String]) -> Option<crate::spam::SpamClass> {
    let adds_spam = add.iter().any(|t| t == "spam");
    let removes_spam = remove.iter().any(|t| t == "spam");
    match (adds_spam, removes_spam) {
        (true, false) => Some(crate::spam::SpamClass::Spam),
        (false, true) => Some(crate::spam::SpamClass::Ham),
        _ => None,
    }
}

fn find_matching_messages(
    conn: &Connection,
    msg_where: &str,
    args: &[crate::query::compiler::SqlParam],
) -> Result<Vec<(i64, i64)>, MailError> {
    let sql = format!("SELECT m.id, m.thread_id FROM messages m WHERE {msg_where}");
    let vals = params_to_values(args);
    let mut stmt = conn.prepare(&sql)?;
    let iter = stmt.query_map(rusqlite::params_from_iter(vals), |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))
    })?;
    let mut out = Vec::new();
    for item in iter {
        out.push(item?);
    }
    Ok(out)
}

fn mutate_message_tags(
    tx: &Connection,
    msg_id: i64,
    add: &[String],
    remove: &[String],
) -> Result<(bool, bool), MailError> {
    let mut changed = false;
    let mut spam_changed = false;
    let mut ins = tx.prepare_cached("INSERT OR IGNORE INTO tags (message_id, tag) VALUES (?1, ?2)")?;
    for tag in add {
        if !tag.is_empty() && ins.execute(params![msg_id, tag])? > 0 {
            changed = true;
            if tag == "spam" {
                spam_changed = true;
            }
        }
    }
    let mut del = tx.prepare_cached("DELETE FROM tags WHERE message_id = ?1 AND tag = ?2")?;
    for tag in remove {
        if !tag.is_empty() && del.execute(params![msg_id, tag])? > 0 {
            changed = true;
            if tag == "spam" {
                spam_changed = true;
            }
        }
    }
    Ok((changed, spam_changed))
}

fn mirror_maildir_flags(tx: &Connection, msg_id: i64, renames: &mut FlagRenames) -> Result<(), MailError> {
    let tags = {
        let mut stmt = tx.prepare_cached("SELECT tag FROM tags WHERE message_id = ?1")?;
        let iter = stmt.query_map([msg_id], |r| r.get::<_, String>(0))?;
        let mut out = Vec::new();
        for t in iter {
            out.push(t?);
        }
        out
    };
    let paths = {
        let mut stmt = tx.prepare_cached("SELECT folder, path FROM files WHERE message_id = ?1")?;
        let iter = stmt.query_map([msg_id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        let mut out = Vec::new();
        for p in iter {
            out.push(p?);
        }
        out
    };
    for (folder, old_str) in paths {
        if is_archive_export_folder(&folder) {
            continue;
        }
        let old_path = Path::new(&old_str);
        if !old_path.is_file() {
            continue;
        }
        if let Some(new_path) = plan_flag_rename(old_path, &tags) {
            renames.apply(old_path, &new_path)?;
            let new_str = new_path.to_string_lossy();
            tx.execute(
                "UPDATE files SET path = ?1 WHERE path = ?2",
                params![new_str.as_ref(), old_str],
            )?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::schema::open_writer;
    use tempfile::TempDir;

    fn seed_tag_db() -> (TempDir, Connection) {
        let tmp = TempDir::new().expect("tempdir");
        let conn = open_writer(&tmp.path().join("idx.sqlite")).expect("open");
        conn.execute_batch(
            "INSERT INTO threads (id, newest, subject, authors, total, unread, tags, attach, visible) VALUES
               (1, 1700001000, 'Alpha', 'Ann', 1, 0, 'inbox', 0, 1),
               (2, 1700002000, 'Beta', 'Bob', 1, 0, 'inbox spam', 0, 0),
               (3, 1700003000, 'Gamma', 'Cam', 1, 0, 'inbox', 0, 1);
             INSERT INTO messages (id, message_id, thread_id, date, from_addr, from_name, to_addr, cc_addr, subject, excluded_mask) VALUES
               (1, 'a@ex', 1, 1700001000, 'a@ex', 'Ann', 'me@ex', '', 'Alpha', 0),
               (2, 'b@ex', 2, 1700002000, 'b@ex', 'Bob', 'me@ex', '', 'Beta', 1),
               (3, 'c@ex', 3, 1700003000, 'c@ex', 'Cam', 'me@ex', '', 'Gamma', 0);
             INSERT INTO tags (message_id, tag) VALUES
               (1, 'inbox'), (2, 'inbox'), (2, 'spam'), (3, 'inbox');",
        )
        .expect("seed");
        (tmp, conn)
    }

    #[test]
    fn fast_index_tag_resolution_matches_sqlite_shown_and_unshown() {
        let (_t1, mut c_fast) = seed_tag_db();
        let (_t2, mut c_sql) = seed_tag_db();
        let fi = FastIndex::load(&c_fast).expect("load");
        let clock = Clock { now: 1_700_050_000, utc_offset: 0 };

        let edit_shown = TagEdit {
            query: "tag:inbox and date:2023-11-14..2023-11-15",
            shown: true,
            seen: None,
            change: false,
            add: &["marked".into()],
            remove: &[],
            clock,
            readonly: true,
        };
        let r_fast = apply_tags_with_index(&mut c_fast, Some(&fi), &edit_shown).expect("fast");
        let r_sql = apply_tags_with_index(&mut c_sql, None, &edit_shown).expect("sql");
        assert_eq!(r_fast.messages_changed, r_sql.messages_changed);
        assert_eq!(r_fast.changed_threads, r_sql.changed_threads);
        assert_eq!(r_fast.changed_threads, vec![1, 3]);

        // Unshown reaches spam message 2 too
        let edit_all = TagEdit {
            query: "tag:inbox",
            shown: false,
            seen: None,
            change: false,
            add: &["all-hit".into()],
            remove: &[],
            clock,
            readonly: true,
        };
        let r_fast2 = apply_tags_with_index(&mut c_fast, Some(&fi), &edit_all).expect("fast2");
        let r_sql2 = apply_tags_with_index(&mut c_sql, None, &edit_all).expect("sql2");
        assert_eq!(r_fast2.messages_changed, 3);
        assert_eq!(r_fast2.messages_changed, r_sql2.messages_changed);
        assert_eq!(r_fast2.changed_threads, r_sql2.changed_threads);
    }

    /// Whoever asked saw it there: a rescan before the writer's turn took it.
    #[test]
    fn a_change_with_a_mail_gone_by_now_changes_none() {
        let (_tmp, mut conn) = seed_tag_db();
        conn.execute_batch("UPDATE messages SET name = message_id || '~00000000000000000000000000000000';").unwrap();
        let (a, c) = ("a@ex", "c@ex");
        let unread = FastIndex::load(&conn).unwrap();
        let change = |conn: &mut Connection, fast: &FastIndex, query: &str| {
            let edit = TagEdit { query, shown: false, seen: None, change: true, add: &["kept".into()], remove: &[], clock: Clock { now: 0, utc_offset: 0 }, readonly: true };
            let kind = apply_tags_with_index(conn, Some(fast), &edit).map(|done| done.messages_changed).map_err(|err| err.kind());
            (kind, conn.query_row("SELECT count(*) FROM tags WHERE tag = 'kept'", [], |r| r.get::<_, i64>(0)).unwrap())
        };
        conn.execute_batch("DELETE FROM tags WHERE message_id = 3; DELETE FROM messages WHERE id = 3; DELETE FROM threads WHERE id = 3;").unwrap();
        let read = FastIndex::load(&conn).unwrap();
        for fast in [&unread, &read] {
            for query in [format!("id:\"{a}\" or id:\"{c}\""), format!("id:\"{a}\" or thread:\"<{c}>\"")] {
                assert_eq!(change(&mut conn, fast, &query), (Err("not_found"), 0), "{query}");
            }
        }
        // Nor is one passed over that memory has not yet.
        conn.execute_batch("INSERT INTO messages (id, message_id, thread_id, date, from_addr, from_name, to_addr, cc_addr, subject, excluded_mask, name) VALUES (4, 'd@ex', 1, 1, 'd@ex', '', '', '', '', 0, 'd@ex~00000000000000000000000000000000');").unwrap();
        let both = format!("id:\"{a}\" or id:\"d@ex\"");
        assert_eq!(change(&mut conn, &read, &both), (Err("changed"), 0));
        let read = FastIndex::load(&conn).unwrap();
        assert_eq!(change(&mut conn, &read, &both), (Ok(2), 2));
    }
}
