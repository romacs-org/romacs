//! Thread display (`show`), MIME attachment extraction (`part`) and the
//! hardened HTML document (`html`).

use crate::db::files::{self, PATHS, paths_of, read_first};
use crate::db::name;
use crate::mime::{HtmlPrivacyPolicy, extract_html_document, extract_part, parse_for_show};
use crate::model::{MAX_INLINE_BODY_BYTES, MAX_LINE_BYTES, MailError, ShowMessage};
use crate::temp_files;
use rusqlite::Connection;
use std::path::{Path, PathBuf};

/// Reserve headroom for the JSON-RPC envelope around `{"messages":[...]}`.
const SHOW_REPLY_BUDGET: usize = MAX_LINE_BYTES - 512;

struct DbMsgRow {
    id: i64,
    thread: i64,
    mail: String,
    date: i64,
    from_addr: String,
    to_addr: String,
    cc_addr: String,
    subject: String,
    encrypted: bool,
    signed: bool,
    paths: String,
}

/// Messages as they were read, oldest first.
pub struct Shown {
    messages: Vec<ShowMessage>,
}

impl Shown {
    fn read(conn: &Connection, rows: Vec<DbMsgRow>) -> Result<Self, MailError> {
        Ok(Self { messages: rows.into_iter().map(|row| show_row(conn, row)).collect::<Result<_, _>>()? })
    }

    /// The messages as one reply can hold them: bodies over 256 KiB, and the
    /// longest of more than fit together, are written to files below `tmp_dir`.
    ///
    /// # Errors
    /// Returns `MailError::Io`.
    pub fn into_reply(mut self, tmp_dir: &Path) -> Result<Vec<ShowMessage>, MailError> {
        for shown in &mut self.messages {
            if let Some(body) = shown.body.take_if(|body| body.len() > MAX_INLINE_BODY_BYTES) {
                shown.body_file = Some(write_body_tmp(shown.id, &body, tmp_dir)?);
            }
        }
        enforce_show_line_budget(&mut self.messages, tmp_dir)?;
        Ok(self.messages)
    }
}

/// All messages in `thread_id`.
///
/// # Errors
/// Returns `MailError::NotFound` or `MailError::Db`.
pub fn show_thread(conn: &Connection, thread_id: i64) -> Result<Shown, MailError> {
    let db_rows = load_messages(conn, "thread_id", thread_id)?;
    if db_rows.is_empty() {
        return Err(MailError::NotFound(format!("thread {thread_id} not found")));
    }
    Shown::read(conn, db_rows)
}

/// The one message `msg_id`, as `show_thread` returns each.
///
/// # Errors
/// Returns `MailError::NotFound` or `MailError::Db`.
pub fn show_message(conn: &Connection, msg_id: i64) -> Result<Shown, MailError> {
    let db_rows = load_messages(conn, "id", msg_id)?;
    if db_rows.is_empty() {
        return Err(MailError::NotFound(format!("message {msg_id} not found")));
    }
    Shown::read(conn, db_rows)
}

/// The message of `row`, with a body when a file of it can be read: `digest`
/// and `path` are that file's, else empty.
fn show_row(conn: &Connection, row: DbMsgRow) -> Result<ShowMessage, MailError> {
    let mut shown = ShowMessage {
        id: row.id,
        thread: row.thread,
        message_id: name::message_id(&row.mail).unwrap_or(&row.mail).to_owned(),
        mail: row.mail,
        date: row.date,
        from: row.from_addr,
        to: row.to_addr,
        cc: row.cc_addr,
        subject: row.subject,
        tags: load_message_tags(conn, row.id)?,
        path: String::new(),
        digest: String::new(),
        body: Some(String::new()),
        body_file: None,
        encrypted: row.encrypted,
        signed: row.signed,
        has_html: false,
        attachments: Vec::new(),
    };
    if let Some((path, bytes)) = read_first(&files::paths(&row.paths), u64::MAX) {
        let parsed = parse_for_show(&bytes);
        shown.to = parsed.envelope.to;
        shown.cc = parsed.envelope.cc;
        shown.subject = parsed.envelope.subject;
        shown.digest = files::digest(&bytes);
        path.clone_into(&mut shown.path);
        shown.body = Some(parsed.body);
        shown.encrypted = parsed.encrypted;
        shown.signed = parsed.signed;
        shown.has_html = parsed.has_html;
        shown.attachments = parsed.attachments;
    }
    Ok(shown)
}

/// Writer that counts serialized JSON bytes without allocating a DOM or String.
struct ByteCounter(usize);

impl std::io::Write for ByteCounter {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0 += buf.len();
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

#[derive(serde::Serialize)]
struct ShowEnvelope<'a> {
    messages: &'a [ShowMessage],
}

fn serialized_envelope_len(msgs: &[ShowMessage]) -> Result<usize, MailError> {
    let mut counter = ByteCounter(0);
    serde_json::to_writer(&mut counter, &ShowEnvelope { messages: msgs })?;
    Ok(counter.0)
}

/// Exact byte length of `s` serialized as a JSON string by `serde_json`.
fn json_string_len(s: &str) -> usize {
    let mut len = 2 + s.len();
    for &b in s.as_bytes() {
        match b {
            b'"' | b'\\' | 0x08 | 0x0c | b'\n' | b'\r' | b'\t' => len += 1,
            0x00..=0x1f => len += 5,
            _ => {}
        }
    }
    len
}

/// Ensure the serialized `show` reply fits under `MAX_LINE_BYTES` by spilling the largest
/// remaining inline bodies to `body_file` until within budget.
fn enforce_show_line_budget(msgs: &mut [ShowMessage], tmp_dir: &Path) -> Result<(), MailError> {
    let mut total = serialized_envelope_len(msgs)?;
    if total <= SHOW_REPLY_BUDGET {
        return Ok(());
    }
    let mut candidates: Vec<(usize, usize)> = msgs
        .iter()
        .enumerate()
        .filter_map(|(i, m)| m.body.as_ref().filter(|b| !b.is_empty()).map(|b| (i, b.len())))
        .collect();
    // Match `Iterator::max_by_key` tie-breaking: larger length first, then later index.
    candidates.sort_unstable_by(|a, b| b.1.cmp(&a.1).then_with(|| b.0.cmp(&a.0)));
    for (idx, _) in candidates {
        if total <= SHOW_REPLY_BUDGET {
            break;
        }
        let old_bf_len = msgs[idx].body_file.as_deref().map_or(4, json_string_len);
        let Some(body) = msgs[idx].body.take() else {
            continue;
        };
        let old_body_len = json_string_len(&body);
        let file_path = write_body_tmp(msgs[idx].id, &body, tmp_dir)?;
        let new_bf_len = json_string_len(&file_path);
        msgs[idx].body_file = Some(file_path);
        total = total + 4 + new_bf_len - old_body_len - old_bf_len;
    }
    debug_assert_eq!(total, serialized_envelope_len(msgs).unwrap_or(total));
    Ok(())
}

fn write_body_tmp(msg_id: i64, body: &str, tmp_dir: &Path) -> Result<String, MailError> {
    let path = temp_files::write(tmp_dir, &format!("body-{msg_id}"), ".txt", body.as_bytes())?;
    Ok(path.to_string_lossy().into_owned())
}

/// Extract 1-based MIME attachment `part_no` from `message_id` to a file below `tmp_dir` and return its path.
/// With `digest`, `show`'s, only that file of the message will do.
///
/// # Errors
/// Returns `MailError::NotFound`, `MailError::Db`, or `MailError::Io`.
pub fn extract_message_part(
    conn: &Connection,
    message_id: i64,
    digest: Option<&str>,
    part_no: usize,
    tmp_dir: &Path,
) -> Result<PathBuf, MailError> {
    let bytes = message_bytes(conn, message_id, digest)?;
    let extracted = extract_part(&bytes, part_no).ok_or_else(|| {
        MailError::NotFound(format!("part {part_no} not found in message {message_id}"))
    })?;
    let tail = format!("-{}", sanitize_filename(&extracted.name));
    temp_files::write(tmp_dir, &format!("part-{message_id}-{part_no}"), &tail, &extracted.data)
}

/// Write `message_id`'s hardened HTML document under `policy` to a unique
/// private (0600) file below `tmp_dir` and return its path.  `digest` is as in
/// [`extract_message_part`].
///
/// # Errors
/// Returns `MailError::NotFound` (no such message, or no HTML part),
/// `MailError::Db`, or `MailError::Io`.
pub fn extract_message_html(
    conn: &Connection,
    message_id: i64,
    digest: Option<&str>,
    policy: HtmlPrivacyPolicy,
    tmp_dir: &Path,
) -> Result<PathBuf, MailError> {
    let bytes = message_bytes(conn, message_id, digest)?;
    let html = extract_html_document(&bytes, policy)
        .ok_or_else(|| MailError::NotFound(format!("message {message_id} has no HTML part")))?;
    temp_files::write(tmp_dir, &format!("html-{message_id}"), ".html", html.as_bytes())
}

/// Messages whose `column` (`thread_id` or `id`) is `value`, oldest first.
fn load_messages(conn: &Connection, column: &str, value: i64) -> Result<Vec<DbMsgRow>, MailError> {
    let mut stmt = conn.prepare_cached(&format!(
        "SELECT id, thread_id, name, date, from_addr, to_addr, cc_addr, subject, encrypted, signed, {PATHS}
         FROM messages m WHERE {column} = ?1 ORDER BY date ASC, id ASC"
    ))?;
    let iter = stmt.query_map([value], |r| {
        Ok(DbMsgRow {
            id: r.get(0)?,
            thread: r.get(1)?,
            mail: r.get(2)?,
            date: r.get(3)?,
            from_addr: r.get(4)?,
            to_addr: r.get(5)?,
            cc_addr: r.get(6)?,
            subject: r.get(7)?,
            encrypted: r.get::<_, i64>(8)? != 0,
            signed: r.get::<_, i64>(9)? != 0,
            paths: r.get(10)?,
        })
    })?;
    let mut out = Vec::new();
    for item in iter {
        out.push(item?);
    }
    Ok(out)
}

fn load_message_tags(conn: &Connection, msg_id: i64) -> Result<Vec<String>, MailError> {
    let mut stmt =
        conn.prepare_cached("SELECT tag FROM tags WHERE message_id = ?1 ORDER BY tag ASC")?;
    let iter = stmt.query_map([msg_id], |r| r.get::<_, String>(0))?;
    let mut tags = Vec::new();
    for t in iter {
        tags.push(t?);
    }
    Ok(tags)
}

/// A file of message `msg_id`: the one with `digest`, else the one `show` reads.
fn message_bytes(conn: &Connection, msg_id: i64, digest: Option<&str>) -> Result<Vec<u8>, MailError> {
    let paths = paths_of(conn, msg_id)?;
    let found = match digest {
        None => read_first(&paths, u64::MAX).map(|(_, bytes)| bytes),
        Some(digest) => paths.iter().filter_map(|path| std::fs::read(path).ok()).find(|bytes| files::digest(bytes) == digest),
    };
    found.ok_or_else(|| MailError::NotFound("the file this message was read from is gone: read it again".into()))
}

/// Bytes kept of an attachment's name, its extension among them: a file's can
/// have 255, and a temporary one has a few of its own.
const NAME_BYTES: usize = 200;

fn sanitize_filename(name: &str) -> String {
    let base = Path::new(name)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("attachment");
    let clean: String = base
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .collect();
    if clean.is_empty() || clean == "." || clean == ".." {
        "attachment".into()
    } else if clean.len() > NAME_BYTES {
        let end = clean.rfind('.').filter(|dot| clean.len() - dot <= NAME_BYTES / 2).unwrap_or(clean.len());
        format!("{}{}", &clean[..NAME_BYTES - (clean.len() - end)], &clean[end..])
    } else {
        clean
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_show_msg(id: i64, body: &str) -> ShowMessage {
        ShowMessage {
            id,
            thread: 1,
            message_id: format!("m{id}@example.org"),
            mail: format!("m{id}"),
            date: id,
            from: "Ann <ann@example.org>".into(),
            to: "Bob <bob@example.org>".into(),
            cc: String::new(),
            subject: "Budget test".into(),
            tags: vec!["inbox".into()],
            path: format!("/mail/{id}.eml"),
            digest: String::new(),
            body: Some(body.into()),
            body_file: None,
            encrypted: false,
            signed: false,
            has_html: false,
            attachments: Vec::new(),
        }
    }

    #[test]
    fn json_string_len_matches_serde_json_for_all_ascii_and_utf8() {
        let mut all_ascii = String::new();
        for b in 0u8..=127 {
            all_ascii.push(b as char);
        }
        let samples = [
            "",
            "plain ascii",
            "quotes \" and \\ backslash",
            "controls \x00\x01\x07\x08\x09\x0a\x0b\x0c\x0d\x1f",
            "unicode αβγ 日本語 🚀",
            &all_ascii,
        ];
        for s in samples {
            let expected = serde_json::to_string(s).expect("serialize").len();
            assert_eq!(json_string_len(s), expected, "mismatch for {s:?}");
        }
    }

    #[test]
    fn enforce_show_line_budget_spills_largest_bodies_to_exact_budget() {
        let dir = tempfile::tempdir().expect("tempdir");
        // 10 messages of 150 KiB each (~1.5 MiB > 1 MiB budget), including escaped chars.
        let big = "line\"\\\n\x01".repeat(18_000);
        let small = "keep inline".to_owned();
        let mut msgs: Vec<ShowMessage> = (0..10).map(|i| make_show_msg(i, &big)).collect();
        msgs.push(make_show_msg(10, &small));

        enforce_show_line_budget(&mut msgs, dir.path()).expect("enforce");
        let serialized = serde_json::json!({ "messages": &msgs }).to_string();
        assert!(serialized.len() <= SHOW_REPLY_BUDGET);
        // Smallest message stays inline; ties among equal-length big messages spill highest index first.
        assert_eq!(msgs[10].body.as_deref(), Some(small.as_str()));
        assert!(msgs[10].body_file.is_none());
        let spilled_count = msgs.iter().filter(|m| m.body.is_none()).count();
        assert!((4..10).contains(&spilled_count));
        let (inline, spilled) = msgs[..10].split_at(10 - spilled_count);
        for msg in inline {
            assert_eq!(msg.body.as_deref(), Some(big.as_str()));
            assert!(msg.body_file.is_none());
        }
        for msg in spilled {
            assert!(msg.body.is_none());
            let path = msg.body_file.as_ref().expect("path");
            assert_eq!(std::fs::read_to_string(path).expect("read"), big);
        }
    }
}
