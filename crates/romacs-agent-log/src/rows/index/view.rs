//! What a list of sessions shows of the index: the first of a group, or of
//! those a filter's words match, with what waits on the user and what the
//! rows shown are drawn by. It costs what it lists, but for a filter, which
//! looks at the words of every session of its group.
use super::super::{SessionRow, SessionState};
use super::{Entry, Group, Index, groups, sort_newest, time_key};
use std::cmp::Reverse;
use std::collections::{HashMap, HashSet};

/// One word of a filter.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Term {
    /// `parent:ID`, as typed: ID's children, listed instead of the roots.
    Parent(String),
    /// What the title, project, provider or model holds, in any case.
    Text(String),
    /// The directories it may work in, each without the slash at its end.
    Directories(HashSet<String>),
}

impl Term {
    #[must_use]
    pub fn directories<S: AsRef<str>>(names: impl IntoIterator<Item = S>) -> Self {
        Self::Directories(names.into_iter().map(|name| bare(name.as_ref()).to_owned()).collect())
    }
}

/// Directory NAME without the slash at its end.
fn bare(name: &str) -> &str { if name.len() > 1 { name.strip_suffix('/').unwrap_or(name) } else { name } }

impl From<&str> for Term {
    fn from(word: &str) -> Self {
        word.strip_prefix("parent:").map_or_else(|| Self::Text(lower(word)), |id| Self::Parent(id.to_owned()))
    }
}

/// What the VM that asks knows besides the store.
#[derive(Default)]
pub struct Beside {
    /// The sessions loaded there, which it lists itself.
    pub loaded: HashSet<String>,
    /// Those not loaded that wait on a worker: no file of theirs says so.
    pub busy: HashSet<String>,
}

impl Beside {
    /// Whether nothing is left to see to in ID, ROW, under a parent SETTLED
    /// or not (`SessionRow::done`).
    fn done(&self, id: &str, row: &SessionRow, settled: bool) -> bool {
        row.done(settled) && (row.settled_seq == Some(-1) || !self.busy.contains(id))
    }
}

/// The first of a group (`Index::window`).
#[derive(Default)]
pub struct Listed {
    pub rows: Vec<SessionRow>,
    /// How many it left out.
    pub more: usize,
    /// How many the group has, whatever the words.
    pub total: usize,
}

/// TEXT in lower case as Lisp's `downcase` has it: a capital sigma that ends
/// a word is another letter than one within, and a word ends at any character
/// the standard syntax has in none, which Unicode's own rule does not say.
fn lower(text: &str) -> String {
    if !text.contains('Σ') { return text.to_lowercase(); }
    let in_word = |c: char| c.is_alphanumeric() || matches!(c, '$' | '%');
    let (mut out, mut within) = (String::with_capacity(text.len()), false);
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        let last = !chars.peek().is_some_and(|next| in_word(*next));
        if c == 'Σ' { out.push(if within && last { 'ς' } else { 'σ' }); } else { out.extend(c.to_lowercase()); }
        within = in_word(c);
    }
    out
}

type Shown<'a> = HashMap<&'a str, &'a SessionRow>;

/// What a filter's words match in ROW (`romacs-agent-board--text`).
pub(super) fn text(row: &SessionRow) -> String {
    lower(&[row.title.as_deref(), row.cwd.as_deref(), Some(row.provider.as_str()), row.model.as_deref()]
        .into_iter().flatten().collect::<Vec<_>>().join(" "))
}

/// How much ROW wants its user when it does not wait on them, as the board
/// ranks states (`romacs-agent-ui--states`), the most the highest: completed,
/// idle, then those with nothing to go on with. A root is completed until
/// seen; a child whose parent is KNOWN stays so, but not once it ended.
pub(super) fn urgency(row: &SessionRow, known: bool) -> u8 {
    let news = row.parent.is_none() && row.seen_seq.is_some_and(|seen| row.done_seq > seen);
    match row.state {
        SessionState::Detached => 2,
        SessionState::Unstarted => 1,
        _ if news => 4,
        SessionState::Ended => 0,
        _ if known && row.done_seq > 0 => 4,
        _ => 3,
    }
}

impl Entry {
    /// Whether every one of WORDS is said of it.
    fn says(&self, words: &[Term]) -> bool {
        let row = self.read.row.as_ref();
        words.iter().all(|word| match word {
            Term::Parent(id) => row.is_some_and(|row| row.parent.as_ref() == Some(id)),
            Term::Text(word) => memchr::memmem::find(self.text.as_bytes(), word.as_bytes()).is_some(),
            Term::Directories(names) => row.and_then(|row| row.cwd.as_deref()).is_some_and(|cwd| names.contains(bare(cwd))),
        })
    }
}

impl Index {
    /// The first LIMIT of GROUP that WORDS match, but for the loaded, and, of
    /// the roots, what waits on the user or is busy, with the sessions above
    /// it: all newest first. The settled and those WORDS choose come with
    /// what is open under them (`open_under`).
    #[must_use]
    pub fn window(&self, group: Group, limit: usize, words: &[Term], beside: &Beside) -> Listed {
        let roots = matches!(group, Group::Open | Group::Settled | Group::Roots);
        let mut shown = if roots { self.waiting(beside) } else { Shown::new() };
        let mut left = limit;
        let mut out = 0;
        let skipped = beside.loaded.iter().filter_map(|id| self.row(id)).filter(|row| groups(row).any(|of| of == group)).count();
        let total = self.groups[group as usize].len() - skipped;
        for (id, row) in self.matching(group, words, beside) {
            if shown.contains_key(id) { continue; }
            if left > 0 {
                shown.insert(id, row);
                left -= 1;
            } else if words.is_empty() {
                out = total - shown.values().filter(|row| groups(row).any(|of| of == group)).count();
                break;
            } else { out += 1; }
        }
        if group == Group::Settled || !words.is_empty() {
            let relatives = self.open_under(&shown, beside);
            shown.extend(relatives.into_iter().filter(|(id, _)| !self.matches(group, words, id, beside)));
        }
        let mut rows: Vec<SessionRow> = shown.into_values().cloned().collect();
        sort_newest(&mut rows);
        Listed { rows, more: out, total }
    }

    /// The sessions not loaded that wait on the user or are busy, and those
    /// above them up to one loaded.
    fn waiting<'a>(&'a self, beside: &Beside) -> Shown<'a> {
        let mut shown = Shown::new();
        for id in self.waiting.iter().chain(&beside.busy) {
            let mut next = Some(id.as_str());
            while let Some(id) = next && !beside.loaded.contains(id) && let Some((id, row)) = self.keyed(id) && shown.insert(id, row).is_none() {
                next = row.parent.as_deref();
            }
        }
        shown
    }

    /// Session ID by the index's own key.
    fn keyed(&self, id: &str) -> Option<(&str, &SessionRow)> {
        let (id, entry) = self.entries.get_key_value(id)?;
        Some((id, entry.read.row.as_ref()?))
    }

    /// GROUP's sessions not loaded that WORDS match, in the group's order;
    /// with a parent among WORDS, its children by how urgent they are.
    fn matching<'a>(&'a self, group: Group, words: &'a [Term], beside: &'a Beside) -> Box<dyn Iterator<Item = (&'a str, &'a SessionRow)> + 'a> {
        let Some(parent) = words.iter().find_map(|word| if let Term::Parent(id) = word { Some(id) } else { None }) else {
            return Box::new(self.newest(group).filter(move |(id, _)| !beside.loaded.contains(*id)
                && (words.is_empty() || self.entries[*id].says(words))));
        };
        let known = self.row(parent).is_some() || beside.loaded.contains(parent);
        let settled = self.settled(parent, beside);
        let mut found: Vec<(&str, &SessionRow)> = self.children.get(parent).into_iter().flatten()
            .filter(|id| !beside.loaded.contains(*id)).filter_map(|id| self.keyed(id))
            .filter(|(id, row)| beside.done(id, row, settled) == (group == Group::Settled) && self.entries[*id].says(words))
            .collect();
        found.sort_by_key(|(id, row)| {
            let urgent = if group == Group::Open { urgency(row, known) } else { 0 };
            Reverse((urgent, time_key(row.last_time), *id))
        });
        Box::new(found.into_iter())
    }

    /// Whether session ID is one of those `matching` lists, loaded or not.
    fn matches(&self, group: Group, words: &[Term], id: &str, beside: &Beside) -> bool {
        let Some(entry) = self.entries.get(id) else { return false };
        let Some(row) = &entry.read.row else { return false };
        let listed = if words.iter().any(|word| matches!(word, Term::Parent(_))) { self.settled(id, beside) == (group == Group::Settled) }
            else { groups(row).any(|of| of == group) };
        listed && entry.says(words)
    }

    /// Whether nothing is left to see to in ID (`SessionRow::done`), which
    /// the sessions above it have a say in.
    fn settled(&self, id: &str, beside: &Beside) -> bool {
        let (mut above, mut seen, mut next) = (Vec::new(), HashSet::new(), Some(id));
        while let Some(id) = next && seen.insert(id) && let Some(row) = self.row(id) {
            above.push((id, row));
            next = row.parent.as_deref();
        }
        above.iter().rev().fold(false, |settled, (id, row)| beside.done(id, row, settled))
    }

    /// What those SHOWN, and the loaded, are drawn by: all that is not done
    /// under them, and what is above that or above one loaded, as a session
    /// waits on what goes on beneath it.
    fn open_under<'a>(&'a self, shown: &Shown<'a>, beside: &Beside) -> Shown<'a> {
        let loaded = || beside.loaded.iter().filter_map(|id| self.keyed(id));
        let mut todo: Vec<(&str, bool)> = shown.keys().copied().chain(loaded().map(|(id, _)| id)).map(|id| (id, self.settled(id, beside))).collect();
        let mut seen: HashSet<&str> = HashSet::new();
        let mut open: Vec<&str> = loaded().map(|(id, _)| id).collect();
        while let Some((id, settled)) = todo.pop() {
            if !seen.insert(id) { continue; }
            for (id, row) in self.children.get(id).into_iter().flatten().filter_map(|id| self.keyed(id)) {
                let done = beside.done(id, row, settled);
                if !done { open.push(id); }
                todo.push((id, done));
            }
        }
        let mut found = Shown::new();
        for id in open {
            let mut next = Some(id);
            while let Some(id) = next && !shown.contains_key(id) && let Some((id, row)) = self.keyed(id) && found.insert(id, row).is_none() {
                next = row.parent.as_deref();
            }
        }
        found.retain(|id, _| !beside.loaded.contains(*id));
        found
    }
}

#[cfg(test)]
mod tests;
