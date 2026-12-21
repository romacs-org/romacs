//! A vnode reports changes to itself, without child names. Keep a directory
//! listing for moves and replacements, and open event-only descriptors for
//! the children whose in-place writes or attribute changes matter.
use super::sample::Sample;
use super::snapshot::{Changes, Listing};
use super::table::{DirEnd, IN_ATTRIB, IN_MODIFY, Spec, Table, Target};
use super::worker::{Shared, State, deliver, drain_eventfd};
use crate::host::{self, vnode};
use crate::prim::InotifyRecord as Record;
use std::collections::{HashMap, HashSet};
use std::ffi::OsStr;
use std::fs::File;
use std::io;
use std::os::fd::OwnedFd;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::Ordering;

pub(super) struct Backend {
    queue: Arc<OwnedFd>,
    dirs: HashMap<i32, Directory>,
    next: i32,
}

// Directory subscriptions may spend at most this many child descriptors.
// Explicit subscriptions always get their own immediate vnode notifications.
const CHILD_LIMIT: usize = 32;

struct Directory {
    path: PathBuf,
    file: File,
    listing: Arc<Listing>,
    children: HashMap<Vec<u8>, (u32, File)>,
    names: HashMap<u32, Vec<u8>>,
    serial: u32,
    sample: Option<Arc<Sample>>,
}

impl Backend {
    pub(super) fn start(control: &File) -> io::Result<(Self, Arc<OwnedFd>)> {
        let queue = Arc::new(vnode::queue(control)?);
        Ok((Self { queue: Arc::clone(&queue), dirs: HashMap::new(), next: 1 }, queue))
    }

    pub(super) fn add(&mut self, table: &Table, spec: &Spec) -> io::Result<(i32, u32)> {
        let bytes = spec.target.dir();
        let mask = table.needed_kernel_mask(bytes, spec.change, spec.attributes).unwrap_or_default();
        if let Some(wd) = table.wd_for_dir(bytes) {
            let dir = self.dirs.get_mut(&wd).ok_or_else(|| io::Error::other("missing vnode watch"))?;
            dir.subscribe(&self.queue, wd, &spec.target, table)?;
            return Ok((wd, mask));
        }
        let wd = self.next;
        self.next = wd.checked_add(1).ok_or_else(|| io::Error::other("watch IDs exhausted"))?;
        let path = PathBuf::from(OsStr::from_bytes(bytes));
        let file = vnode::watch(&self.queue, &path, wd, 0)?;
        let listing = Arc::new(list(&path, &file)?);
        let mut dir =
            Directory { path, file, listing, serial: 0, sample: None, children: HashMap::new(), names: HashMap::new() };
        dir.subscribe(&self.queue, wd, &spec.target, table)?;
        self.dirs.insert(wd, dir);
        Ok((wd, mask))
    }

    pub(super) fn remove(&mut self, wd: i32) {
        if self.dirs.remove(&wd).is_some_and(|dir| dir.sample.is_some()) {
            let _ = vnode::timer(&self.queue, wd, false);
        }
    }

    pub(super) fn prune(&mut self, wd: i32, table: &Table) {
        if let Some(dir) = self.dirs.get_mut(&wd) {
            if !table.watches_directory(wd) && dir.sample.take().is_some() {
                let _ = vnode::timer(&self.queue, wd, false);
            }
            if dir.sample.is_some() || !table.watches_directory(wd) {
                dir.retain(|name| table.watches_file(wd, name));
            }
        }
    }
}

fn list(path: &Path, file: &File) -> io::Result<Listing> {
    let device = host::file_metadata(file)?.dev();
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

    fn subscribe(&mut self, queue: &OwnedFd, wd: i32, target: &Target, table: &Table) -> io::Result<()> {
        match target {
            Target::File { name, .. } => self.open_child(queue, wd, name),
            Target::Directory(_) => self.cover_directory(queue, wd, table),
        }
    }

    fn cover_directory(&mut self, queue: &OwnedFd, wd: i32, table: &Table) -> io::Result<()> {
        if self.sample.is_some() {
            return Ok(());
        }
        let listing = Arc::clone(&self.listing);
        if listing.len() <= CHILD_LIMIT {
            let result = listing.keys().try_for_each(|name| self.open_child(queue, wd, name));
            if result.is_ok() {
                return Ok(());
            }
        }
        self.retain(|name| table.watches_file(wd, name));
        let sample = Sample::new();
        vnode::timer(queue, wd, true)?;
        self.sample = Some(Arc::new(sample));
        Ok(())
    }

    fn open_child(&mut self, queue: &OwnedFd, wd: i32, name: &[u8]) -> io::Result<()> {
        if self.children.contains_key(name) {
            return Ok(());
        }
        let path = self.path.join(OsStr::from_bytes(name));
        match host::symlink_metadata(&path) {
            // HOST(Path::is_file, pure): inspect the metadata already returned by the host
            Ok(meta) if !meta.is_file() => return Ok(()),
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
        match vnode::watch(queue, &path, wd, token) {
            Ok(file) => {
                self.names.insert(token, name.to_vec());
                self.children.insert(name.to_vec(), (token, file));
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound || e.raw_os_error() == Some(libc::ELOOP) => {}
            Err(e) => return Err(e),
        }
        Ok(())
    }

    fn refresh(&mut self, queue: &OwnedFd, wd: i32, table: &Table, changes: &mut Changes) -> io::Result<()> {
        let next = Arc::new(list(&self.path, &self.file)?);
        let before = std::mem::replace(&mut self.listing, Arc::clone(&next));
        self.retain(|name| next.contains_key(name) && next.get(name) == before.get(name));
        for name in next.keys() {
            if table.watches_file(wd, name) {
                self.open_child(queue, wd, name)?;
            }
        }
        if table.watches_directory(wd) {
            self.cover_directory(queue, wd, table)?;
        }
        changes.compare(wd, &before, &next);
        Ok(())
    }
}

fn sample_directory(state: &State, wd: i32) {
    let (path, listing, previous) = {
        let shared = state.lock();
        let Some(dir) = shared.backend.dirs.get(&wd) else { return };
        let Some(sample) = &dir.sample else { return };
        (dir.path.clone(), Arc::clone(&dir.listing), Arc::clone(sample))
    };
    let (next, mut records) = previous.scan(wd, &path, &listing, &state.stop);
    let mut shared = state.lock();
    let Some(dir) = shared.backend.dirs.get_mut(&wd) else { return };
    if !dir.sample.as_ref().is_some_and(|sample| Arc::ptr_eq(sample, &previous)) {
        return;
    }
    dir.sample = Some(Arc::new(next));
    records.retain(|record| !dir.children.contains_key(&record.name));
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
            if token == vnode::TIMER {
                sample_directory(state, wd);
            }
        }
    }
}

fn dispatch(shared: &mut Shared, state: &State, events: &[(i32, u32, u32)]) {
    let mut records = Vec::new();
    let mut dirty = HashSet::new();
    for &(wd, token, notes) in events {
        if let Some(dir) = shared.backend.dirs.get(&wd) {
            observe(dir, wd, token, notes, &mut records, &mut dirty);
        }
    }
    let mut changes = Changes::default();
    for &wd in &dirty {
        let backend = &mut shared.backend;
        if let Some(dir) = backend.dirs.get_mut(&wd)
            && let Err(error) = dir.refresh(&backend.queue, wd, &shared.table, &mut changes)
        {
            let end = if error.kind() == io::ErrorKind::NotFound { DirEnd::Gone } else { DirEnd::Stopped };
            records.push(Record { wd, mask: end.mask(), cookie: 0, name: Vec::new() });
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

const fn dir_end(notes: u32) -> Option<DirEnd> {
    if notes & (libc::NOTE_DELETE | libc::NOTE_RENAME) != 0 {
        Some(DirEnd::Gone)
    } else if notes & libc::NOTE_REVOKE != 0 {
        Some(DirEnd::Stopped)
    } else {
        None
    }
}

fn observe(dir: &Directory, wd: i32, token: u32, notes: u32, records: &mut Vec<Record>, dirty: &mut HashSet<i32>) {
    let write = notes & (libc::NOTE_WRITE | libc::NOTE_EXTEND) != 0;
    let mut mask = if notes & libc::NOTE_ATTRIB != 0 { IN_ATTRIB } else { 0 };
    let name = if token == 0 {
        if let Some(end) = dir_end(notes) {
            mask = end.mask();
        } else if write {
            dirty.insert(wd);
        }
        Vec::new()
    } else {
        let Some(name) = dir.names.get(&token) else { return };
        if dir_end(notes).is_some() {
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

        for (notes, expect_end, expect_actions) in [
            (libc::NOTE_REVOKE, DirEnd::Stopped, &[Action::Stopped][..]),
            (libc::NOTE_REVOKE | libc::NOTE_ATTRIB, DirEnd::Stopped, &[Action::Stopped]),
            (libc::NOTE_REVOKE | libc::NOTE_WRITE, DirEnd::Stopped, &[Action::Stopped]),
            (libc::NOTE_DELETE, DirEnd::Gone, &[Action::Deleted, Action::Stopped]),
            (libc::NOTE_DELETE | libc::NOTE_REVOKE, DirEnd::Gone, &[Action::Deleted, Action::Stopped]),
            (libc::NOTE_RENAME, DirEnd::Gone, &[Action::Deleted, Action::Stopped]),
            (libc::NOTE_RENAME | libc::NOTE_REVOKE, DirEnd::Gone, &[Action::Deleted, Action::Stopped]),
        ] {
            assert_eq!(dir_end(notes), Some(expect_end));
            let mut records = Vec::new();
            let mut dirty = HashSet::new();
            observe(dir, wd, 0, notes, &mut records, &mut dirty);
            assert!(dirty.is_empty());
            let mut table = Table::default();
            let dir_watch = table.add(
                1,
                wd,
                0,
                Spec {
                    target: Target::Directory(b"/d".to_vec()),
                    change: true,
                    attributes: true,
                    client: Client::Callback,
                },
            );
            let file_watch = table.add(
                2,
                wd,
                0,
                Spec {
                    target: Target::File { dir: b"/d".to_vec(), name: b"f".to_vec() },
                    change: true,
                    attributes: true,
                    client: Client::Buffer,
                },
            );
            let (mut out, mut rm) = (Vec::new(), Vec::new());
            table.route(&records, Instant::now(), &mut out, &mut rm);
            assert!(table.is_empty());
            assert_eq!(rm, vec![wd]);
            assert_eq!(out.iter().filter(|d| d.id == dir_watch).map(|d| d.action).collect::<Vec<_>>(), expect_actions);
            assert_eq!(
                out.iter().filter(|d| d.id == file_watch).map(|d| d.action).collect::<Vec<_>>(),
                [Action::Stopped]
            );
        }
        assert_eq!(dir_end(libc::NOTE_ATTRIB | libc::NOTE_WRITE | libc::NOTE_LINK), None);
    }
}
