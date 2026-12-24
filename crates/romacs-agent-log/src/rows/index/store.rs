//! One state root's index as its VM holds it: read whole on a worker, then
//! kept by its change feed. Where nothing can be watched (macOS, or past
//! the system's watch limit) every session's stamps are compared again,
//! while questions are asked, each `SAMPLED`, or when a view opens
//! (`Store::compare`): an answer there is at most that and one look old, but
//! of the session asked for by id, or a request, which are looked at then.
use super::super::{Alive, SessionRow, Stop, is_candidate_name, open_root, read_one, runs};
use super::feed::Feed;
use super::scan::{self, Known, Stamps};
use super::Index;
use rustix::fd::OwnedFd;
use std::collections::{BTreeSet, HashSet};
use std::io;
use std::path::{Path, PathBuf};
// HOST(use-host): the types of the times `System` hands over
use std::time::{Duration, Instant, SystemTime};

/// How long an unwatched store's answers stand before it is looked at again.
pub(super) const SAMPLED: Duration = Duration::from_secs(10);
/// How long a busy session's host is taken to run once seen to.
const HOSTS: Duration = Duration::from_secs(1);
/// The most sessions read again on the asking thread; past it, on a worker.
const HERE: usize = 128;
/// How far a file's stamp may lag the clock, in microseconds.
const LAG: i64 = 1_000_000;

/// Whether a question can be answered.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Ready,
    /// The store is being read.
    Reading,
}

/// What a store asks of the process it is in, which tracks its clocks and
/// owns its threads.
#[derive(Clone, Copy)]
pub struct System {
    pub monotonic: fn() -> Instant,
    pub clock: fn() -> SystemTime,
    pub alive: Alive,
    /// Start a look on a worker.
    pub start: fn(Job) -> io::Result<Taking>,
}

/// Takes a started look's answer once it is there. Dropped, it gives the
/// look up.
pub type Taking = Box<dyn Fn() -> Option<io::Result<Found>> + Send>;

/// What a look found, for the store that asked, and when it was over.
pub struct Found(Look, Instant);

/// A look at the whole store, to run on any thread.
pub struct Job {
    root: PathBuf,
    first: i64,
    known: Option<Known>,
    alive: Alive,
    monotonic: fn() -> Instant,
}

impl Job {
    #[must_use]
    pub fn root(&self) -> &Path { &self.root }

    /// Look, asking STOP before each session.
    ///
    /// # Errors
    /// The root could not be listed whole, or `Interrupted` once STOP holds.
    pub fn run(self, stop: Stop<'_>) -> io::Result<Found> {
        let Self { root, first, known, alive, monotonic } = self;
        let Some(known) = known else {
            let mut scan = scan::scan(&root, &Known::new(), alive, stop)?;
            let (feed, mut index) = (scan.feed.take(), Index::new(first));
            for (id, read) in scan.read { index.place(id, read, first); }
            return Ok(Found(Look::First(Box::new(index), feed), monotonic()));
        };
        scan::scan(&root, &known, alive, stop).map(|scan| Found(Look::Again(scan), monotonic()))
    }
}

enum Look {
    First(Box<Index>, Option<Feed>),
    /// What differs from the index held.
    Again(scan::Scan),
}

/// A look under way.
pub(super) struct Reading {
    take: Taking,
    began: Instant,
    /// Those read again since it began, which it must not take back.
    fresher: HashSet<String>,
}

/// The root an index is of: a directory replaced at its path is another.
struct Root {
    path: PathBuf,
    identity: (u64, u64),
    fd: OwnedFd,
}

pub struct Store {
    system: System,
    root: Option<Root>,
    index: Option<Index>,
    /// None where the store cannot be watched.
    pub(super) feed: Option<Feed>,
    /// Changes were missed: nothing is answered until it is looked at again.
    pub(super) lost: bool,
    pub(super) reading: Option<Reading>,
    /// When the last look began.
    looked: Option<Instant>,
    /// When it was over, however late it was taken: a slow one stands as long as any.
    seen: Option<Instant>,
    /// When a view last asked for a look where the store is not watched.
    wanted: Option<Instant>,
    /// The clock when the first look began.
    first: i64,
    pub(super) hosts_at: Option<Instant>,
    /// The sessions read, for a test to count.
    #[cfg(test)]
    pub(super) reads: Vec<String>,
}

impl Store {
    #[must_use]
    pub fn new(system: System) -> Self {
        Self { system, root: None, index: None, feed: None, lost: false, reading: None, looked: None, seen: None,
               wanted: None, first: 0, hosts_at: None, #[cfg(test)] reads: Vec::new() }
    }

    fn now(&self) -> i64 {
        let now = (self.system.clock)().duration_since(std::time::UNIX_EPOCH).unwrap_or_default();
        i64::try_from(now.as_micros()).unwrap_or(i64::MAX)
    }

    fn since(&self, then: Instant) -> Duration { (self.system.monotonic)().saturating_duration_since(then) }

    /// Be ready to answer of the sessions under ROOT, or start reading them;
    /// INLINE, read them here. With SINCE, only a look begun after it will
    /// do where the store is not watched.
    ///
    /// # Errors
    /// Returns an I/O error if ROOT exists but cannot be read.
    pub fn ask(&mut self, root: &Path, since: Option<Instant>, inline: bool) -> io::Result<State> {
        if !self.open(root)? { return Ok(State::Ready); }
        self.take_look()?;
        self.catch_up();
        if self.reading.is_none() && !self.current(since.max(self.wanted), SAMPLED) { self.start(inline)?; }
        Ok(if self.current(since, SAMPLED * 3) { State::Ready } else { State::Reading })
    }

    /// Have the sessions under ROOT compared from now on, on the worker,
    /// where they are not watched; answers stay as last read meanwhile.
    ///
    /// # Errors
    /// Returns an I/O error if ROOT exists but cannot be read.
    pub fn compare(&mut self, root: &Path, inline: bool) -> io::Result<()> {
        // First, as another root's store takes its place with it.
        if self.open(root)? { self.wanted = Some((self.system.monotonic)()); }
        self.ask(root, None, inline).map(|_| ())
    }

    /// When the look under way, or the one asked for since, begins: an
    /// answer has it once a look began then. None: none is to come.
    #[must_use]
    pub fn behind(&self) -> Option<Instant> {
        let wanted = self.wanted.filter(|wanted| self.looked.is_none_or(|looked| looked < *wanted));
        wanted.max(self.reading.as_ref().map(|reading| reading.began)).filter(|_| self.feed.is_none())
    }

    /// The index `ask` made ready.
    #[must_use]
    pub fn index(&self) -> Option<&Index> { self.index.as_ref() }

    /// Session ID's row, from its own files until the store is read.
    ///
    /// # Errors
    /// Returns an I/O error if ROOT exists but cannot be opened.
    pub fn one(&mut self, root: &Path, id: &str) -> io::Result<Option<SessionRow>> {
        if !is_candidate_name(id) || id.contains('/') || !self.open(root)? { return Ok(None); }
        // A failed look is its asker's to report.
        let _ = self.take_look();
        self.catch_up();
        if self.feed.is_none() { self.compare_files(&[id.to_owned()]); }
        let Some(index) = self.index.as_mut().filter(|_| !self.lost) else { return read_one(root, id, self.system.alive) };
        if index.host(id).is_some_and(|host| !runs(Some(host), self.system.alive)) { index.end(id); }
        Ok(index.row(id).cloned())
    }

    /// The place after every change known now, never waiting: one given
    /// before the store is read is a time (`Index::since`).
    ///
    /// # Errors
    /// Returns an I/O error if ROOT exists but cannot be read.
    pub fn place(&mut self, root: &Path, inline: bool) -> io::Result<i64> {
        self.ask(root, None, inline)?;
        Ok(self.index.as_ref().map_or(self.first - LAG, Index::place_now))
    }

    /// Hold ROOT's store, dropping any other's. False when there is none:
    /// its index is empty.
    fn open(&mut self, root: &Path) -> io::Result<bool> {
        let Some(fd) = open_root(root)? else {
            *self = Self { index: Some(Index::new(self.now() - LAG)), ..Self::new(self.system) };
            return Ok(false);
        };
        // HOST(rustix::file, pure): a replacement at the same path needs its own watches
        let stat = rustix::fs::fstat(&fd)?;
        #[allow(clippy::unnecessary_cast, clippy::cast_sign_loss, reason = "st_dev is signed on macOS alone")]
        let identity = (stat.st_dev as u64, stat.st_ino);
        if self.root.as_ref().is_none_or(|held| held.identity != identity || held.path != root) {
            *self = Self { root: Some(Root { path: root.to_owned(), identity, fd }), ..Self::new(self.system) };
        }
        Ok(true)
    }

    /// Whether the index answers now, none older than AGE where unwatched.
    fn current(&self, since: Option<Instant>, age: Duration) -> bool {
        self.index.is_some() && !self.lost
            && (self.feed.is_some()
                || (self.seen.is_some_and(|seen| self.since(seen) < age) && since.is_none_or(|since| self.looked >= Some(since))))
    }

    fn start(&mut self, inline: bool) -> io::Result<()> {
        let Some(root) = self.root.as_ref().map(|root| root.path.clone()) else { return Ok(()) };
        let (began, first) = ((self.system.monotonic)(), self.now());
        let known = self.index.as_ref().map(Index::known);
        if known.is_none() { self.first = first; }
        let job = Job { root, first, known, alive: self.system.alive, monotonic: self.system.monotonic };
        if inline {
            let found = job.run(&|| false)?;
            self.adopt(found, began, &HashSet::new());
            return Ok(());
        }
        self.reading = Some(Reading { take: (self.system.start)(job)?, began, fresher: HashSet::new() });
        Ok(())
    }

    /// Take the look under way once it is over.
    fn take_look(&mut self) -> io::Result<()> {
        let Some(answer) = self.reading.as_ref().and_then(|reading| (reading.take)()) else { return Ok(()) };
        if let Some(Reading { began, fresher, .. }) = self.reading.take() { self.adopt(answer?, began, &fresher); }
        Ok(())
    }

    fn adopt(&mut self, Found(look, over): Found, began: Instant, fresher: &HashSet<String>) {
        match (look, &mut self.index) {
            (Look::First(index, feed), _) => {
                #[cfg(test)]
                self.reads.extend(index.entries.keys().cloned());
                (self.index, self.feed) = (Some(*index), feed);
            }
            (Look::Again(mut scan), Some(index)) => {
                #[cfg(test)]
                self.reads.extend(scan.read.iter().map(|(id, _)| id.clone()));
                self.feed = scan.feed.take();
                // Watched, whatever moved since it was read is told next.
                let none = HashSet::new();
                index.absorb(scan, if self.feed.is_some() { &none } else { fresher });
            }
            (Look::Again(_), None) => return,
        }
        (self.looked, self.seen, self.lost) = (Some(began), Some(over), false);
    }

    /// Read again what was written since the last question, and end what a
    /// host that runs no more was doing.
    fn catch_up(&mut self) {
        let Some(index) = self.index.as_ref().filter(|_| !self.lost) else { return };
        if let Some(feed) = &mut self.feed {
            let mut dirty = BTreeSet::new();
            let unwatched: Vec<String> = index.unwatched().cloned().collect();
            self.lost = feed.drain(|id| { dirty.insert(id.to_owned()); }).is_err() || dirty.len() > HERE;
            if self.lost { return; }
            for id in &dirty { self.reread(id); }
            // So many are never watched: every session is compared at times.
            if unwatched.len() > HERE { self.feed = None; } else { self.compare_files(&unwatched); }
        }
        if self.hosts_at.is_none_or(|at| self.since(at) >= HOSTS) { self.end_hosts(); }
    }

    fn end_hosts(&mut self) {
        let Some(index) = &mut self.index else { return };
        self.hosts_at = Some((self.system.monotonic)());
        let alive = self.system.alive;
        let ended: Vec<String> = index.hosts().filter(|(_, host)| !runs(Some(**host), alive)).map(|(id, _)| id.clone()).collect();
        for id in ended { index.end(&id); }
    }

    /// Read again those of IDS whose files' stamps moved.
    fn compare_files(&mut self, ids: &[String]) {
        for id in ids {
            let (Some(index), Some(root)) = (self.index.as_ref().filter(|_| !self.lost), &self.root) else { return };
            if index.stamps(id) != Some(&Stamps::of(&root.fd, id).0) { self.reread(id); }
        }
    }

    fn reread(&mut self, id: &str) {
        let (Some(index), Some(root)) = (&mut self.index, &self.root) else { return };
        #[cfg(test)]
        self.reads.push(id.to_owned());
        match scan::read_now(&root.path, &root.fd, id, self.feed.as_mut(), self.system.alive) {
            Ok(Some(read)) => index.put(id.to_owned(), read),
            Ok(None) => index.remove(id),
            // No watch to be had: every session is compared from here on.
            Err(_) => self.lost = true,
        }
        if let Some(reading) = &mut self.reading { reading.fresher.insert(id.to_owned()); }
    }
}
