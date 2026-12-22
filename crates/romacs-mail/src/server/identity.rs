//! Which mail a request is about.  A number is the index's own: a rebuilt
//! index, or a message that comes after one that went, gives it to other
//! mail.  Its name is always the same mail's (`db::name`), so a client that
//! said `client` uses only those; editors of before still send numbers.

use crate::db::name::{named, no_mail, the_mail};
use crate::model::MailError;
use crate::query::parser::{Expr, Term, parse_query};
use rusqlite::Connection;
use serde_json::Value;

/// The number `params` give for `message` now: as it is, or that of the one
/// mail with the name or Message-ID they give.
pub(super) fn message(conn: &Connection, params: &Value) -> Result<i64, MailError> {
    match params["message"].as_str() {
        Some(text) => the_mail(conn, text),
        None => super::req_i64(params, "message"),
    }
}

/// The number of the thread `params` give: as it is, by any of its mails, or
/// by a list of them, of which the first there is counts.
pub(super) fn thread(conn: &Connection, params: &Value) -> Result<i64, MailError> {
    let one = std::slice::from_ref(&params["thread"]);
    let names: Vec<&str> = params["thread"].as_array().map_or(one, Vec::as_slice).iter().filter_map(Value::as_str).collect();
    let Some(first) = names.first() else {
        return super::req_i64(params, "thread");
    };
    for text in &names {
        // Mails with one Message-ID are in one thread.
        if let Some((_, thread)) = named(conn, text)?.first() {
            return Ok(*thread);
        }
    }
    Err(no_mail(first))
}

/// Refuse `params` that name mail by number, also inside their query.
pub(super) fn refuse_numbers(params: &Value) -> Result<(), MailError> {
    let numbered = |key: &str| {
        // A query that does not parse is its handler's to explain.
        params[key].as_str().and_then(|query| parse_query(query).ok()).is_some_and(|expr| expr.leaves().iter().any(|leaf| matches!(leaf, Expr::Term(Term::Thread(_)))))
    };
    if params["message"].is_number() || params["thread"].is_number() || numbered("query") || numbered("change") {
        return Err(MailError::Invalid(
            "a thread or message number can be another mail's by now: search again and use the \
             Message-ID (thread:\"<ID>\" or id:\"<ID>\" in a query)"
                .into(),
        ));
    }
    Ok(())
}
