//! The store's sessions in memory: every row by id, by parent, by request
//! and by time, so a question costs what it answers, not what is recorded.
//! A session is read again only when its files changed (`feed.rs`); the
//! whole store is read on a worker (`scan.rs`), never on the asking thread
//! (`store.rs`).
use super::{Host, IdQuery, SessionRow, Stamp};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

#[cfg_attr(target_os = "linux", path = "index/feed.rs")]
#[cfg_attr(not(target_os = "linux"), path = "index/sampled.rs")]
mod feed;
mod scan;
mod store;
mod view;
use scan::{Known, Read, Scan, Stamps};
pub(crate) use store::{State, Store, queue_behind};
pub(crate) use view::{Beside, Term};

/// A row's time as a key that sorts as the time does.
fn time_key(time: Option<f64>) -> i64 {
    let bits = time.unwrap_or(0.0).to_bits().cast_signed();
    bits ^ ((bits >> 63).cast_unsigned() >> 1).cast_signed()
}

fn micros((secs, nanos): Stamp) -> i64 { secs.saturating_mul(1_000_000).saturating_add(nanos / 1000) }

struct Entry {
    read: Read,
    /// What a filter's words match (`view::text`).
    text: String,
    /// The change that brought it here (`Index::since`).
    rev: i64,
}

type Request = (Option<String>, String);
/// A group's sessions, the one it shows first last: by how much each wants
/// its user (`view::urgency`) where the group is ordered so, then by time.
type Ordered = BTreeSet<(u8, i64, String)>;

/// The sessions a window is of.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Group {
    All,
    /// The roots not settled, the most urgent first.
    Open,
    /// The roots settled.
    Settled,
    Roots,
    Delegated,
    /// Those at work or asking (`SessionRow::active`).
    Active,
}

/// What a session can be found by besides its id.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) enum Name {
    Title,
    /// Its harness's own id of the conversation.
    Conversation,
    /// The transcript it was imported from.
    Import,
}

/// Every session under one state root. Its places count changes on from the
/// clock's microseconds when it was first read, so one given before then is
/// a time, which its files' stamps answer.
pub(crate) struct Index {
    entries: BTreeMap<String, Entry>,
    children: HashMap<String, BTreeSet<String>>,
    /// The sessions of each `Group`.
    groups: [Ordered; 6],
    names: HashMap<(Name, String), BTreeSet<String>>,
    /// Those whose user is to see them wherever they are listed.
    waiting: BTreeSet<String>,
    /// By parent and request, the newest manifest last.
    requests: HashMap<Request, BTreeSet<(Stamp, String)>>,
    /// The busy sessions whose state holds only while their host runs.
    hosts: BTreeMap<String, Host>,
    /// Those with a file no watch on their directory covers.
    unwatched: BTreeSet<String>,
    changes: BTreeMap<i64, String>,
    /// The sessions gone, each with the change that said so.
    gone: HashMap<String, i64>,
    first: i64,
    rev: i64,
}

fn groups(row: &SessionRow) -> impl Iterator<Item = Group> {
    let (root, settled) = (row.parent.is_none(), row.settled());
    [(Group::All, true), (Group::Open, root && !settled), (Group::Settled, root && settled), (Group::Roots, root),
     (Group::Delegated, !root), (Group::Active, row.active())]
        .into_iter().filter_map(|(group, of)| of.then_some(group))
}

fn place_in(group: Group, row: &SessionRow, id: &str) -> (u8, i64, String) {
    let urgent = if group == Group::Open { view::urgency(row, false) } else { 0 };
    (urgent, time_key(row.last_time), id.to_owned())
}

fn names(row: &SessionRow) -> impl Iterator<Item = (Name, String)> {
    [(Name::Title, &row.title), (Name::Conversation, &row.harness_session), (Name::Import, &row.imported_path)]
        .into_iter().filter_map(|(kind, name)| Some((kind, name.clone()?)))
}

impl Index {
    pub(crate) fn new(first: i64) -> Self {
        Self {
            entries: BTreeMap::new(), children: HashMap::new(), groups: Default::default(), names: HashMap::new(), waiting: BTreeSet::new(),
            requests: HashMap::new(), hosts: BTreeMap::new(), unwatched: BTreeSet::new(), changes: BTreeMap::new(),
            gone: HashMap::new(), first, rev: first,
        }
    }

    /// Take what SCAN read, but of FRESHER sessions, read since it began.
    pub(super) fn absorb(&mut self, scan: Scan, fresher: &HashSet<String>) {
        let first = self.entries.is_empty() && self.rev == self.first;
        let names: HashSet<&String> = scan.names.iter().collect();
        let gone: Vec<String> = self.entries.keys().filter(|id| !names.contains(id) && !fresher.contains(*id)).cloned().collect();
        for id in gone { self.remove(&id); }
        for (id, read) in scan.read {
            if first { self.place(id, read, self.first); }
            else if !fresher.contains(&id) { self.put(id, read); }
        }
    }

    pub(super) fn known(&self) -> Known {
        self.entries.iter().map(|(id, entry)| (id.clone(), (entry.read.stamps.clone(), entry.read.status))).collect()
    }

    /// READ is session ID now.
    pub(super) fn put(&mut self, id: String, read: Read) {
        if self.entries.get(&id).is_some_and(|entry| entry.read.stamps == read.stamps && entry.read.row == read.row) {
            return;
        }
        self.unplace(&id);
        self.rev += 1;
        if let Some(rev) = self.gone.remove(&id) { self.changes.remove(&rev); }
        self.changes.insert(self.rev, id.clone());
        self.place(id, read, self.rev);
    }

    pub(super) fn remove(&mut self, id: &str) {
        if !self.unplace(id) { return; }
        self.rev += 1;
        self.changes.insert(self.rev, id.to_owned());
        self.gone.insert(id.to_owned(), self.rev);
    }

    fn place(&mut self, id: String, read: Read, rev: i64) {
        if let Some(row) = &read.row {
            if let Some(parent) = &row.parent { self.children.entry(parent.clone()).or_default().insert(id.clone()); }
            for group in groups(row) { self.groups[group as usize].insert(place_in(group, row, &id)); }
            for name in names(row) { self.names.entry(name).or_default().insert(id.clone()); }
            if row.wants_attention() { self.waiting.insert(id.clone()); }
            if let (Some(request), Some(time)) = (&row.request, read.stamps.manifest()) {
                self.requests.entry((row.parent.clone(), request.clone())).or_default().insert((time, id.clone()));
            }
        }
        if let Some(host) = read.host { self.hosts.insert(id.clone(), host); }
        if !read.watched { self.unwatched.insert(id.clone()); }
        let text = read.row.as_ref().map(view::text).unwrap_or_default();
        self.entries.insert(id, Entry { read, text, rev });
    }

    /// Take ID out of every order. False when it was in none.
    fn unplace(&mut self, id: &str) -> bool {
        let Some(Entry { read, rev, .. }) = self.entries.remove(id) else { return false };
        self.changes.remove(&rev);
        self.waiting.remove(id);
        self.hosts.remove(id);
        self.unwatched.remove(id);
        let Some(row) = read.row else { return true };
        for group in groups(&row) { self.groups[group as usize].remove(&place_in(group, &row, id)); }
        for name in names(&row) { drop_from(&mut self.names, &name, &id.to_owned()); }
        if let (Some(request), Some(time)) = (row.request, read.stamps.manifest()) {
            drop_from(&mut self.requests, &(row.parent.clone(), request), &(time, id.to_owned()));
        }
        if let Some(parent) = row.parent { drop_from(&mut self.children, &parent, &id.to_owned()); }
        true
    }

    pub(super) fn hosts(&self) -> impl Iterator<Item = (&String, &Host)> { self.hosts.iter() }

    pub(super) fn host(&self, id: &str) -> Option<Host> { self.hosts.get(id).copied() }

    pub(super) fn unwatched(&self) -> impl Iterator<Item = &String> { self.unwatched.iter() }

    /// ID's host runs no more: what it was doing ended with it.
    pub(super) fn end(&mut self, id: &str) {
        let Some(entry) = self.entries.get(id) else { return };
        let Read { stamps, row: Some(row), status, watched, .. } = &entry.read else { return };
        let row = SessionRow { state: "ended".to_owned(), ..row.clone() };
        let read = Read { stamps: stamps.clone(), row: Some(row), host: None, status: *status, watched: *watched };
        self.put(id.to_owned(), read);
    }

    pub(super) fn stamps(&self, id: &str) -> Option<&Stamps> { self.entries.get(id).map(|entry| &entry.read.stamps) }

    /// The place after every change so far.
    pub(crate) fn place_now(&self) -> i64 { self.rev }

    pub(crate) fn row(&self, id: &str) -> Option<&SessionRow> { self.entries.get(id)?.read.row.as_ref() }

    /// The sessions written, made or gone since PLACE, sorted.
    pub(crate) fn since(&self, place: i64) -> Vec<String> {
        let mut ids: Vec<String> = if place >= self.first {
            self.changes.range(place + 1..).map(|(_, id)| id.clone()).collect()
        } else {
            self.entries.iter().filter(|(_, entry)| entry.rev > self.first || micros(entry.read.stamps.newest()) >= place)
                .map(|(id, _)| id).chain(self.gone.keys()).cloned().collect()
        };
        ids.sort();
        ids
    }

    /// The sessions QUERY keeps, sorted.
    pub(crate) fn ids(&self, query: &IdQuery) -> Vec<String> {
        let kept = |(id, entry): (&String, &Entry)| {
            (query.unrecorded || entry.read.stamps.manifest().is_some()).then(|| id.clone())
        };
        let Some(prefixes) = &query.prefixes else { return self.entries.iter().filter_map(kept).collect() };
        let ids: BTreeSet<String> = prefixes.texts().flat_map(|prefix| {
            self.entries.range(prefix.to_owned()..).take_while(move |(id, _)| id.starts_with(prefix)).filter_map(kept)
        }).collect();
        ids.into_iter().collect()
    }

    /// The LIMIT newest of PARENT's children, or with none of every
    /// session, but for those SKIP holds of, newest first.
    pub(crate) fn rows(&self, parent: Option<&str>, limit: usize, mut skip: impl FnMut(&str) -> bool) -> Vec<SessionRow> {
        let mut rows: Vec<SessionRow> = match parent {
            Some(parent) => self.children.get(parent).into_iter().flatten()
                .filter(|id| !skip(id)).filter_map(|id| self.row(id)).cloned().collect(),
            None => self.newest(Group::All).filter(|(id, _)| !skip(id)).take(limit).map(|(_, row)| row.clone()).collect(),
        };
        sort_newest(&mut rows);
        rows.truncate(limit);
        rows
    }

    /// GROUP in its own order.
    fn newest(&self, group: Group) -> impl Iterator<Item = (&str, &SessionRow)> {
        self.groups[group as usize].iter().rev().filter_map(|(_, _, id)| Some((id.as_str(), self.row(id)?)))
    }

    /// Every session, newest first.
    pub(crate) fn outline(&self) -> impl Iterator<Item = &SessionRow> { self.newest(Group::All).map(|(_, row)| row) }

    /// Each directory sessions worked in and when one last did, by name.
    pub(crate) fn directories(&self) -> BTreeMap<&str, f64> {
        let mut last = BTreeMap::new();
        for row in self.outline() {
            let Some(cwd) = row.cwd.as_deref() else { continue };
            let time = last.entry(cwd).or_insert(0.0_f64);
            *time = time.max(row.last_time.unwrap_or(0.0));
        }
        last
    }

    /// The sessions of NAME, sorted.
    pub(crate) fn named(&self, kind: Name, name: &str) -> Vec<String> {
        self.names.get(&(kind, name.to_owned())).into_iter().flatten().cloned().collect()
    }

    /// The newest session PARENT asked for as REQUEST, but for those SKIP
    /// holds of.
    pub(crate) fn requested(&self, parent: Option<&str>, request: &str, mut skip: impl FnMut(&str) -> bool) -> Option<String> {
        let key = (parent.map(str::to_owned), request.to_owned());
        let (_, id) = self.requests.get(&key)?.iter().rev().find(|(_, id)| !skip(id))?;
        self.row(id).map(|row| row.id.clone())
    }
}

fn drop_from<K: std::hash::Hash + Eq, V: Ord>(sets: &mut HashMap<K, BTreeSet<V>>, key: &K, value: &V) {
    if let Some(set) = sets.get_mut(key) {
        set.remove(value);
        if set.is_empty() { sets.remove(key); }
    }
}

fn sort_newest(rows: &mut [SessionRow]) {
    // A renamed directory's manifest still says its old id.
    rows.sort_by(|a, b| {
        time_key(b.last_time).cmp(&time_key(a.last_time)).then_with(|| b.id.cmp(&a.id)).then_with(|| b.dir.cmp(&a.dir))
    });
}

/// A test's slow scan: under a root named `held*`, each session waits
/// until its parent holds `release` or the scan is given up.
#[cfg(test)]
pub(crate) fn held(root: &std::path::Path, stop: super::Stop<'_>) {
    let Some(release) = root.parent().map(|p| p.join("release")) else { return };
    let end = std::time::Instant::now() + std::time::Duration::from_secs(20);
    while root.file_name().is_some_and(|n| n.to_string_lossy().starts_with("held"))
        && !release.exists() && !stop() && std::time::Instant::now() < end {
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
}

#[cfg(test)]
mod tests;
