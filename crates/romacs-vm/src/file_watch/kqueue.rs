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
use super::snapshot::{Changes, Listing};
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
    file: Watched,
    listing: Listing,
    children: HashMap<Vec<u8>, (u32, Watched)>,
    names: HashMap<u32, Vec<u8>>,
    deferred_files: BTreeSet<Vec<u8>>,
    serial: u32,
    sample: Option<Sample>,
    refresh_retry: RefreshRetry,
    timer_active: bool,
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
            return Ok((wd, mask));
        }
        let wd = self.next;
        let next = wd.checked_add(1).ok_or_else(|| io::Error::other("watch IDs exhausted"))?;
        let path = PathBuf::from(OsStr::from_bytes(bytes));
        let file = self.watch_with_shed(table, &path, wd, 0)?;
        let device = host::file_metadata(&file.file)?.dev();
        let listing = self.list_with_shed(table, &path, device)?;
        let dir = Directory {
            path,
            file,
            listing,
            children: HashMap::new(),
            names: HashMap::new(),
            deferred_files: BTreeSet::new(),
            serial: 0,
            sample: None,
            refresh_retry: RefreshRetry::default(),
            timer_active: false,
        };
        self.next = next;
        self.dirs.insert(wd, dir);
        if let Err(err) = self.subscribe_target(wd, &spec.target, table) {
            self.remove(wd);
            return Err(err);
        }
        Ok((wd, mask))
    }

    pub(super) fn remove(&mut self, wd: i32) {
        if self.dirs.remove(&wd).is_some_and(|dir| dir.timer_active) {
            let _ = self.queue.timer(wd, false);
        }
    }

    pub(super) fn prune(&mut self, wd: i32, table: &Table) {
        if let Some(dir) = self.dirs.get_mut(&wd) {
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
        let Some(dir) = self.dirs.get_mut(&wd) else { return Err(err) };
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
                let before = dir.children.len();
                dir.retain(|name| table.watches_file(wd, name));
                if dir.children.len() < before {
                    freed = true;
                }
                if table.watches_directory(wd) {
                    let _ = dir.enable_sampling(&self.queue, wd, &mut self.sample_gen);
                }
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

    fn list_with_shed(&mut self, table: &Table, path: &Path, device: u64) -> io::Result<Listing> {
        match list_path(path, device) {
            Ok(listing) => Ok(listing),
            Err(e) if is_fd_pressure(&e) && self.shed_directory_children(table) => list_path(path, device),
            Err(e) => Err(e),
        }
    }

    fn refresh_dir(&mut self, wd: i32, table: &Table, changes: &mut Changes) -> io::Result<()> {
        let (path, device) = {
            let Some(dir) = self.dirs.get(&wd) else { return Ok(()) };
            (dir.path.clone(), host::file_metadata(&dir.file.file)?.dev())
        };
        let next = self.list_with_shed(table, &path, device)?;
        let explicit: Vec<Vec<u8>> = {
            let Some(dir) = self.dirs.get_mut(&wd) else { return Ok(()) };
            let before = dir.replace_listing(next);
            dir.clear_refresh_retry(&self.queue, wd);
            changes.compare(wd, &before, &dir.listing);
            table
                .watched_files(wd)
                .filter(|name| dir.listing.contains_key(*name) && !dir.children.contains_key(*name))
                .map(<[u8]>::to_vec)
                .collect()
        };
        for name in explicit {
            let _ = self.subscribe_file(wd, &name, table);
        }
        if table.watches_directory(wd) {
            let _ = self.subscribe_directory(wd, table);
        }
        Ok(())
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
        self.retain(|name| table.watches_file(wd, name));
        self.enable_sampling(queue, wd, next_gen)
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
        let mut out = Vec::new();
        let mut rm = Vec::new();
        shared.table.route(&records, host::monotonic(), &mut out, &mut rm);
        deliver(&mut shared, state, out, rm);
    }
}

pub(super) fn watch_loop(state: &State, queue: &OwnedFd, control: &File) {
    while !state.stop.load(Ordering::Acquire) {
        let events = vnode::wait(queue);
        if state.stop.load(Ordering::Acquire) {
            return;
        }
        let mut shared = state.lock();
        let Ok(events) = events else {
            state.stop.store(true, Ordering::Release);
            let mut out = Vec::new();
            let mut rm = Vec::new();
            for (wd, _, _) in shared.table.dir_probes() {
                shared.table.invalidate_dir(wd, true, &mut out, &mut rm);
            }
            deliver(&mut shared, state, out, rm);
            return;
        };
        if events.iter().any(|e| e.0 == 0) {
            drain_eventfd(control);
        }
        dispatch(&mut shared, state, &events);
        drop(shared);
        for &(wd, token, _) in &events {
            if state.stop.load(Ordering::Acquire) {
                return;
            }
            if token == vnode::TIMER {
                sample_directory(state, wd);
            }
        }
    }
}

fn dispatch(shared: &mut Shared, state: &State, events: &[(i32, u32, u32)]) {
    let mut records = Vec::new();
    let mut dirty = HashSet::new();
    let mut timer_retries = HashSet::new();
    for &(wd, token, notes) in events {
        if token == vnode::TIMER {
            if let Some(dir) = shared.backend.dirs.get_mut(&wd)
                && dir.refresh_retry.on_timer_tick()
            {
                dirty.insert(wd);
                timer_retries.insert(wd);
            }
            continue;
        }
        if let Some(dir) = shared.backend.dirs.get(&wd) {
            observe(dir, wd, token, notes, &mut records, &mut dirty);
        }
    }
    let mut changes = Changes::default();
    for &wd in &dirty {
        if let Err(error) = shared.backend.refresh_dir(wd, &shared.table, &mut changes) {
            let terminal = if is_fd_pressure(&error) {
                let from_timer = timer_retries.contains(&wd);
                let Backend { queue, dirs, .. } = &mut shared.backend;
                dirs.get_mut(&wd).is_none_or(|dir| {
                    dir.note_refresh_pressure(queue, wd, from_timer) == RefreshRetryOutcome::Exhausted
                })
            } else {
                true
            };
            if terminal {
                let mask = if error.kind() == io::ErrorKind::NotFound { IN_DELETE_SELF } else { IN_UNMOUNT };
                records.push(Record { wd, mask, cookie: 0, name: Vec::new() });
            }
        }
    }
    changes.emit(&mut records);
    let mut out = Vec::new();
    let mut rm = Vec::new();
    shared.table.route(&records, host::monotonic(), &mut out, &mut rm);
    for wd in dirty {
        shared.backend.prune(wd, &shared.table);
    }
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
mod tests {
    use super::*;
    use crate::file_watch::{Action, Client, FileWatch};
    use std::fs;
    use std::os::unix::net::UnixListener;
    use std::time::{Duration, Instant};

    fn subscribe(watch: &mut FileWatch, path: &Path, name: Option<&[u8]>) -> u64 {
        let dir = path.as_os_str().as_bytes().to_vec();
        let target = match name {
            Some(name) => Target::File { dir, name: name.to_vec() },
            None => Target::Directory(dir),
        };
        watch.add(Spec { target, change: true, attributes: true, client: Client::Callback }).unwrap()
    }

    fn expect_event(watch: &mut FileWatch, id: u64, action: Action, path: &Path) {
        let limit = Instant::now() + Duration::from_secs(5);
        loop {
            let deliveries = watch.take_deliveries();
            if deliveries.iter().any(|d| d.id == id && d.action == action && d.file == path.as_os_str().as_bytes()) {
                return;
            }
            assert!(watch.valid(id) && Instant::now() < limit, "missing {action:?} for {path:?}: {deliveries:?}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    #[test]
    fn fifo_and_socket_do_not_block_or_stop_regular_watches() {
        let tmp = tempfile::tempdir_in("/tmp").unwrap();
        let dir = tmp.path();
        assert!(std::process::Command::new("mkfifo").arg(dir.join("pipe")).status().unwrap().success());
        let _socket = UnixListener::bind(dir.join("sock")).unwrap();
        let (send, receive) = std::sync::mpsc::channel();
        let path = dir.to_owned();
        std::thread::spawn(move || {
            let mut watch = FileWatch::default();
            let id = subscribe(&mut watch, &path, None);
            send.send((watch, id)).unwrap();
        });
        let (mut watch, id) = receive.recv_timeout(Duration::from_secs(5)).unwrap();
        let file = dir.join("child");
        fs::write(&file, "first").unwrap();
        expect_event(&mut watch, id, Action::Created, &file);
        let _later = UnixListener::bind(dir.join("second")).unwrap();
        expect_event(&mut watch, id, Action::Created, &dir.join("second"));
        fs::write(&file, "second").unwrap();
        expect_event(&mut watch, id, Action::Changed, &file);
        watch.remove(id);
        assert!(watch.is_empty());
    }

    #[test]
    fn thousand_children_under_256_descriptors_keep_explicit_watches() {
        use rustix::process::{Resource, getrlimit, setrlimit};
        if !crate::alone_tests::in_child() {
            return;
        }
        let mut limit = getrlimit(Resource::Nofile);
        limit.current = Some(256);
        setrlimit(Resource::Nofile, limit).unwrap();
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        for i in 0..1000 {
            fs::write(dir.join(i.to_string()), "x").unwrap();
        }
        let mut watch = FileWatch::default();
        let id = subscribe(&mut watch, dir, None);
        let explicit = subscribe(&mut watch, dir, Some(b"0"));
        fs::write(dir.join("999"), "updated").unwrap();
        expect_event(&mut watch, id, Action::Changed, &dir.join("999"));
        fs::rename(dir.join("999"), dir.join("moved")).unwrap();
        expect_event(&mut watch, id, Action::Renamed, &dir.join("999"));
        watch.remove(id);
        fs::write(dir.join("0"), "new").unwrap();
        expect_event(&mut watch, explicit, Action::Changed, &dir.join("0"));
        watch.remove(explicit);
        assert!(watch.is_empty());
    }

    /// Files watched by name are as many as the user opens: past the share
    /// they are sampled, and the session can still open what it needs.
    #[test]
    fn many_explicit_watches_leave_descriptors_and_still_deliver() {
        use rustix::process::{Resource, getrlimit, setrlimit};
        if !crate::alone_tests::in_child() {
            return;
        }
        let mut limit = getrlimit(Resource::Nofile);
        limit.current = Some(256);
        setrlimit(Resource::Nofile, limit).unwrap();
        let tmp = tempfile::tempdir().unwrap();
        let mut watch = FileWatch::default();
        let mut files = Vec::new();
        for i in 0..300 {
            let dir = tmp.path().join(format!("d{}", i % 20));
            fs::create_dir_all(&dir).unwrap();
            let name = format!("f{i}");
            fs::write(dir.join(&name), "x").unwrap();
            files.push((subscribe(&mut watch, &dir, Some(name.as_bytes())), dir.join(name)));
        }
        let open = fs::read_dir("/dev/fd").unwrap().count();
        assert!(open < 160, "{open} descriptors open under a limit of 256");
        let held: Vec<File> = (0..80).map(|_| File::open("/dev/null").unwrap()).collect();
        drop(held);
        for at in [0, 150, 299] {
            let (id, path) = &files[at];
            fs::write(path, "changed").unwrap();
            expect_event(&mut watch, *id, Action::Changed, path);
        }
        // What a closed file held serves another.
        for (id, _) in &files[..200] {
            watch.remove(*id);
        }
        let again = subscribe(&mut watch, tmp.path(), Some(b"d0"));
        assert!(watch.valid(again));
        watch.remove(again);
        for (id, _) in &files[200..] {
            watch.remove(*id);
        }
        assert!(watch.is_empty());
    }

    #[test]
    fn descriptor_pressure_bounds_small_dirs_and_delivers_explicit_samples() {
        use rustix::process::{Resource, getrlimit, setrlimit};
        if !crate::alone_tests::in_child() {
            return;
        }
        let mut limit = getrlimit(Resource::Nofile);
        limit.current = Some(96);
        setrlimit(Resource::Nofile, limit).unwrap();
        let tmp = tempfile::tempdir().unwrap();
        let mut dirs = Vec::new();
        for d in 0..8 {
            let sub = tmp.path().join(format!("d{d}"));
            fs::create_dir(&sub).unwrap();
            for f in 0..16 {
                fs::write(sub.join(format!("f{f}")), "x").unwrap();
            }
            dirs.push(sub);
        }
        let mut watch = FileWatch::default();
        let mut ids = Vec::new();
        for sub in &dirs {
            ids.push(subscribe(&mut watch, sub, None));
        }
        let sampled = dirs[7].join("f14");
        let target = dirs[7].join("f15");
        let explicit = subscribe(&mut watch, &dirs[7], Some(b"f15"));
        fs::write(&sampled, "dir-updated").unwrap();
        expect_event(&mut watch, ids[7], Action::Changed, &sampled);
        fs::write(&target, "explicit-updated").unwrap();
        expect_event(&mut watch, explicit, Action::Changed, &target);
        watch.remove(explicit);
        for id in ids {
            watch.remove(id);
        }
        assert!(watch.is_empty());
    }

    #[test]
    fn refresh_retries_after_temporary_descriptor_pressure_and_delivers_changes() {
        use rustix::process::{Resource, getrlimit, setrlimit};
        if !crate::alone_tests::in_child() {
            return;
        }
        let mut limit = getrlimit(Resource::Nofile);
        limit.current = Some(64);
        setrlimit(Resource::Nofile, limit).unwrap();
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        let before = dir.join("before");
        let after = dir.join("after");
        fs::write(&before, "x").unwrap();

        let mut watch = FileWatch::default();
        let dir_id = subscribe(&mut watch, dir, None);
        // Keep an explicit watch on "before" so shedding opportunistic directory
        // children frees zero descriptors, forcing refresh_dir to hit EMFILE.
        let file_id = subscribe(&mut watch, dir, Some(b"before"));

        let mut held = Vec::new();
        loop {
            match File::open("/dev/null") {
                Ok(file) => held.push(file),
                Err(err) if is_fd_pressure(&err) => break,
                Err(err) => panic!("unexpected open error while exhausting descriptors: {err}"),
            }
        }

        // rename(2) opens no file descriptor while triggering kqueue NOTE_WRITE on dir.
        fs::rename(&before, &after).unwrap();

        let wait_limit = Instant::now() + Duration::from_secs(3);
        loop {
            let pending = {
                let shared = watch.worker.as_ref().unwrap().state.lock();
                let wd = shared.table.directory_of(dir_id).unwrap();
                let entry = &shared.backend.dirs[&wd];
                entry.refresh_retry.is_pending() && entry.timer_active
            };
            if pending {
                break;
            }
            assert!(Instant::now() < wait_limit, "expected refresh_retry to arm under EMFILE");
            std::thread::sleep(Duration::from_millis(10));
        }

        // Release pressure with no further filesystem events; timer retry must deliver the rename.
        drop(held);
        expect_event(&mut watch, dir_id, Action::Renamed, &before);
        assert!(watch.valid(dir_id));
        assert!(!watch.valid(file_id));
        {
            let shared = watch.worker.as_ref().unwrap().state.lock();
            let wd = shared.table.directory_of(dir_id).unwrap();
            let entry = &shared.backend.dirs[&wd];
            assert!(!entry.refresh_retry.is_pending());
            assert!(!entry.timer_active);
        }
        watch.remove(dir_id);
        assert!(watch.is_empty());
    }

    #[test]
    fn old_registration_and_parent_link_count_do_not_notify() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path();
        fs::write(path.join("a"), "x").unwrap();
        fs::write(path.join("b"), "x").unwrap();
        let mut watch = FileWatch::default();
        let keep = subscribe(&mut watch, path, Some(b"a"));
        let old = subscribe(&mut watch, path, Some(b"b"));
        let token = {
            let shared = watch.worker.as_ref().unwrap().state.lock();
            let wd = shared.table.directory_of(old).unwrap();
            shared.backend.dirs[&wd].children[b"b".as_slice()].0
        };
        watch.remove(old);
        let new = subscribe(&mut watch, path, Some(b"b"));
        let shared = watch.worker.as_ref().unwrap().state.lock();
        let wd = shared.table.directory_of(keep).unwrap();
        assert_eq!(shared.table.directory_of(new), Some(wd));
        let dir = &shared.backend.dirs[&wd];
        assert_ne!(dir.children[b"b".as_slice()].0, token);
        let mut out = Vec::new();
        let mut dirty = HashSet::new();
        observe(dir, wd, token, libc::NOTE_WRITE, &mut out, &mut dirty);
        observe(dir, wd, 0, libc::NOTE_LINK, &mut out, &mut dirty);
        assert!(out.is_empty() && dirty.is_empty());
    }

    #[test]
    fn directory_revoke_stops_without_delete_and_preserves_delete_or_rename() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path();
        let mut watch = FileWatch::default();
        let id = subscribe(&mut watch, path, None);
        let shared = watch.worker.as_ref().unwrap().state.lock();
        let wd = shared.table.directory_of(id).unwrap();
        let dir = &shared.backend.dirs[&wd];

        for (notes, expected) in [
            (libc::NOTE_REVOKE, IN_UNMOUNT),
            (libc::NOTE_REVOKE | libc::NOTE_ATTRIB | libc::NOTE_WRITE, IN_UNMOUNT),
            (libc::NOTE_DELETE | libc::NOTE_REVOKE, IN_DELETE_SELF),
            (libc::NOTE_RENAME | libc::NOTE_REVOKE, IN_DELETE_SELF),
        ] {
            let mut records = Vec::new();
            let mut dirty = HashSet::new();
            observe(dir, wd, 0, notes, &mut records, &mut dirty);
            assert!(dirty.is_empty());
            assert_eq!(records.len(), 1);
            assert_eq!(records[0].mask, expected);
        }
    }
}
