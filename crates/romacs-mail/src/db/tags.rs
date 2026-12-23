//! Every tag with its thread count, and every folder (`tags`): what the
//! home shows and query completion offers.  Also the tags of one message
//! as its file's flags give them.

use crate::db::eval::Clock;
use crate::db::fast_index::FastIndex;
use crate::db::search::execute_count;
use crate::model::{EXCLUDED_TAGS, MailError, excluded_mask_for_tags};
use rusqlite::{Connection, params};
use serde::Serialize;

/// A tag and how many threads `tag:TAG` finds.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct TagCount {
    /// Tag name.
    pub tag: String,
    /// Threads `count {query: "tag:TAG"}` gives.
    pub threads: i64,
}

/// Every tag by name with its thread count.  A query naming `spam`,
/// `deleted` or `muted` drops only the other two, so those three are
/// counted as `count` counts them; the rest come from one pass over the
/// per-tag thread index, visible threads only.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn tag_counts(
    conn: &Connection,
    fast: Option<&FastIndex>,
    now_unix: i64,
    utc_offset: i64,
) -> Result<Vec<TagCount>, MailError> {
    let mut stmt = conn.prepare_cached(
        "SELECT tag, SUM(visible) FROM thread_tags GROUP BY tag ORDER BY tag",
    )?;
    let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))?;
    let mut out = Vec::new();
    for row in rows {
        let (tag, visible) = row?;
        let threads = if EXCLUDED_TAGS.contains(&tag.as_str()) {
            execute_count(conn, fast, &format!("tag:{tag}"), Clock { now: now_unix, utc_offset })?
        } else {
            visible
        };
        out.push(TagCount { tag, threads });
    }
    Ok(out)
}

/// Every folder a message file is in, by name.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn folders(conn: &Connection) -> Result<Vec<String>, MailError> {
    let mut stmt = conn.prepare_cached("SELECT DISTINCT folder FROM files ORDER BY folder")?;
    let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
    Ok(rows.collect::<Result<_, _>>()?)
}

/// Give message `msg_id` the tags `tags`, and those of its flags.
pub(super) fn add_tags_and_flags(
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

/// The tags Maildir flags say.
pub(super) const FLAGS: [&str; 4] = ["unread", "flagged", "replied", "deleted"];

/// Make the flag tags of message `msg_id` be `flag_tags`.
pub(super) fn sync_maildir_flag_tags(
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
