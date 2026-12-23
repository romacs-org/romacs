//! Where a query matched inside threads: which messages (`thread_matches`,
//! for a tree opened from a search), and for a list's rows the newest
//! matching message's line that shows the query's words (`thread_hits`).

use crate::db::eval::{Clock, Scoped};
use crate::db::fast_index::FastIndex;
use crate::db::files::{par_map, paths_of, read_first};
use crate::mime::hit::{Hit, Mode, Needles, find};
use crate::mime::parse_body;
use crate::model::MailError;
use crate::query::parser::Expr;
use rusqlite::Connection;
use serde::Serialize;
use std::sync::RwLock;

/// Bytes of a message file read to find its hit line.
const HIT_HEAD_BYTES: u64 = 64 * 1024;

/// A thread's newest matching message and its hit line.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ThreadHit {
    /// The thread.
    pub thread: i64,
    /// The message the line is from.
    pub message: i64,
    /// Its name.
    pub mail: String,
    /// Its sender, as the index keeps it (`Name <address>`).
    pub author: String,
    /// The line and its words.
    #[serde(flatten)]
    pub hit: Hit,
}

/// The messages of `ids` (a thread's) that `expr` matches, in their order.
///
/// # Errors
/// Returns `MailError::Query` or `MailError::Db`.
pub fn thread_matches(fi: &FastIndex, conn: &Connection, expr: &Expr, clock: Clock, ids: &[i64]) -> Result<Vec<i64>, MailError> {
    let scoped = Scoped::new(fi, conn, expr, clock, true);
    let mut out = Vec::new();
    for &id in ids {
        if scoped.matches(id)? {
            out.push(id);
        }
    }
    Ok(out)
}

/// For each of `threads`, the newest message `expr` matches and the line
/// of its body that shows the query's text terms; threads whose match is
/// in no body line (a header, the subject) are left out, as are all when
/// the query has no text terms.  `fi` is read-locked only to find the
/// messages: their files, read in parallel, are read without it, so a
/// cold disk never holds up a writer, nor the readers queued behind it.
///
/// # Errors
/// Returns `MailError::Query`, `MailError::Db` or, its lock poisoned,
/// `MailError::Internal`.
pub fn thread_hits(fi: &RwLock<FastIndex>, conn: &Connection, expr: &Expr, clock: Clock, threads: &[i64]) -> Result<Vec<ThreadHit>, MailError> {
    let needles = Needles::new(&expr.text_terms(), Mode::Words);
    if needles.is_empty() {
        return Ok(Vec::new());
    }
    let found = {
        let fi = fi.read().map_err(|_| MailError::Internal("index lock poisoned".into()))?;
        newest_matching(&fi, conn, expr, clock, threads)?
    };
    let hits = par_map(&found, |(_, _, _, _, paths)| {
        read_first(paths, HIT_HEAD_BYTES).and_then(|(_, head)| find(&parse_body(&head), &needles))
    });
    Ok(found
        .into_iter()
        .zip(hits)
        .filter_map(|((thread, message, mail, author, _), hit)| hit.map(|hit| ThreadHit { thread, message, mail, author, hit }))
        .collect())
}

/// A matching message: (thread, message, name, sender, files).
type Found = (i64, i64, String, String, Vec<String>);

/// Each of `threads`' newest message `expr` matches.
fn newest_matching(fi: &FastIndex, conn: &Connection, expr: &Expr, clock: Clock, threads: &[i64]) -> Result<Vec<Found>, MailError> {
    let scoped = Scoped::new(fi, conn, expr, clock, true);
    let mut stmt = conn.prepare_cached(
        "SELECT id, name, from_addr FROM messages WHERE thread_id = ?1 ORDER BY date DESC, id DESC",
    )?;
    let mut found = Vec::with_capacity(threads.len());
    for &thread in threads {
        let msgs: Vec<(i64, String, String)> =
            stmt.query_map([thread], |r| r.try_into())?.collect::<Result<_, _>>()?;
        for (id, name, author) in msgs {
            if scoped.matches(id)? {
                found.push((thread, id, name, author, paths_of(conn, id)?));
                break;
            }
        }
    }
    Ok(found)
}
