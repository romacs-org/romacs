//! What a list of sessions shows: the few rows it asks for, picked from an
//! index of every session that is kept between questions.
//!
//! A session's files are replaced by a rename (`write_atomic` in the host,
//! `romacs-mcp-write-private` in Lisp) or made and deleted, so its
//! directory's time says whether any changed; only an old journal grows in
//! place. A question so stats each directory once and reads the files of
//! those that changed.
use super::{SessionRow, Stamp, Stop, dir_names, open_root, read_dir, rel_path, statx_mtime, stopped};
use rustix::fd::OwnedFd;
use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::hash::BuildHasher;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

/// Which sessions a list shows.
#[derive(Clone, Debug, Default)]
pub struct Query {
    /// How many roots beside those that need attention: the most urgent,
    /// then the newest.
    pub limit: usize,
    /// The settled sessions, else those that are not.
    pub settled: bool,
    /// Words a session matches every one of.
    pub words: Vec<Term>,
    /// Harness conversation ids and transcript paths asked about (`Window::claimed`).
    pub names: HashSet<String>,
}

/// One word of a query.
#[derive(Clone, Debug)]
pub enum Term {
    /// `parent:ID`: ID's children, listed instead of roots.
    Parent(String),
    /// What the title, project, provider or model holds, in any case.
    Text(String),
}

impl From<&str> for Term {
    fn from(word: &str) -> Self {
        // Lower case as a whole, as Lisp's `downcase' has it: a sigma that
        // ends a word is another letter than one within.
        word.strip_prefix("parent:").map_or_else(|| Term::Text(word.to_lowercase()), |id| Term::Parent(id.to_owned()))
    }
}

/// A query's answer.
#[derive(Clone, Debug, Default)]
pub struct Window {
    /// The sessions that need attention, their ancestors, and those asked
    /// for, newest first; but for the plain active list, with the unsettled
    /// children and the parent these are drawn by.
    pub rows: Vec<SessionRow>,
    /// The sessions the query matches beyond ROWS.
    pub more: usize,
    /// The sessions recorded.
    pub total: usize,
    /// The sessions that go on with one of the query's `names`.
    pub claimed: Vec<SessionRow>,
}

/// What a session's row owes its old journal, which grows in place.
enum Journal {
    Unused,
    /// The row came from it, as it was at this time, or missing.
    Read(Option<Stamp>),
}

/// A session as last read.
struct Kept {
    dir: Option<Stamp>,
    journal: Journal,
    /// Whether DIR was old enough when read that a later write shows in it.
    settled_clock: bool,
    row: Option<SessionRow>,
    /// What a query's words match.
    text: String,
}

/// Every session of one root, as last read.
#[derive(Default)]
struct Index {
    root: PathBuf,
    sessions: HashMap<String, Kept>,
}

const LIVE: [&str; 3] = ["starting", "running", "waiting-approval"];

/// A clock's coarsest tick, with room to spare: a file written within it of
/// a read can leave its directory's time as the read found it.
const TICK: i64 = 2;

impl Kept {
    fn read(root: &Path, fd: &OwnedFd, id: &str, now: i64, rel: &mut String, buf: &mut Vec<u8>) -> Self {
        // Before its files: one replaced meanwhile makes the time read old.
        let dir = statx_mtime(fd, id);
        let journal = statx_mtime(fd, rel_path(rel, id, "/journal.jsonl"));
        let read = read_dir(root, fd, id, None, rel, buf);
        let text = read.as_ref().map(|(row, _)| text(row)).unwrap_or_default();
        Kept {
            dir,
            journal: if read.as_ref().is_some_and(|(_, status)| *status) { Journal::Unused } else { Journal::Read(journal) },
            settled_clock: dir.is_some_and(|(sec, _)| sec + TICK < now),
            row: read.map(|(row, _)| row),
            text,
        }
    }

    /// Whether the files still say what they said: never known of a session
    /// at work, whose supervisor can end and write nothing, nor of one that
    /// could not be read.
    fn holds(&self, fd: &OwnedFd, id: &str, rel: &mut String) -> bool {
        self.settled_clock
            && self.row.as_ref().is_some_and(|row| !LIVE.contains(&row.state.as_str()))
            && self.dir == statx_mtime(fd, id)
            && match self.journal {
                Journal::Unused => true,
                Journal::Read(was) => was == statx_mtime(fd, rel_path(rel, id, "/journal.jsonl")),
            }
    }
}

fn text(row: &SessionRow) -> String {
    [row.title.as_deref(), row.cwd.as_deref(), Some(row.provider.as_str()), row.model.as_deref()]
        .into_iter().flatten().collect::<Vec<_>>().join(" ").to_lowercase()
}

fn is_settled(row: &SessionRow) -> bool {
    row.settled_seq.is_some_and(|seq| seq == -1 || seq >= row.input_seq.unwrap_or(0).max(row.done_seq))
}

fn wants_attention(row: &SessionRow) -> bool {
    row.settled_seq != Some(-1) && (LIVE.contains(&row.state.as_str()) || row.failed || row.plan_offer.is_some())
}

/// ROW's place among sessions that need no attention, as the board ranks
/// their states (`romacs-agent-ui--states`): at its limit, completed, idle,
/// then those with nothing to go on with.  A root is completed until seen;
/// a child whose parent is KNOWN stays so, but not once it ended.
fn urgency(row: &SessionRow, known: bool) -> u8 {
    let news = row.parent.is_none() && row.seen_seq.is_some_and(|seen| row.done_seq > seen);
    match row.state.as_str() {
        _ if row.resume_time.is_some() => 0,
        "detached" => 3,
        "unstarted" => 4,
        _ if news => 1,
        "ended" => 5,
        _ if known && row.done_seq > 0 => 1,
        _ => 2,
    }
}

fn newest_first(a: &SessionRow, b: &SessionRow) -> Ordering {
    b.last_time.unwrap_or(0.0).total_cmp(&a.last_time.unwrap_or(0.0)).then_with(|| b.id.cmp(&a.id))
}

impl Query {
    fn matches(&self, kept: &Kept, row: &SessionRow) -> bool {
        let mut child = false;
        is_settled(row) == self.settled
            && self.words.iter().all(|word| match word {
                Term::Parent(parent) => { child = true; row.parent.as_ref() == Some(parent) }
                Term::Text(word) => memchr::memmem::find(kept.text.as_bytes(), word.as_bytes()).is_some(),
            })
            && (child || row.parent.is_none())
    }

    fn claims(&self, row: &SessionRow) -> bool {
        [&row.harness_session, &row.imported_path].into_iter().flatten().any(|name| self.names.contains(name))
    }
}

impl Index {
    /// Read again the sessions of ROOT that changed since the last question.
    fn refresh(&mut self, root: &Path, fd: &OwnedFd, stop: Stop<'_>) -> io::Result<()> {
        if self.root != root {
            *self = Index { root: root.to_owned(), sessions: HashMap::new() };
        }
        let now = crate::host::clock().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_secs();
        let now = i64::try_from(now).unwrap_or(i64::MAX);
        let (names, sessions) = (dir_names(root)?, &self.sessions);
        let changed: Vec<Option<Kept>> = super::super::par_map_chunks(&names, 256, |chunk| {
            let (mut rel, mut buf) = (String::with_capacity(64), Vec::with_capacity(4096));
            chunk.iter().take_while(|_| !stop()).map(|id| {
                let holds = sessions.get(id).is_some_and(|kept| kept.holds(fd, id, &mut rel));
                (!holds).then(|| Kept::read(root, fd, id, now, &mut rel, &mut buf))
            }).collect::<Vec<_>>()
        }).into_iter().flatten().collect();
        if stop() || changed.len() != names.len() { return Err(stopped()); }
        let mut before = std::mem::take(&mut self.sessions);
        self.sessions = names.into_iter().zip(changed)
            .filter_map(|(id, read)| { let kept = read.or_else(|| before.remove(&id))?; Some((id, kept)) }).collect();
        Ok(())
    }

    /// The sessions beside EXCLUDE that need attention, and their ancestors.
    fn attention<'a, S: BuildHasher>(&'a self, exclude: &HashSet<String, S>) -> HashMap<&'a str, &'a SessionRow> {
        let mut found = HashMap::new();
        for (id, kept) in &self.sessions {
            let mut next = kept.row.as_ref().filter(|row| wants_attention(row)).map(|row| (id.as_str(), row));
            while let Some((id, row)) = next.filter(|(id, _)| !exclude.contains(*id) && !found.contains_key(id)) {
                found.insert(id, row);
                next = row.parent.as_deref()
                    .and_then(|parent| self.sessions.get_key_value(parent))
                    .and_then(|(id, kept)| Some((id.as_str(), kept.row.as_ref()?)));
            }
        }
        found
    }

    /// QUERY's order of A and B, the first shown first.
    fn order<S: BuildHasher>(&self, exclude: &HashSet<String, S>, query: &Query, a: &SessionRow, b: &SessionRow) -> Ordering {
        // Settled threads are all in one state.
        if query.settled { return newest_first(a, b); }
        let known = |row: &SessionRow| row.parent.as_ref()
            .is_some_and(|parent| exclude.contains(parent) || self.sessions.get(parent).is_some_and(|kept| kept.row.is_some()));
        urgency(a, known(a)).cmp(&urgency(b, known(b))).then_with(|| newest_first(a, b))
    }

    /// What the sessions FOUND for QUERY, and those EXCLUDE names, are drawn
    /// by: their unsettled children, and their parents.  One QUERY matches is
    /// not among them: it was left out, and counted.
    fn relatives<'a, S: BuildHasher>(&'a self, exclude: &HashSet<String, S>, query: &Query, found: &[&'a SessionRow]) -> Vec<&'a SessionRow> {
        let ids: HashSet<&str> = found.iter().map(|row| row.id.as_str()).collect();
        let loaded = exclude.iter().filter_map(|id| self.sessions.get(id)?.row.as_ref());
        let parents: HashSet<&str> = found.iter().copied().chain(loaded).filter_map(|row| row.parent.as_deref()).collect();
        self.sessions.iter().filter(|(id, _)| !exclude.contains(*id) && !ids.contains(id.as_str()))
            .filter_map(|(id, kept)| Some((id, kept, kept.row.as_ref()?)))
            .filter(|(id, kept, row)| (parents.contains(id.as_str())
                || !is_settled(row) && row.parent.as_deref().is_some_and(|parent| ids.contains(parent) || exclude.contains(parent)))
                && !query.matches(kept, row))
            .map(|(_, _, row)| row).collect()
    }

    fn window<S: BuildHasher>(&self, exclude: &HashSet<String, S>, query: &Query) -> Window {
        let first = self.attention(exclude);
        let rows = || self.sessions.iter().filter_map(|(id, kept)| Some((id, kept, kept.row.as_ref()?)));
        let mut found: Vec<&SessionRow> = rows()
            .filter(|(id, kept, row)| !exclude.contains(*id) && !first.contains_key(id.as_str()) && query.matches(kept, row))
            .map(|(_, _, row)| row).collect();
        let more = found.len().saturating_sub(query.limit);
        if more > 0 {
            found.select_nth_unstable_by(query.limit, |a, b| self.order(exclude, query, a, b));
            found.truncate(query.limit);
        }
        found.extend(first.values());
        if query.settled || !query.words.is_empty() {
            let relatives = self.relatives(exclude, query, &found);
            found.extend(relatives);
        }
        found.sort_unstable_by(|a, b| newest_first(a, b));
        let claimed = if query.names.is_empty() { Vec::new() } else {
            rows().filter(|(_, _, row)| query.claims(row)).map(|(_, _, row)| row.clone()).collect()
        };
        Window { rows: found.into_iter().cloned().collect(), more, total: rows().count(), claimed }
    }
}

/// QUERY's answer over the sessions of ROOT but those EXCLUDE names.
///
/// # Errors
/// Returns an I/O error if `root` exists but cannot be opened or listed,
/// or `Interrupted` once STOP holds.
pub fn read_window<S: BuildHasher>(root: &Path, exclude: &HashSet<String, S>, query: &Query, stop: Stop<'_>) -> io::Result<Window> {
    // One root's at a time: a process has one, a test's many.
    // CELL(Plain)
    static INDEX: Mutex<Option<Index>> = Mutex::new(None);
    let Some(fd) = open_root(root)? else { return Ok(Window::default()) };
    let mut kept = INDEX.lock().unwrap_or_else(PoisonError::into_inner);
    let index = kept.get_or_insert_default();
    index.refresh(root, &fd, stop)?;
    Ok(index.window(exclude, query))
}

#[cfg(test)]
mod tests;
