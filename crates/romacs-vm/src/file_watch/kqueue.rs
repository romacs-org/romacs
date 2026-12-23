//! A vnode reports changes to itself, without child names. Keep an ordered
//! directory listing for moves and replacements, open event-only descriptors
//! for children within descriptor budgets, and fall back to bounded fair
//! sampling when a directory is wide or descriptors are scarce. All of them
//! together, files watched by name too, hold at most half of what the process
//! may open ([`Queue`]): the rest is for its files, shells and workers.
use super::sample::{
    CHILD_LIMIT, CoverPlan, RefreshRetry, RefreshRetryOutcome, SAMPLE_BATCH_LIMIT, Sample, cover_plan,
    is_fd_pressure, probe_batch, share,
};
use super::snapshot::{Changes, Listing, list};
use super::table::{IN_ATTRIB, IN_DELETE_SELF, IN_MODIFY, IN_UNMOUNT, Spec, Table, Target};
use super::worker::{Shared, State, deliver, drain_eventfd};
use crate::host::{self, vnode};
use crate::prim::InotifyRecord as Record;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::ffi::OsStr;
use std::fs::File;
use std::io;
use std::os::fd::OwnedFd;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::Ordering;

/// The watcher's kqueue and the descriptors open for it.
struct Queue {
    fd: Arc<OwnedFd>,
    /// One reference besides this for each [`Watched`].
    held: Arc<()>,
}

/// A vnode descriptor counted against its queue's share while it is open.
struct Watched {
    file: File,
    _held: Arc<()>,
}

impl Queue {
    /// Watch PATH. Past the share this is refused as the system refuses a
    /// descriptor over its limit, so both take the one way out of pressure.
    fn watch(&self, path: &Path, wd: i32, token: u32) -> io::Result<Watched> {
        if Arc::strong_count(&self.held) > share(host::descriptor_limit()) {
            return Err(io::Error::from_raw_os_error(libc::EMFILE));
        }
        Ok(Watched { file: vnode::watch(&self.fd, path, wd, token)?, _held: Arc::clone(&self.held) })
    }

    fn timer(&self, wd: i32, on: bool) -> io::Result<()> {
        vnode::timer(&self.fd, wd, on)
    }
}

pub(super) struct Backend {
    queue: Queue,
    dirs: HashMap<i32, Directory>,
    next: i32,
    sample_gen: u64,
}

struct Directory {
    path: PathBuf,
    device: u64,
    /// Its registration, which ends as it closes.
    _file: Watched,
    listing: Listing,
    children: HashMap<Vec<u8>, (u32, Watched)>,
    names: HashMap<u32, Vec<u8>>,
    deferred_files: BTreeSet<Vec<u8>>,
    serial: u32,
    sample: Option<Sample>,
    refresh_retry: RefreshRetry,
    timer_active: bool,
    /// How many watches were ever added here.
    registered: u64,
}

/// A changed directory the reader lists again before it takes the shared
/// lock: a dead or slow volume keeps the reader waiting, never main. WD is
/// never reused, so it says whether the directory is still watched then.
struct Rereading {
    wd: i32,
    path: PathBuf,
    device: u64,
    /// A timer asked for it, after one failed for want of descriptors.
    retried: bool,
    /// Its directory's `registered` before it is listed.
    registered: u64,
}

impl Backend {
    pub(super) fn start(control: &File) -> io::Result<(Self, Arc<OwnedFd>)> {
        let queue = Arc::new(vnode::queue(control)?);
        Ok((Self { queue: Queue { fd: Arc::clone(&queue), held: Arc::default() }, dirs: HashMap::new(), next: 1, sample_gen: 1 }, queue))
    }

    pub(super) fn add(&mut self, table: &Table, spec: &Spec) -> io::Result<(i32, u32)> {
        let bytes = spec.target.dir();
        let mask = table.needed_kernel_mask(bytes, spec.change, spec.attributes).unwrap_or_default();
        if let Some(wd) = table.wd_for_dir(bytes) {
            self.subscribe_target(wd, &spec.target, table)?;
            if let Some(dir) = self.dirs.get_mut(&wd) { dir.registered += 1; }
            return Ok((wd, mask));
        }
        let wd = self.next;
        let next = wd.checked_add(1).ok_or_else(|| io::Error::other("watch IDs exhausted"))?;
        let path = PathBuf::from(OsStr::from_bytes(bytes));
        let file = self.watch_with_shed(table, &path, wd, 0)?;
        let device = host::file_metadata(&file.file)?.dev();
        let listing = list(|| list_path(&path, device), || self.shed_directory_children(table))?;
        let dir = Directory {
            path,
            device,
            _file: file,
            listing,
            children: HashMap::new(),
            names: HashMap::new(),
            deferred_files: BTreeSet::new(),
            serial: 0,
            sample: None,
            refresh_retry: RefreshRetry::default(),
            timer_active: false,
            registered: 1,
        };
        self.next = next;
        self.dirs.insert(wd, dir);
        if let Err(err) = self.subscribe_target(wd, &spec.target, table) {
            self.close(wd);
            return Err(err);
        }
        Ok((wd, mask))
    }

    fn close(&mut self, wd: i32) {
        if self.dirs.remove(&wd).is_some_and(|dir| dir.timer_active) {
            let _ = self.queue.timer(wd, false);
        }
    }

    /// Keep the descriptors, sampling and timer TABLE's watches on WD still
    /// need, none once it has no watch there.
    pub(super) fn release(&mut self, wd: i32, table: &Table) {
        if !table.has_dir(wd) {
            self.close(wd);
        } else if let Some(dir) = self.dirs.get_mut(&wd) {
            dir.deferred_files.retain(|name| table.watches_file(wd, name));
            let need_sample = table.watches_directory(wd) || !dir.deferred_files.is_empty();
            if !need_sample {
                dir.sample = None;
            }
            let _ = dir.sync_timer(&self.queue, wd);
            if dir.sample.is_some() || !table.watches_directory(wd) {
                dir.retain(|name| table.watches_file(wd, name));
            }
        }
    }

    fn subscribe_target(&mut self, wd: i32, target: &Target, table: &Table) -> io::Result<()> {
        match target {
            Target::File { name, .. } => self.subscribe_file(wd, name, table),
            Target::Directory(_) => self.subscribe_directory(wd, table),
        }
    }

    fn subscribe_directory(&mut self, wd: i32, table: &Table) -> io::Result<()> {
        let global_dir_children = self.opportunistic_child_count(table);
        let dir = self.dirs.get_mut(&wd).ok_or_else(|| io::Error::other("missing vnode watch"))?;
        dir.cover_directory(&self.queue, wd, table, global_dir_children, &mut self.sample_gen)
    }

    fn subscribe_file(&mut self, wd: i32, name: &[u8], table: &Table) -> io::Result<()> {
        let attempt = {
            let dir = self.dirs.get_mut(&wd).ok_or_else(|| io::Error::other("missing vnode watch"))?;
            dir.open_child(&self.queue, wd, name)
        };
        let err = match attempt {
            Ok(()) => {
                if let Some(dir) = self.dirs.get_mut(&wd) {
                    dir.deferred_files.remove(name);
                }
                return Ok(());
            }
            Err(e) if is_fd_pressure(&e) => e,
            Err(e) => return Err(e),
        };
        if self.shed_directory_children(table)
            && let Some(Ok(())) = self.dirs.get_mut(&wd).map(|dir| dir.open_child(&self.queue, wd, name))
        {
            if let Some(dir) = self.dirs.get_mut(&wd) {
                dir.deferred_files.remove(name);
            }
            return Ok(());
        }
        if self.dirs.contains_key(&wd) { self.sample_file(wd, name) } else { Err(err) }
    }

    /// Watch file NAME of WD by its metadata, which takes no descriptor and
    /// no permission to read it.
    fn sample_file(&mut self, wd: i32, name: &[u8]) -> io::Result<()> {
        let Some(dir) = self.dirs.get_mut(&wd) else { return Ok(()) };
        dir.enable_sampling(&self.queue, wd, &mut self.sample_gen)?;
        dir.deferred_files.insert(name.to_vec());
        Ok(())
    }

    fn opportunistic_child_count(&self, table: &Table) -> usize {
        self.dirs
            .iter()
            .filter(|(_, dir)| dir.sample.is_none())
            .map(|(&wd, dir)| dir.children.keys().filter(|name| !table.watches_file(wd, name)).count())
            .sum()
    }

    /// Sample what directory watches keep open instead. One that cannot be
    /// sampled keeps its descriptors: without either it would go silent.
    fn shed_directory_children(&mut self, table: &Table) -> bool {
        let mut freed = false;
        let mut candidates: Vec<i32> = self
            .dirs
            .iter()
            .filter_map(|(&wd, dir)| {
                (dir.sample.is_none() && dir.children.keys().any(|name| !table.watches_file(wd, name)))
                    .then_some(wd)
            })
            .collect();
        candidates.sort_unstable();
        for wd in candidates {
            if let Some(dir) = self.dirs.get_mut(&wd) {
                if table.watches_directory(wd) && dir.enable_sampling(&self.queue, wd, &mut self.sample_gen).is_err() {
                    continue;
                }
                let before = dir.children.len();
                dir.retain(|name| table.watches_file(wd, name));
                freed |= dir.children.len() < before;
            }
        }
        freed
    }

    fn watch_with_shed(&mut self, table: &Table, path: &Path, wd: i32, token: u32) -> io::Result<Watched> {
        match self.queue.watch(path, wd, token) {
            Ok(file) => Ok(file),
            Err(e) if is_fd_pressure(&e) && self.shed_directory_children(table) => {
                self.queue.watch(path, wd, token)
            }
            Err(e) => Err(e),
        }
    }

    /// NEXT, read off the lock, is WD's listing now. A file watched by name
    /// that cannot be opened is sampled, so an error is sampling's: some
    /// watch of WD would see nothing more.
    fn apply_listing(&mut self, wd: i32, next: Listing, table: &Table, changes: &mut Changes) -> io::Result<()> {
        let Some(dir) = self.dirs.get_mut(&wd) else { return Ok(()) };
        let before = dir.replace_listing(next);
        dir.clear_refresh_retry(&self.queue, wd);
        changes.compare(wd, &before, &dir.listing);
        let explicit: Vec<Vec<u8>> = table
            .watched_files(wd)
            .filter(|name| dir.listing.contains_key(*name) && !dir.children.contains_key(*name))
            .map(<[u8]>::to_vec)
            .collect();
        for name in explicit {
            if self.subscribe_file(wd, &name, table).is_err() {
                self.sample_file(wd, &name)?;
            }
        }
        if table.watches_directory(wd) { self.subscribe_directory(wd, table) } else { Ok(()) }
    }

    /// Whether a watch was added to one of OUTDATED since, now noted there:
    /// a listing from before says nothing about the new watch's file.
    fn registered_since(&self, outdated: &mut [Rereading]) -> bool {
        outdated.iter_mut().fold(false, |any, dir| {
            let now = self.dirs.get(&dir.wd).map_or(dir.registered, |now| now.registered);
            std::mem::replace(&mut dir.registered, now) != now || any
        })
    }

    /// REREADING failed with ERROR: whether its watches end, as they do
    /// unless a timer can try again once descriptors are free.
    fn reread_failed(&mut self, rereading: &Rereading, error: &io::Error) -> bool {
        !is_fd_pressure(error)
            || self.dirs.get_mut(&rereading.wd).is_none_or(|dir| {
                dir.note_refresh_pressure(&self.queue, rereading.wd, rereading.retried) == RefreshRetryOutcome::Exhausted
            })
    }
}

fn list_path(path: &Path, device: u64) -> io::Result<Listing> {
    host::read_dir(path)?
        .map(|entry| {
            let entry = entry?;
            Ok((entry.file_name().into_vec(), (device, entry.inode())))
        })
        .collect()
}

impl Directory {
    fn retain(&mut self, keep: impl Fn(&[u8]) -> bool) {
        self.children.retain(|name, (token, _)| {
            if keep(name) {
                return true;
            }
            self.names.remove(token);
            false
        });
    }

    fn replace_listing(&mut self, next: Listing) -> Listing {
        let before = std::mem::replace(&mut self.listing, next);
        let listing = &self.listing;
        self.children.retain(|name, (token, _)| {
            if listing.contains_key(name) && listing.get(name) == before.get(name) {
                return true;
            }
            self.names.remove(token);
            false
        });
        if let Some(sample) = &mut self.sample {
            sample.forget_stale(&self.listing);
        }
        before
    }

    fn sync_timer(&mut self, queue: &Queue, wd: i32) -> io::Result<()> {
        let want = self.sample.is_some() || self.refresh_retry.is_pending();
        if want == self.timer_active {
            return Ok(());
        }
        queue.timer(wd, want)?;
        self.timer_active = want;
        Ok(())
    }

    fn note_refresh_pressure(&mut self, queue: &Queue, wd: i32, from_timer: bool) -> RefreshRetryOutcome {
        let outcome = self.refresh_retry.on_pressure(from_timer);
        if outcome == RefreshRetryOutcome::Scheduled && self.sync_timer(queue, wd).is_err() {
            self.refresh_retry.clear();
            return RefreshRetryOutcome::Exhausted;
        }
        outcome
    }

    fn clear_refresh_retry(&mut self, queue: &Queue, wd: i32) {
        if self.refresh_retry.is_pending() {
            self.refresh_retry.clear();
            let _ = self.sync_timer(queue, wd);
        }
    }

    fn enable_sampling(&mut self, queue: &Queue, wd: i32, next_gen: &mut u64) -> io::Result<()> {
        if self.sample.is_some() {
            return Ok(());
        }
        let generation = *next_gen;
        *next_gen = generation.wrapping_add(1);
        self.sample = Some(Sample::new(generation));
        if let Err(err) = self.sync_timer(queue, wd) {
            self.sample = None;
            return Err(err);
        }
        Ok(())
    }

    fn cover_directory(
        &mut self,
        queue: &Queue,
        wd: i32,
        table: &Table,
        global_dir_children: usize,
        next_gen: &mut u64,
    ) -> io::Result<()> {
        if self.sample.is_some() {
            return Ok(());
        }
        let needed = if self.listing.len() <= CHILD_LIMIT {
            self.listing.keys().filter(|name| !self.children.contains_key(name.as_slice())).count()
        } else {
            self.listing.len()
        };
        if cover_plan(false, self.listing.len(), needed, global_dir_children) == CoverPlan::DirectChildren {
            let missing: Vec<Vec<u8>> = self
                .listing
                .keys()
                .filter(|name| !self.children.contains_key(name.as_slice()))
                .cloned()
                .collect();
            if missing.iter().try_for_each(|name| self.open_child(queue, wd, name)).is_ok() {
                return Ok(());
            }
        }
        self.enable_sampling(queue, wd, next_gen)?;
        self.retain(|name| table.watches_file(wd, name));
        Ok(())
    }

    fn open_child(&mut self, queue: &Queue, wd: i32, name: &[u8]) -> io::Result<()> {
        if self.children.contains_key(name) {
            return Ok(());
        }
        let path = self.path.join(OsStr::from_bytes(name));
        match host::symlink_metadata(&path) {
            Ok(meta) if !meta.file_type().is_file() => return Ok(()),
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e),
            Ok(_) => {}
        }
        let token = self
            .serial
            .checked_add(1)
            .filter(|&n| n != vnode::TIMER)
            .ok_or_else(|| io::Error::other("vnode registration tokens exhausted"))?;
        self.serial = token;
        match queue.watch(&path, wd, token) {
            Ok(file) => {
                self.names.insert(token, name.to_vec());
                self.children.insert(name.to_vec(), (token, file));
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound || e.raw_os_error() == Some(libc::ELOOP) => {}
            Err(e) => return Err(e),
        }
        Ok(())
    }
}

fn sample_directory(state: &State, wd: i32) {
    let (path, generation, probes) = {
        let mut shared = state.lock();
        let Shared { backend, table, .. } = &mut *shared;
        let Some(dir) = backend.dirs.get_mut(&wd) else { return };
        let Some(sample) = &mut dir.sample else { return };
        let watch_dir = table.watches_directory(wd);
        let probes = sample.plan_tick(
            &dir.listing,
            &dir.deferred_files,
            watch_dir,
            |name| dir.children.contains_key(name),
            SAMPLE_BATCH_LIMIT,
        );
        (dir.path.clone(), sample.generation(), probes)
    };
    if probes.is_empty() {
        return;
    }
    let observations = probe_batch(&path, &probes, &state.stop);
    if state.stop.load(Ordering::Acquire) {
        return;
    }
    let mut shared = state.lock();
    let records = {
        let Shared { backend, table, .. } = &mut *shared;
        let Some(dir) = backend.dirs.get_mut(&wd) else { return };
        let Some(sample) = &mut dir.sample else { return };
        if sample.generation() != generation {
            return;
        }
        let watch_dir = table.watches_directory(wd);
        sample.apply_observations(wd, &observations, |name| {
            !dir.children.contains_key(name) && (watch_dir || table.watches_file(wd, name))
        })
    };
    if !records.is_empty() {
        route(&mut shared, state, &records);
    }
}

pub(super) fn watch_loop(state: &State, queue: &OwnedFd, control: &File) -> io::Result<()> {
    while !state.stop.load(Ordering::Acquire) {
        let events = vnode::wait(queue)?;
        if state.stop.load(Ordering::Acquire) {
            return Ok(());
        }
        let mut shared = state.lock();
        if events.iter().any(|e| e.0 == 0) {
            drain_eventfd(control);
        }
        let changed = dispatch(&mut shared, state, &events);
        drop(shared);
        reread(state, changed);
        for &(wd, token, _) in &events {
            if state.stop.load(Ordering::Acquire) {
                return Ok(());
            }
            if token == vnode::TIMER {
                sample_directory(state, wd);
            }
        }
    }
    Ok(())
}

/// Route what EVENTS say of themselves; the directories to list again for
/// the rest.
fn dispatch(shared: &mut Shared, state: &State, events: &[(i32, u32, u32)]) -> Vec<Rereading> {
    let mut records = Vec::new();
    let mut dirty = HashSet::new();
    let mut retried = HashSet::new();
    for &(wd, token, notes) in events {
        if token == vnode::TIMER {
            if let Some(dir) = shared.backend.dirs.get_mut(&wd)
                && dir.refresh_retry.on_timer_tick()
            {
                dirty.insert(wd);
                retried.insert(wd);
            }
            continue;
        }
        if let Some(dir) = shared.backend.dirs.get(&wd) {
            observe(dir, wd, token, notes, &mut records, &mut dirty);
        }
    }
    let changed = dirty.into_iter().filter_map(|wd| {
        let dir = shared.backend.dirs.get(&wd)?;
        Some(Rereading { wd, path: dir.path.clone(), device: dir.device, retried: retried.contains(&wd), registered: dir.registered })
    }).collect();
    route(shared, state, &records);
    changed
}

/// List the OUTDATED directories with no lock held, again when a watch was
/// added to one meanwhile, then tell what changed.
fn reread(state: &State, mut outdated: Vec<Rereading>) {
    let make_room = || {
        let Shared { backend, table, .. } = &mut *state.lock();
        backend.shed_directory_children(table)
    };
    while !outdated.is_empty() {
        let listings = outdated.iter().map(|dir| list(|| list_path(&dir.path, dir.device), make_room)).collect();
        if state.stop.load(Ordering::Acquire) || apply(state, &mut outdated, listings) {
            return;
        }
    }
}

/// Route together what LISTINGS changed in the OUTDATED directories still
/// watched, so a move between two of them pairs. False when a watch was
/// added to one since, and they have to be listed again.
fn apply(state: &State, outdated: &mut [Rereading], listings: Vec<io::Result<Listing>>) -> bool {
    let mut shared = state.lock();
    if shared.backend.registered_since(outdated) {
        return false;
    }
    let mut records = Vec::new();
    let mut changes = Changes::default();
    for (dir, listing) in outdated.iter().zip(listings) {
        let Shared { backend, table, .. } = &mut *shared;
        if let Err(error) = listing.and_then(|listing| backend.apply_listing(dir.wd, listing, table, &mut changes))
            && backend.reread_failed(dir, &error)
        {
            let mask = if error.kind() == io::ErrorKind::NotFound { IN_DELETE_SELF } else { IN_UNMOUNT };
            records.push(Record { wd: dir.wd, mask, cookie: 0, name: Vec::new() });
        }
    }
    changes.emit(&mut records);
    route(&mut shared, state, &records);
    // A file stops on its own only when its directory changed, and a refresh
    // may have opened the last file that was sampled.
    for dir in outdated {
        shared.release(dir.wd);
    }
    true
}

fn route(shared: &mut Shared, state: &State, records: &[Record]) {
    let mut out = Vec::new();
    let mut rm = Vec::new();
    shared.table.route(records, host::monotonic(), &mut out, &mut rm);
    deliver(shared, state, out, rm);
}

const fn dir_end_mask(notes: u32) -> Option<u32> {
    if notes & (libc::NOTE_DELETE | libc::NOTE_RENAME) != 0 {
        Some(IN_DELETE_SELF)
    } else if notes & libc::NOTE_REVOKE != 0 {
        Some(IN_UNMOUNT)
    } else {
        None
    }
}

fn observe(dir: &Directory, wd: i32, token: u32, notes: u32, records: &mut Vec<Record>, dirty: &mut HashSet<i32>) {
    let write = notes & (libc::NOTE_WRITE | libc::NOTE_EXTEND) != 0;
    let mut mask = if notes & libc::NOTE_ATTRIB != 0 { IN_ATTRIB } else { 0 };
    let name = if token == 0 {
        if let Some(end) = dir_end_mask(notes) {
            mask = end;
        } else if write {
            dirty.insert(wd);
        }
        Vec::new()
    } else {
        let Some(name) = dir.names.get(&token) else { return };
        if dir_end_mask(notes).is_some() {
            dirty.insert(wd);
            return;
        }
        if notes & libc::NOTE_LINK != 0 {
            mask |= IN_ATTRIB;
        }
        if write {
            mask |= IN_MODIFY;
        }
        name.clone()
    };
    if mask != 0 {
        records.push(Record { wd, mask, cookie: 0, name });
    }
}

#[cfg(test)]
mod tests;
