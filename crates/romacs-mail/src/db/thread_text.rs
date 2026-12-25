//! A thread's words, for filtering it as one types (`filter`): each
//! message's author and subject, and the lines its author wrote (quotes
//! left out: who said a word, not who quoted it).  Read once per thread
//! and kept, folded, so a keystroke only compares characters.

use crate::db::files::{PATHS, par_map, paths, read_first};
use crate::mime::hit::{Hit, Mode, Needles, find, quoted};
use crate::mime::parse_body;
use crate::model::MailError;
use romacs_core::search_fold::fold;
use rusqlite::Connection;
use serde::Serialize;

/// Bytes of a message file read for its text.
const TEXT_HEAD_BYTES: u64 = 256 * 1024;

/// One message's words.
#[derive(Debug, Clone, Default)]
pub struct MessageText {
    id: i64,
    mail: String,
    /// The lines its author wrote, one `\n` between.
    own: String,
    /// Author name and address, subject, and `own`, folded.
    folded: Vec<char>,
}

/// A thread's messages' words, in index order.
#[derive(Debug, Clone, Default)]
pub struct ThreadText {
    /// The thread.
    pub thread: i64,
    /// Its mails as [`mails`] gives them: what a cached copy is checked against.
    pub mails: Vec<String>,
    messages: Vec<MessageText>,
}

/// A message `filter` keeps, with the line of its own text that holds a
/// word, when one does (the words may be in its author or subject).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct FilterMatch {
    /// The message.
    pub id: i64,
    /// Its name.
    pub mail: String,
    /// Its line.
    #[serde(flatten, skip_serializing_if = "Option::is_none")]
    pub hit: Option<Hit>,
}

/// The names of `thread`'s mails, in index order.
///
/// # Errors
/// Returns `MailError::Db`.
pub fn mails(conn: &Connection, thread: i64) -> Result<Vec<String>, MailError> {
    let mut stmt = conn.prepare_cached("SELECT name FROM messages WHERE thread_id = ?1 ORDER BY id")?;
    Ok(stmt.query_map([thread], |r| r.get(0))?.collect::<Result<_, _>>()?)
}

/// Read `thread`'s messages' words, their files in parallel.
///
/// # Errors
/// Returns `MailError::Db`.
pub fn load(conn: &Connection, thread: i64) -> Result<ThreadText, MailError> {
    let mut stmt = conn.prepare_cached(&format!(
        "SELECT m.id, m.name, m.from_addr, m.subject, {PATHS}
         FROM messages m WHERE m.thread_id = ?1 ORDER BY m.id",
    ))?;
    let rows: Vec<(i64, String, String, String, String)> =
        stmt.query_map([thread], |r| r.try_into())?.collect::<Result<_, _>>()?;
    let messages = par_map(&rows, |(id, mail, from, subject, listed)| {
        let body = read_first(&paths(listed), TEXT_HEAD_BYTES).map(|(_, head)| parse_body(&head)).unwrap_or_default();
        let own: Vec<&str> = body.lines().filter(|l| !l.trim().is_empty() && !quoted(l)).collect();
        let own = own.join("\n");
        let folded = fold(&format!("{from}\n{subject}\n{own}"));
        MessageText { id: *id, mail: mail.clone(), own, folded }
    });
    Ok(ThreadText { thread, mails: rows.into_iter().map(|r| r.1).collect(), messages })
}

/// The messages of `text` that hold every one of `words`, each anywhere
/// in its author, subject or own lines, in index order.
#[must_use]
pub fn filter(text: &ThreadText, words: &[String]) -> Vec<FilterMatch> {
    let needles = Needles::new(words, Mode::Substring);
    text.messages
        .iter()
        .filter(|m| needles.all_in_folded(&m.folded))
        .map(|m| FilterMatch { id: m.id, mail: m.mail.clone(), hit: find(&m.own, &needles) })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text(own: &[(&str, &str)]) -> ThreadText {
        let messages = own
            .iter()
            .enumerate()
            .map(|(i, (from, body))| MessageText {
                id: i64::try_from(i).unwrap(),
                mail: format!("m{i}@example.org"),
                own: (*body).to_owned(),
                folded: fold(&format!("{from}\nSubject\n{body}")),
            })
            .collect();
        ThreadText { thread: 1, mails: Vec::new(), messages }
    }

    #[test]
    fn every_word_somewhere_with_the_body_line() {
        let t = text(&[("Ann <ann@example.org>", "I like dash.el"), ("Bob <bob@example.org>", "Seq is enough"), ("Ann <ann@example.org>", "no")]);
        let m = filter(&t, &["dash".into()]);
        assert_eq!(m.len(), 1);
        assert_eq!(m[0].hit.as_ref().unwrap().spans, [(7, 11)]);
        let ann = filter(&t, &["ann".into()]);
        assert_eq!(ann.iter().map(|m| m.id).collect::<Vec<_>>(), [0, 2]);
        assert!(ann[1].hit.is_none());
        assert_eq!(filter(&t, &["ann".into(), "like".into()]).len(), 1);
    }
}
