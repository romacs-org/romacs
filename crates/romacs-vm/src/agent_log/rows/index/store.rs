//! One state root's index as its VM holds it: read whole on a worker, then
//! kept by its change feed. Where nothing can be watched (macOS, or past
//! the system's watch limit) every session's stamps are compared again,
//! while questions are asked, each `SAMPLED`, or when a view opens
//! (`Store::compare`): an answer there is at most that and one look old, but
//! of the session asked for by id, or a request, which are looked at then.
use super::super::{SessionRow, Stop, is_candidate_name, open_root, read_one, runs};
use super::feed::Feed;
use super::scan::{self, Known, Stamps};
use super::Index;
use crate::worker_jobs::{Pool, Ticket};
use rustix::fd::OwnedFd;
use std::collections::{BTreeSet, HashSet};
use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// How long an unwatched store's answers stand before it is looked at again.
const SAMPLED: Duration = Duration::from_secs(10);
/// How long a busy session's host is taken to run once seen to.
const HOSTS: Duration = Duration::from_secs(1);
/// The most sessions read again on the asking thread; past it, on a worker.
const HERE: usize = 128;
/// How far a file's stamp may lag the clock, in microseconds.
const LAG: i64 = 1_000_000;

/// Whether a question can be answered.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum State {
    Ready,
    /// The store is being read (`queue_behind`).
    Reading,
}

/// A look at the whole store, made on the worker.
enum Look {
    First(Box<Index>, Option<Feed>),
    /// What differs from the index held.
    Again(scan::Scan),
}

/// A look under way.
pub(super) struct Reading {
    // CELL(Plain)
    ticket: Ticket<io::Result<Look>>,
    began: std::time::Instant,
    /// Those read again since it began, which it must not take back.
    fresher: HashSet<String>,
}

/// The root an index is of: a directory replaced at its path is another.
struct Root {
    path: PathBuf,
    identity: (u64, u64),
    fd: OwnedFd,
}

#[derive(Default)]
pub(crate) struct Store {
    root: Option<Root>,
    index: Option<Index>,
    /// None where the store cannot be watched.
    pub(super) feed: Option<Feed>,
    /// Changes were missed: nothing is answered until it is looked at again.
    pub(super) lost: bool,
    pub(super) reading: Option<Reading>,
    /// When the last look began.
    looked: Option<std::time::Instant>,
    /// When it was over: a slow one stands as long as any.
    seen: Option<std::time::Instant>,
    /// When a view last asked for a look where the store is not watched.
    wanted: Option<std::time::Instant>,
    /// The clock when the first look began.
    first: i64,
    pub(super) hosts_at: Option<std::time::Instant>,
    /// The sessions read, for a test to count.
    #[cfg(test)]
    pub(crate) reads: Vec<String>,
}

/// One worker: a turn waiting for a look queues behind it.
fn pool() -> io::Result<&'static Pool> {
    static POOL: std::sync::OnceLock<Option<Pool>> = std::sync::OnceLock::new();
    POOL.get_or_init(|| Pool::new("agent-index", 1)).as_ref().ok_or_else(|| io::Error::other("could not start the worker"))
}

/// Run DONE on the store's worker once the look under way there is over.
pub(crate) fn queue_behind<T: Send + 'static>(done: impl FnOnce() -> T + Send + 'static, panicked: fn() -> T) -> io::Result<Ticket<T>> {
    pool()?.start(|_| done(), panicked)
}

fn look(root: &Path, first: i64, known: Option<&Known>, stop: Stop<'_>) -> io::Result<Look> {
    let Some(known) = known else {
        let mut scan = scan::scan(root, &Known::new(), stop)?;
        let (feed, mut index) = (scan.feed.take(), Index::new(first));
        for (id, read) in scan.read { index.place(id, read, first); }
        return Ok(Look::First(Box::new(index), feed));
    };
    scan::scan(root, known, stop).map(Look::Again)
}

fn clock() -> i64 {
    let now = crate::host::clock().duration_since(std::time::UNIX_EPOCH).unwrap_or_default();
    i64::try_from(now.as_micros()).unwrap_or(i64::MAX)
}

impl Store {
    /// Be ready to answer of the sessions under ROOT, or start reading them;
    /// INLINE, read them here. With SINCE, only a look begun after it will
    /// do where the store is not watched.
    ///
    /// # Errors
    /// Returns an I/O error if ROOT exists but cannot be read.
    pub(crate) fn ask(&mut self, root: &Path, since: Option<std::time::Instant>, inline: bool) -> io::Result<State> {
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
    pub(crate) fn compare(&mut self, root: &Path, inline: bool) -> io::Result<()> {
        // First, as another root's store takes its place with it.
        if self.open(root)? { self.wanted = Some(crate::host::monotonic()); }
        self.ask(root, None, inline).map(|_| ())
    }

    /// When the look under way, or the one asked for since, begins: an
    /// answer has it once a look began then. None: none is to come.
    pub(crate) fn behind(&self) -> Option<std::time::Instant> {
        let wanted = self.wanted.filter(|wanted| self.looked.is_none_or(|looked| looked < *wanted));
        wanted.max(self.reading.as_ref().map(|reading| reading.began)).filter(|_| self.feed.is_none())
    }

    #[cfg(test)]
    pub(crate) fn watched(&self) -> bool { self.feed.is_some() }

    /// The index `ask` made ready.
    pub(crate) fn index(&self) -> Option<&Index> { self.index.as_ref() }

    /// Session ID's row, from its own files until the store is read.
    ///
    /// # Errors
    /// Returns an I/O error if ROOT exists but cannot be opened.
    pub(crate) fn one(&mut self, root: &Path, id: &str) -> io::Result<Option<SessionRow>> {
        if !is_candidate_name(id) || id.contains('/') || !self.open(root)? { return Ok(None); }
        // A failed look is its asker's to report.
        let _ = self.take_look();
        self.catch_up();
        if self.feed.is_none() { self.compare_files(&[id.to_owned()]); }
        let Some(index) = self.index.as_mut().filter(|_| !self.lost) else { return read_one(root, id) };
        if index.host(id).is_some_and(|host| !runs(Some(host))) { index.end(id); }
        Ok(index.row(id).cloned())
    }

    /// The place after every change known now, never waiting: one given
    /// before the store is read is a time (`Index::since`).
    ///
    /// # Errors
    /// Returns an I/O error if ROOT exists but cannot be read.
    pub(crate) fn place(&mut self, root: &Path, inline: bool) -> io::Result<i64> {
        self.ask(root, None, inline)?;
        Ok(self.index.as_ref().map_or(self.first - LAG, Index::place_now))
    }

    /// Hold ROOT's store, dropping any other's. False when there is none:
    /// its index is empty.
    fn open(&mut self, root: &Path) -> io::Result<bool> {
        let Some(fd) = open_root(root)? else {
            *self = Self { index: Some(Index::new(clock() - LAG)), ..Self::default() };
            return Ok(false);
        };
        // HOST(rustix::file, pure): a replacement at the same path needs its own watches
        let stat = rustix::fs::fstat(&fd)?;
        #[allow(clippy::unnecessary_cast, clippy::cast_sign_loss, reason = "st_dev is signed on macOS alone")]
        let identity = (stat.st_dev as u64, stat.st_ino);
        if self.root.as_ref().is_none_or(|held| held.identity != identity || held.path != root) {
            *self = Self { root: Some(Root { path: root.to_owned(), identity, fd }), ..Self::default() };
        }
        Ok(true)
    }

    /// Whether the index answers now, none older than AGE where unwatched.
    fn current(&self, since: Option<std::time::Instant>, age: Duration) -> bool {
        self.index.is_some() && !self.lost
            && (self.feed.is_some()
                || (self.seen.is_some_and(|seen| seen.elapsed() < age) && since.is_none_or(|since| self.looked >= Some(since))))
    }

    /// Have TIMES `SAMPLED` gone by since the last look began, and one under
    /// way: at one a look is due, at three the last answers no more.
    #[cfg(test)]
    pub(crate) fn age(&mut self, times: u32) {
        let began = crate::host::monotonic().checked_sub(SAMPLED * times).expect("the clock runs from before the test");
        if self.looked.is_some() { (self.looked, self.seen) = (Some(began), Some(began)); }
        if let Some(reading) = &mut self.reading { reading.began = began; }
    }

    fn start(&mut self, inline: bool) -> io::Result<()> {
        let Some(root) = self.root.as_ref().map(|root| root.path.clone()) else { return Ok(()) };
        let (began, first) = (crate::host::monotonic(), clock());
        let known = self.index.as_ref().map(Index::known);
        if known.is_none() { self.first = first; }
        if inline {
            let found = look(&root, first, known.as_ref(), &|| false)?;
            self.adopt(found, began, &HashSet::new());
            return Ok(());
        }
        let ticket = pool()?.start(move |stop| look(&root, first, known.as_ref(), stop), || Err(io::Error::other("the scan failed")))?;
        self.reading = Some(Reading { ticket, began, fresher: HashSet::new() });
        Ok(())
    }

    /// Take the look under way once it is over.
    fn take_look(&mut self) -> io::Result<()> {
        let Some(answer) = self.reading.as_ref().and_then(|reading| reading.ticket.take()) else { return Ok(()) };
        if let Some(Reading { began, fresher, .. }) = self.reading.take() { self.adopt(answer?, began, &fresher); }
        Ok(())
    }

    fn adopt(&mut self, look: Look, began: std::time::Instant, fresher: &HashSet<String>) {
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
        (self.looked, self.seen, self.lost) = (Some(began), Some(crate::host::monotonic()), false);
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
        if self.hosts_at.is_none_or(|at| at.elapsed() >= HOSTS) { self.end_hosts(); }
    }

    fn end_hosts(&mut self) {
        let Some(index) = &mut self.index else { return };
        self.hosts_at = Some(crate::host::monotonic());
        let ended: Vec<String> = index.hosts().filter(|(_, host)| !runs(Some(**host))).map(|(id, _)| id.clone()).collect();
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
        match scan::read_now(&root.path, &root.fd, id, self.feed.as_mut()) {
            Ok(Some(read)) => index.put(id.to_owned(), read),
            Ok(None) => index.remove(id),
            // No watch to be had: every session is compared from here on.
            Err(_) => self.lost = true,
        }
        if let Some(reading) = &mut self.reading { reading.fresher.insert(id.to_owned()); }
    }
}
