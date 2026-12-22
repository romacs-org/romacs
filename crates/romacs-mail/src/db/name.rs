//! Which mail is which.  Whoever writes a mail chooses its Message-ID, so
//! different mails can have one; files that agree in it, the sender's address
//! and the date are copies of one mail.  Its name, the Message-ID and a stamp
//! of the other two, comes from the mail alone: an index built again gives it
//! the same, and no other mail gets it.

use crate::db::files::digest;
use crate::mime::normalize_address;
use crate::model::MailError;
use crate::query::parser::{Expr, Term};
use rusqlite::Connection;

/// Hex digits of a stamp.
const STAMP: usize = 20;

/// Mails an error names.
const NAMED: usize = 5;

/// The name of the mail with `message_id`, the `From` header `from` as the
/// index has it, and `date`, none when it says none that can be read.
#[must_use]
pub fn name(message_id: &str, from: &str, date: Option<i64>) -> String {
    let addresses: Vec<String> = from.split(',').filter_map(normalize_address).collect();
    let sender = if addresses.is_empty() { from.trim().to_lowercase() } else { addresses.join(",") };
    let date = date.map_or_else(String::new, |date| date.to_string());
    format!("{message_id}~{}", &digest(format!("{sender}\n{date}").as_bytes())[..STAMP])
}

/// The Message-ID in `name`, or nothing when that is not a mail's name.
#[must_use]
pub fn message_id(name: &str) -> Option<&str> {
    let (id, stamp) = name.rsplit_once('~')?;
    (stamp.len() == STAMP && stamp.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))).then_some(id)
}

/// SQL, and what it takes, for rows of `messages` that `text` names: the one
/// mail of that name, or every mail with that Message-ID.
#[must_use]
pub fn condition(text: &str) -> (&'static str, Vec<String>) {
    if message_id(text).is_some() {
        ("name = ?", vec![text.to_owned()])
    } else {
        with_id(text)
    }
}

/// [`condition`] for a Message-ID, whatever it looks like.
fn with_id(id: &str) -> (&'static str, Vec<String>) {
    // The names between are those that go on after `ID~`.
    ("(name > ? AND name < ? AND length(name) = length(?))", vec![format!("{id}~"), format!("{id}\u{7f}"), format!("{id}~{:STAMP$}", "")])
}

/// The number and thread of each mail `text` names, the oldest first.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn named(conn: &Connection, text: &str) -> Result<Vec<(i64, i64)>, MailError> {
    find(conn, condition(text))
}

/// The number and thread of each mail with the Message-ID `id`.
///
/// # Errors
/// Returns `MailError::Db` on `SQLite` failure.
pub fn mails_with_id(conn: &Connection, id: &str) -> Result<Vec<(i64, i64)>, MailError> {
    find(conn, with_id(id))
}

fn find(conn: &Connection, (sql, args): (&str, Vec<String>)) -> Result<Vec<(i64, i64)>, MailError> {
    let mut stmt = conn.prepare_cached(&format!("SELECT id, thread_id FROM messages WHERE {sql} ORDER BY date, name"))?;
    Ok(stmt.query_map(rusqlite::params_from_iter(args), |r| r.try_into())?.collect::<Result<_, _>>()?)
}

/// The number of the one mail `text` names.
///
/// # Errors
/// `MailError::NotFound` without one, `MailError::Invalid`, which names them,
/// when several have that Message-ID, or `MailError::Db`.
pub fn the_mail(conn: &Connection, text: &str) -> Result<i64, MailError> {
    match named(conn, text)?.as_slice() {
        [] => Err(no_mail(text)),
        [(id, _)] => Ok(*id),
        several => {
            let mut row = conn.prepare_cached("SELECT name || ' from ' || from_addr FROM messages WHERE id = ?1")?;
            let said: Vec<String> = several.iter().take(NAMED).map(|(id, _)| row.query_row([id], |r| r.get(0))).collect::<Result<_, _>>()?;
            Err(MailError::Invalid(format!("{} mails have the Message-ID <{text}>, use the name of one: {}", several.len(), said.join("; "))))
        }
    }
}

/// The error when `text` names no mail.
#[must_use]
pub fn no_mail(text: &str) -> MailError {
    MailError::NotFound(format!("no mail has the Message-ID <{}>", message_id(text).unwrap_or(text)))
}

/// Refuse a change by `expr` when an `id:` in it is of several mails.
///
/// # Errors
/// As [`the_mail`] when there are several.
pub fn refuse_several(conn: &Connection, expr: &Expr) -> Result<(), MailError> {
    for term in expr.leaves() {
        if let Expr::Term(Term::Id(id)) = term
            && let Err(err @ (MailError::Invalid(_) | MailError::Db(_))) = the_mail(conn, id)
        {
            return Err(err);
        }
    }
    Ok(())
}

/// Refuse a change by `expr` when an `id:` or `thread:` in it names no mail,
/// or an `id:` several.
///
/// # Errors
/// As [`the_mail`].
pub fn refuse_gone(conn: &Connection, expr: &Expr) -> Result<(), MailError> {
    for term in expr.leaves() {
        match term {
            Expr::Term(Term::Id(id)) => drop(the_mail(conn, id)?),
            Expr::Term(Term::ThreadOf(id)) if named(conn, id)?.is_empty() => return Err(no_mail(id)),
            _ => {}
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mime::parse_for_index;

    /// Names are kept: were they made otherwise one day, those kept in an
    /// index, a desktop or a draft would name nothing.
    #[test]
    fn a_mail_has_the_name_it_always_had() {
        for (from, date, stamp) in [
            ("Ann <Ann@Example.org>", "Thu, 03 Dec 2026 10:00:00 +0000", "a8aa6a122aac97aa986e"),
            ("\"Doe, Ann\" <ann@example.org>", "Thu, 03 Dec 2026 12:00:00 +0200", "a8aa6a122aac97aa986e"),
            ("ann@example.org", "3 Dec 2026 10:00:00 GMT", "a8aa6a122aac97aa986e"),
            ("=?utf-8?q?=C3=84nn?= <ann@example.org>", "Thu, 03 Dec 2026 10:00:01 +0000", "e04fc987e71336093d00"),
            ("ann@example.org, bob@example.org", "Thu, 03 Dec 2026 10:00:00 +0000", "684be90d0cfcd1927379"),
            ("Ann", "unknown", "03f746507415a9e55f5e"),
        ] {
            let mail = parse_for_index(format!("Message-ID: <a@x>\r\nFrom: {from}\r\nDate: {date}\r\n\r\nText\r\n").as_bytes());
            let name = name(&mail.message_id, &mail.from_addr, mail.date);
            assert_eq!(name, format!("a@x~{stamp}"), "{from} {date} {mail:?}");
            assert_eq!(message_id(&name), Some("a@x"));
        }
        for text in ["a@x", "", "~", "a~0123456789", "a~0123456789ABCDEF0123", "a~0123456789abcdef01234"] {
            assert_eq!(message_id(text), None, "{text}");
        }
    }
}
