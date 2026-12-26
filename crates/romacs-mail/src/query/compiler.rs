//! What a query (`Expr`) is in SQL: a relation that already lists its threads,
//! or an FTS5 `MATCH` expression.  The rest of it `db::eval` finds in memory.

use crate::model::{EXCLUDED_TAGS, SearchReply, excluded_tag_bit};
use crate::query::parser::{Expr, Term};
use rustc_hash::FxHashSet;

/// The column of the relation `from` that names a thread: the name of its
/// first message.
pub(crate) fn first_message_of(from: &str) -> String {
    format!("(SELECT m.name FROM messages m WHERE m.thread_id = {from}.id ORDER BY m.date, m.id LIMIT 1)")
}

/// The column of the relation `from` that names all messages of a thread.
pub(crate) fn messages_of(from: &str) -> String {
    format!("(SELECT json_group_array(m.name) FROM messages m WHERE m.thread_id = {from}.id)")
}

/// SQL that, given a mail's name, selects the thread it is in, the `id` of
/// every relation `from` can be.
pub(crate) const THREAD_OF: &str = "SELECT thread_id FROM messages WHERE name = ?";

/// The relation with the threads of `expr`, if one is kept: all mail, or a tag
/// that hides none.
#[must_use]
pub fn direct_search(expr: &Expr) -> Option<SearchReply> {
    match expr {
        Expr::All => Some(SearchReply {
            mail: first_message_of("threads"),
            mails: messages_of("threads"),
            thread: THREAD_OF.into(),
            from: "threads".into(),
            where_clause: "visible = 1".into(),
            args: Vec::new(),
            search: None,
            total: None,
            seen: None,
            terms: Vec::new(),
        }),
        Expr::Term(Term::Tag(tag)) if !EXCLUDED_TAGS.contains(&tag.as_str()) => Some(SearchReply {
            mail: first_message_of("thread_tag_rows"),
            mails: messages_of("thread_tag_rows"),
            thread: THREAD_OF.into(),
            from: "thread_tag_rows".into(),
            where_clause: "_tag = ? AND _visible = 1".into(),
            args: vec![serde_json::Value::from(tag.as_str())],
            search: None,
            total: None,
            seen: None,
            terms: Vec::new(),
        }),
        _ => None,
    }
}

/// The one FTS5 `MATCH` expression `expr` is, when it is only text terms.
pub(crate) fn try_pure_fts_match(expr: &Expr) -> Option<String> {
    match expr {
        Expr::Term(t) => term_to_fts(t),
        Expr::And(items) => {
            let mut clauses = Vec::with_capacity(items.len());
            // FTS5's AND binds tighter than OR: an OR among the children
            // must stay one child.
            for item in items {
                clauses.push(format!("({})", try_pure_fts_match(item)?));
            }
            Some(clauses.join(" AND "))
        }
        Expr::Or(items) => {
            let mut clauses = Vec::with_capacity(items.len());
            for item in items {
                clauses.push(format!("({})", try_pure_fts_match(item)?));
            }
            Some(clauses.join(" OR "))
        }
        Expr::All | Expr::Not(_) => None,
    }
}

/// The excluded tags (`spam`, `deleted`, `muted`) `expr` does not name, as a mask.
pub(crate) fn compute_excl_mask(expr: &Expr) -> u8 {
    let mut named_tags = FxHashSet::default();
    collect_named_tags(expr, &mut named_tags);
    EXCLUDED_TAGS
        .iter()
        .filter(|&&t| !named_tags.contains(t))
        .fold(0u8, |acc, &t| acc | excluded_tag_bit(t))
}

/// Shortest `from:`/`to:` value matched as a prefix: shorter ones would
/// expand to most of the index's words (`"m"*` reads 176K documents).
const ADDRESS_PREFIX_MIN: usize = 3;

fn term_to_fts(term: &Term) -> Option<String> {
    match term {
        Term::From(v) => format_fts_column("from_addr", &address_prefix(v)),
        Term::To(v) => format_fts_column("to_addr", &address_prefix(v)),
        Term::Subject(v) => format_fts_column("subject", v),
        Term::Text(v) => format_fts_text(v),
        Term::Phrase(v) => format_fts_phrase(v),
        Term::Tag(_) | Term::Date(_) | Term::Folder(_) | Term::Id(_) | Term::Thread(_) | Term::ThreadOf(_) => None,
    }
}

/// A `from:`/`to:` value as a prefix: a partial name or address finds
/// the people it starts (`from:kamen` finds Kamens), as one types it.
fn address_prefix(raw: &str) -> String {
    let alnum = raw.chars().filter(|c| c.is_alphanumeric()).count();
    if raw.ends_with('*') || alnum < ADDRESS_PREFIX_MIN {
        raw.to_owned()
    } else {
        format!("{raw}*")
    }
}

fn format_fts_column(col: &str, raw: &str) -> Option<String> {
    let inner = format_fts_text(raw)?;
    Some(format!("{col} : {inner}"))
}

fn format_fts_text(raw: &str) -> Option<String> {
    let prefix_star = raw.ends_with('*');
    let stripped = raw.trim_end_matches('*');
    if !stripped.chars().any(char::is_alphanumeric) {
        return None;
    }
    let escaped = stripped.replace('"', "\"\"");
    if prefix_star {
        Some(format!("\"{escaped}\"*"))
    } else {
        Some(format!("\"{escaped}\""))
    }
}

fn format_fts_phrase(raw: &str) -> Option<String> {
    if !raw.chars().any(char::is_alphanumeric) {
        return None;
    }
    let escaped = raw.replace('"', "\"\"");
    Some(format!("\"{escaped}\""))
}

fn collect_named_tags<'a>(expr: &'a Expr, out: &mut FxHashSet<&'a str>) {
    match expr {
        Expr::Term(Term::Tag(t)) => {
            out.insert(t.as_str());
        }
        Expr::And(items) | Expr::Or(items) => {
            for item in items {
                collect_named_tags(item, out);
            }
        }
        Expr::Not(inner) => collect_named_tags(inner, out),
        Expr::All | Expr::Term(_) => {}
    }
}
