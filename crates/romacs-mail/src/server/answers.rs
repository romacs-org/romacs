//! The mail that each answer to `search` was of, for `tag` to change just
//! that.  Asked again, the query can match mail that nobody saw.

use super::{Clock, SharedState};
use crate::db::bitset::Bitset;
use crate::db::eval;
use crate::db::fast_index::FastIndex;
use crate::db::name::refuse_several;
use crate::db::search::parse_for;
use crate::db::tag::numbered;
use crate::lock;
use crate::model::MailError;
use rusqlite::Connection;
use std::collections::VecDeque;
use std::sync::{Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

/// How many answers of one list stay: a list that changes while a person
/// types the tags can still name what it showed as they began.
pub(super) const KEPT_OF_ONE: usize = 4;
/// And of all: two bits a message each.
const KEPT: usize = 64;

/// Notes the mail that goes, on the one connection that writes: its number
/// can be another mail's next.  A row made anew keeps its number and name.
pub(super) const NOTE_GONE: &str = "
CREATE TEMP TABLE gone (id INTEGER PRIMARY KEY, name TEXT);
CREATE TEMP TRIGGER note_gone AFTER DELETE ON main.messages BEGIN
    INSERT OR IGNORE INTO gone VALUES (OLD.id, OLD.name);
END;
";

struct Answer {
    name: String,
    /// The list it was for.
    list: String,
    matched: Bitset,
    /// All mail there was.
    there: Bitset,
}

/// The newest answers, oldest first.
pub(super) struct Answers(Mutex<Kept>);

struct Kept {
    /// Of this daemon alone: the next one starts its numbers anew.
    daemon: u128,
    made: u64,
    answers: VecDeque<Answer>,
}

/// What of an answer to change.
pub(super) enum Part {
    /// All it matched.
    Matched,
    /// What this query matches, of the mail there was then.
    Within(String),
}

impl Answers {
    pub(super) fn new() -> Self {
        let daemon = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| since.as_nanos());
        Self(Mutex::new(Kept { daemon, made: 0, answers: VecDeque::new() }))
    }

    fn kept(&self) -> MutexGuard<'_, Kept> {
        lock::hold(&self.0)
    }

    /// Keep that `matched` answered `list`, and return the name of the answer.
    /// The caller holds `index` as it was asked, so that what goes from it
    /// later goes from the answer too.
    pub(super) fn keep(&self, list: String, matched: Bitset, index: &FastIndex) -> String {
        let mut kept = self.kept();
        let kept = &mut *kept;
        let of_list = |answer: &Answer| answer.list == list;
        if kept.answers.iter().filter(|answer| of_list(answer)).count() >= KEPT_OF_ONE
            && let Some(oldest) = kept.answers.iter().position(of_list)
        {
            kept.answers.remove(oldest);
        } else if kept.answers.len() >= KEPT {
            kept.answers.pop_front();
        }
        kept.made += 1;
        let name = format!("{:x}.{}", kept.daemon, kept.made);
        kept.answers.push_back(Answer { name: name.clone(), list, matched, there: index.all() });
        name
    }

    /// None of the answers holds any more.
    pub(super) fn clear(&self) {
        self.kept().answers.clear();
    }

    /// Take the mail that went out of every answer.  It stays noted until the
    /// index in memory has it, as that index still answers with it.
    fn forget_gone(&self, conn: &Connection) {
        let mut kept = self.kept();
        match gone(conn) {
            Ok(gone) => {
                for id in gone {
                    for answer in &mut kept.answers {
                        answer.matched.remove(id);
                        answer.there.remove(id);
                    }
                }
            }
            // Not knowing which numbers are of other mail now.
            Err(_) => kept.answers.clear(),
        }
    }

    /// The index in memory, which the caller holds, has all that is committed.
    pub(super) fn taken_in(&self, conn: &Connection) {
        self.forget_gone(conn);
        // Noted for longer, mail that went only leaves more answers.
        let _ = conn.execute("DELETE FROM gone", []);
    }

    fn get(&self, name: &str, set: fn(&Answer) -> &Bitset) -> Result<Bitset, MailError> {
        let kept = self.kept();
        kept.answers.iter().find(|answer| answer.name == name).map(|answer| set(answer).clone()).ok_or_else(|| {
            MailError::Invalid("the list has changed too often since it showed this mail: look at it again, nothing was changed".into())
        })
    }
}

fn gone(conn: &Connection) -> Result<Vec<usize>, MailError> {
    conn.prepare_cached("SELECT g.id FROM gone g LEFT JOIN main.messages m ON m.id = g.id WHERE m.name IS NULL OR m.name IS NOT g.name")?
        .query_map([], |row| row.get::<_, i64>(0))?
        .filter_map(|id| id.map(|id| usize::try_from(id).ok()).transpose())
        .collect::<Result<_, _>>()
        .map_err(Into::into)
}

/// Keep the answer to `query`, whose list is read straight from the index.
pub(super) fn keep_direct(shared: &SharedState, conn: &Connection, query: &str, clock: Clock) -> Result<String, MailError> {
    let expr = parse_for(conn, query, clock)?;
    let index = lock::read(&shared.fast_index)?;
    let matched = eval::matching(&index, conn, &expr, clock, true)?;
    Ok(shared.answers.keep(query.to_owned(), matched, &index))
}

/// The (message, thread) numbers of `part` of the answer `name`; `shown`
/// leaves out of a query what a search does.
pub(super) fn targets(
    shared: &SharedState,
    conn: &Connection,
    name: &str,
    part: &Part,
    shown: bool,
    clock: Clock,
) -> Result<Vec<(i64, i64)>, MailError> {
    shared.answers.forget_gone(conn);
    let index = lock::read(&shared.fast_index)?;
    let set = match part {
        Part::Matched => shared.answers.get(name, |answer| &answer.matched)?,
        Part::Within(query) => {
            let there = shared.answers.get(name, |answer| &answer.there)?;
            let expr = parse_for(conn, query, clock)?;
            refuse_several(conn, &expr)?;
            let mut set = eval::matching(&index, conn, &expr, clock, shown)?;
            set.and(&there);
            set
        }
    };
    Ok(numbered(&index, &set))
}
