//! Search execution, result materialization, thread count, and page reads.

use crate::db::eval::{self, Clock};
use crate::db::fast_index::FastIndex;
use crate::model::{MailError, SearchReply, ThreadRow};
use crate::query::compiler::{THREAD_OF, direct_search, first_message_of, messages_of};
use crate::query::date::parse_date_range;
use crate::query::parser::{Expr, Term, parse_query};
use rusqlite::{Connection, types::Value};

/// Parse `query` for the index of `conn` at `clock`: `folder:` alone is the
/// mail of the root, and where that has none it names nothing.
///
/// # Errors
/// Returns `MailError::Query` on a bad query, `MailError::Db` on `SQLite` failure.
pub fn parse_for(conn: &Connection, query: &str, clock: Clock) -> Result<Expr, MailError> {
    let expr = parse_query(query)?;
    for leaf in expr.leaves() {
        if let Expr::Term(Term::Date(spec)) = leaf {
            parse_date_range(spec, clock.now, clock.utc_offset)?;
        }
    }
    if expr.names_root_folder() && !conn.prepare_cached("SELECT 1 FROM files WHERE folder = ''")?.exists([])? {
        return Err(MailError::Query("missing value for folder:".into()));
    }
    Ok(expr)
}

/// Clear all materialized `search_results` rows (called on daemon startup).
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn clear_search_results(conn: &Connection) -> Result<(), MailError> {
    conn.execute("DELETE FROM search_results", [])?;
    Ok(())
}

/// Drop one materialized `search_results` slot.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn drop_search_result(conn: &Connection, search_id: i64) -> Result<(), MailError> {
    conn.execute("DELETE FROM search_results WHERE search_id = ?1", [search_id])?;
    Ok(())
}

/// Convert JSON argument array from `SearchReply` into `rusqlite::types::Value` vec.
#[must_use]
pub fn json_args_to_values(args: &[serde_json::Value]) -> Vec<Value> {
    args.iter()
        .map(|v| match v {
            serde_json::Value::Number(n) => {
                n.as_i64().map_or_else(|| Value::Text(n.to_string()), Value::Integer)
            }
            serde_json::Value::String(s) => Value::Text(s.clone()),
            serde_json::Value::Bool(b) => Value::Integer(i64::from(*b)),
            serde_json::Value::Null => Value::Null,
            other => Value::Text(other.to_string()),
        })
        .collect()
}

/// Compile `query`, materializing into `search_results` when needed, and return `{from, where, args}`.
/// With `limit`, only the newest `limit` threads are materialized and
/// `total` says how many match: a live search's list as one types.
///
/// # Errors
/// Returns `MailError::Query` or `MailError::Db` on failure.
pub fn execute_search(
    conn: &mut Connection,
    fast: &FastIndex,
    query: &str,
    clock: Clock,
    search_id: i64,
    limit: Option<usize>,
) -> Result<SearchReply, MailError> {
    let expr = parse_for(conn, query, clock)?;
    if let Some(reply) = direct_search(&expr) {
        return Ok(reply);
    }
    let messages = eval::matching(fast, conn, &expr, clock, true)?;
    let (threads, total) = fast.newest_threads(&messages, limit);
    insert_threads(conn, search_id, &threads)?;
    Ok(SearchReply {
        mail: first_message_of("search_result_rows"),
        mails: messages_of("search_result_rows"),
        thread: THREAD_OF.into(),
        from: "search_result_rows".into(),
        where_clause: "_search_id = ?".into(),
        args: vec![serde_json::Value::from(search_id)],
        search: Some(search_id),
        total: limit.map(|_| i64::try_from(total).unwrap_or(i64::MAX)),
        seen: (threads.len() == total).then(|| fast.seen(&messages)),
        terms: expr.text_terms(),
    })
}

/// Which messages a search for `query` matches, as `SearchReply` has it.
///
/// # Errors
/// Returns `MailError::Query` or `MailError::Db` on failure.
pub fn seen_by(conn: &Connection, fast: &FastIndex, query: &str, clock: Clock) -> Result<String, MailError> {
    let expr = parse_for(conn, query, clock)?;
    Ok(fast.seen(&eval::matching(fast, conn, &expr, clock, true)?))
}

/// Replace slot `search_id` with `threads`, (newest, id) in list order.
fn insert_threads(conn: &mut Connection, search_id: i64, threads: &[(i64, i64)]) -> Result<(), MailError> {
    let tx = conn.transaction()?;
    tx.execute("DELETE FROM search_results WHERE search_id = ?1", [search_id])?;
    {
        let mut ins = tx.prepare_cached("INSERT INTO search_results (search_id, newest, id) VALUES (?1, ?2, ?3)")?;
        for (newest, tid) in threads {
            ins.execute(rusqlite::params![search_id, newest, tid])?;
        }
    }
    tx.commit()?;
    Ok(())
}

/// Count threads matching `query` (read-only).
///
/// # Errors
/// Returns `MailError::Query` or `MailError::Db` on failure.
pub fn execute_count(
    conn: &Connection,
    fast: &FastIndex,
    query: &str,
    clock: Clock,
) -> Result<i64, MailError> {
    let expr = parse_for(conn, query, clock)?;
    if let Some(reply) = direct_search(&expr) {
        return count_direct(conn, &reply);
    }
    let messages = eval::matching(fast, conn, &expr, clock, true)?;
    Ok(i64::try_from(fast.threads_of(&messages).count()).unwrap_or(i64::MAX))
}

fn count_direct(conn: &Connection, reply: &SearchReply) -> Result<i64, MailError> {
    if reply.from == "thread_tag_rows" && reply.where_clause == "_tag = ? AND _visible = 1" {
        let vals = json_args_to_values(&reply.args);
        let count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM thread_tags WHERE tag = ? AND visible = 1",
            rusqlite::params_from_iter(vals),
            |r| r.get(0),
        )?;
        return Ok(count);
    }
    let sql = if reply.where_clause.is_empty() {
        format!("SELECT COUNT(*) FROM {}", reply.from)
    } else {
        format!("SELECT COUNT(*) FROM {} WHERE {}", reply.from, reply.where_clause)
    };
    let vals = json_args_to_values(&reply.args);
    let count: i64 = conn.query_row(&sql, rusqlite::params_from_iter(vals), |r| r.get(0))?;
    Ok(count)
}

/// Read up to `limit` `ThreadRow`s from a `SearchReply` (ordered by `newest DESC, id ASC`).
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn read_thread_page(
    conn: &Connection,
    reply: &SearchReply,
    limit: usize,
) -> Result<Vec<ThreadRow>, MailError> {
    let where_part = if reply.where_clause.is_empty() {
        String::new()
    } else {
        format!(" WHERE ({})", reply.where_clause)
    };
    let sql = format!(
        "SELECT id, newest, subject, authors, total, unread, tags, attach, {}
         FROM {}{where_part}
         ORDER BY newest DESC, id ASC
         LIMIT {limit}",
        reply.mail, reply.from
    );
    let vals = json_args_to_values(&reply.args);
    let mut rows = Vec::with_capacity(limit);
    collect_rows(conn, &sql, vals, &mut rows)?;
    Ok(rows)
}

fn collect_rows(
    conn: &Connection,
    sql: &str,
    vals: Vec<Value>,
    out: &mut Vec<ThreadRow>,
) -> Result<(), MailError> {
    let mut stmt = conn.prepare(sql)?;
    let iter = stmt.query_map(rusqlite::params_from_iter(vals), |row| {
        Ok(ThreadRow {
            id: row.get(0)?,
            newest: row.get(1)?,
            subject: row.get(2)?,
            authors: row.get(3)?,
            total: row.get(4)?,
            unread: row.get(5)?,
            tags: row.get(6)?,
            attach: row.get(7)?,
            mail: row.get(8)?,
        })
    })?;
    for r in iter {
        out.push(r?);
    }
    Ok(())
}
