//! Which mail is which.  Whoever writes a mail chooses its Message-ID, so
//! different mails can have one; files that agree in it, the sender's address
//! and the date are copies of one mail.  Its name, the Message-ID and a stamp
//! of the other two, comes from the mail alone: an index built again gives it
//! the same, and no other mail gets it.

use crate::model::MailError;
use crate::query::parser::{Expr, Term};
use rusqlite::Connection;
use sha2::{Digest, Sha256};

/// Hex digits of a stamp.
const STAMP: usize = 32;

/// Mails an error names.
const NAMED: usize = 5;

/// The name of the mail with `message_id`, `senders` as `mime` writes them,
/// and `date`, none when it says none that can be read.
#[must_use]
pub fn name(message_id: &str, senders: &str, date: Option<i64>) -> String {
    let date = date.map_or_else(String::new, |date| date.to_string());
    let stamp = Sha256::digest(format!("{senders}\n{date}"));
    format!("{message_id}~{}", &data_encoding::HEXLOWER.encode(&stamp)[..STAMP])
}

/// A number for `name`, to tell sets of mails apart by their sum.
#[must_use]
pub fn mark(name: &str) -> u64 {
    let digest = Sha256::digest(name);
    digest.iter().take(8).fold(0, |mark, &byte| mark << 8 | u64::from(byte))
}

/// The Message-ID in `name`, or nothing when that is not a mail's name.
#[must_use]
pub fn message_id(name: &str) -> Option<&str> {
    let (id, stamp) = name.rsplit_once('~')?;
    (stamp.len() == STAMP && stamp.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))).then_some(id)
}

/// What one pair of angle brackets around `text` holds.  An id can have
/// brackets of its own, so no more than the pair goes.
#[must_use]
pub fn bracketed(text: &str) -> Option<&str> {
    text.strip_prefix('<')?.strip_suffix('>')
}

/// SQL, and what it takes, for rows of `messages` that `text` names.  Its form
/// alone says how, for whoever writes a Message-ID can make it another mail's
/// name: in brackets it is a Message-ID, and else what looks like a name is
/// one, also when its mail is gone, and other text a Message-ID.
#[must_use]
pub fn condition(text: &str) -> (&'static str, Vec<String>) {
    match bracketed(text) {
        None if message_id(text).is_some() => ("name = ?", vec![text.to_owned()]),
        id => with_id(id.unwrap_or(text)),
    }
}

/// [`condition`] for a Message-ID alone.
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
            let id = bracketed(text).unwrap_or(text);
            Err(MailError::Invalid(format!("{} mails have the Message-ID <{id}>, use the name of one: {}", several.len(), said.join("; "))))
        }
    }
}

/// The error when `text` names no mail.
#[must_use]
pub fn no_mail(text: &str) -> MailError {
    MailError::NotFound(format!("no mail has the Message-ID <{}>", bracketed(text).or_else(|| message_id(text)).unwrap_or(text)))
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

/// The numbers of the mails each `id:` in `expr` names.  Refuse a change by it
/// when an `id:` or `thread:` in it names no mail, or an `id:` several.
///
/// # Errors
/// As [`the_mail`].
pub fn refuse_gone(conn: &Connection, expr: &Expr) -> Result<Vec<i64>, MailError> {
    let mut mails = Vec::new();
    for term in expr.leaves() {
        match term {
            Expr::Term(Term::Id(id)) => mails.push(the_mail(conn, id)?),
            Expr::Term(Term::ThreadOf(id)) if named(conn, id)?.is_empty() => return Err(no_mail(id)),
            _ => {}
        }
    }
    Ok(mails)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mime::{parse_for_index, senders_of_stored};

    /// Names are kept: were they made otherwise one day, those kept in an
    /// index, a desktop or a draft would name nothing.
    #[test]
    fn a_mail_has_the_name_it_always_had() {
        for (from, date, stamp) in [
            ("Ann <Ann@Example.org>", "Thu, 03 Dec 2026 10:00:00 +0000", "ce18dbaa486f4e39f3b8d9a921149601"),
            ("\"Doe, Ann\" <ann@example.org>", "Thu, 03 Dec 2026 12:00:00 +0200", "ce18dbaa486f4e39f3b8d9a921149601"),
            ("ann@example.org", "3 Dec 2026 10:00:00 GMT", "ce18dbaa486f4e39f3b8d9a921149601"),
            ("=?utf-8?q?=C3=84nn?= <ann@example.org>", "Thu, 03 Dec 2026 10:00:01 +0000", "506d6fb58bbd2989ef601ebf87d29a7d"),
            ("ann@example.org, bob@example.org", "Thu, 03 Dec 2026 10:00:00 +0000", "dc316f480ff4b164447f2254df5e140e"),
            ("Team: ann@example.org, bob@example.org;", "Thu, 03 Dec 2026 10:00:00 +0000", "dc316f480ff4b164447f2254df5e140e"),
            ("\"ann@example.org,\" <\"a b\"@evil.example>", "Thu, 03 Dec 2026 10:00:00 +0000", "98ca56ea779279aa13b1a96e1377de09"),
            ("\"x <ann@example.org>, y\" <\"a,b\"@evil.example>", "Thu, 03 Dec 2026 10:00:00 +0000", "f53629140a4972b9265446e47c8bda70"),
        ] {
            let mail = parse_for_index(format!("Message-ID: <a@x>\r\nFrom: {from}\r\nDate: {date}\r\n\r\nText\r\n").as_bytes());
            let name = name(&mail.message_id, &mail.senders, mail.date);
            assert_eq!(name, format!("a@x~{stamp}"), "{from} {date} {mail:?}");
            assert_eq!(message_id(&name), Some("a@x"));
        }
        for text in ["a@x", "", "~", "a~0123456789abcdef", "a~0123456789ABCDEF0123456789ABCDEF", "a~0123456789abcdef0123456789abcdef0"] {
            assert_eq!(message_id(text), None, "{text}");
        }
    }

    /// What an index of before has is one address or several: only what can be
    /// one alone is taken for the sender.
    #[test]
    fn a_stored_sender_is_taken_only_when_it_is_plain() {
        for (from, plain) in [
            ("ann@example.org", true),
            ("Ann Doe <Ann@example.org>", true),
            ("Doe, Ann <ann@example.org>", false),
            ("ann@example.org, <a b@evil.example>", false),
            ("ann@example.org, bob@example.org", false),
            ("x <a b@evil.example>", false),
            ("Ann <ann@example.org> <x>", false),
            ("Ann", false),
        ] {
            assert_eq!(senders_of_stored(from) == "ann@example.org", plain, "{from}");
        }
    }
}
