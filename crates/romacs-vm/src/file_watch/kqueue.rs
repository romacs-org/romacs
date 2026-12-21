//! A vnode reports changes to itself, without child names. Keep a directory
//! listing for moves and replacements, and open event-only descriptors for
//! the children whose in-place writes or attribute changes matter.
use super::snapshot::{Changes, Listing};
use super::table::{IN_ATTRIB, IN_DELETE_SELF, IN_MODIFY, IN_UNMOUNT, Spec, Table, Target};
use super::worker::{Shared, State, deliver, drain_eventfd};
use crate::host::{self, vnode};
use crate::prim::InotifyRecord as Record;
use std::collections::{HashMap, HashSet};
use std::ffi::OsStr;
use std::fs::File;
use std::io;
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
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

struct Directory {
    path: PathBuf,
    file: File,
    listing: Listing,
    children: HashMap<Vec<u8>, File>,
    names: HashMap<RawFd, Vec<u8>>,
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
            dir.subscribe(&self.queue, wd, &spec.target)?;
            return Ok((wd, mask));
        }
        let wd = self.next;
        self.next = wd.checked_add(1).ok_or_else(|| io::Error::other("watch IDs exhausted"))?;
        let path = PathBuf::from(OsStr::from_bytes(bytes));
        let file = vnode::watch(&self.queue, &path, wd, true)?;
        let listing = list(&path, &file)?;
        let mut dir = Directory { path, file, listing, children: HashMap::new(), names: HashMap::new() };
        dir.subscribe(&self.queue, wd, &spec.target)?;
        self.dirs.insert(wd, dir);
        Ok((wd, mask))
    }

    pub(super) fn remove(&mut self, wd: i32) {
        self.dirs.remove(&wd);
    }

    pub(super) fn prune(&mut self, wd: i32, table: &Table) {
        if let Some(dir) = self.dirs.get_mut(&wd) {
            dir.retain(|name| table.watches_child(wd, name));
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
        self.children.retain(|name, file| {
            if keep(name) {
                return true;
            }
            self.names.remove(&file.as_raw_fd());
            false
        });
    }

    fn insert(&mut self, name: Vec<u8>, file: File) {
        self.names.insert(file.as_raw_fd(), name.clone());
        self.children.insert(name, file);
    }

    fn subscribe(&mut self, queue: &OwnedFd, wd: i32, target: &Target) -> io::Result<()> {
        match target {
            Target::File { name, .. } => self.open_child(queue, wd, name),
            Target::Directory(_) => {
                let mut added = Vec::new();
                for name in self.listing.keys() {
                    if !self.children.contains_key(name)
                        && let Some(file) = child(queue, wd, &self.path, name)?
                    {
                        added.push((name.clone(), file));
                    }
                }
                for (name, file) in added {
                    self.insert(name, file);
                }
                Ok(())
            }
        }
    }

    fn open_child(&mut self, queue: &OwnedFd, wd: i32, name: &[u8]) -> io::Result<()> {
        if !self.children.contains_key(name)
            && let Some(file) = child(queue, wd, &self.path, name)?
        {
            self.insert(name.to_vec(), file);
        }
        Ok(())
    }

    fn refresh(&mut self, queue: &OwnedFd, wd: i32, table: &Table, changes: &mut Changes) -> io::Result<()> {
        let next = list(&self.path, &self.file)?;
        let before = std::mem::take(&mut self.listing);
        self.retain(|name| next.contains_key(name) && next.get(name) == before.get(name));
        for name in next.keys() {
            if table.watches_child(wd, name) {
                self.open_child(queue, wd, name)?;
            }
        }
        changes.compare(wd, &before, &next);
        self.listing = next;
        Ok(())
    }
}

fn child(queue: &OwnedFd, wd: i32, path: &Path, name: &[u8]) -> io::Result<Option<File>> {
    match vnode::watch(queue, &path.join(OsStr::from_bytes(name)), wd, false) {
        Ok(file) => Ok(Some(file)),
        Err(e) if e.kind() == io::ErrorKind::NotFound || e.raw_os_error() == Some(libc::ELOOP) => Ok(None),
        Err(e) => Err(e),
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
    }
}

fn dispatch(shared: &mut Shared, state: &State, events: &[(i32, RawFd, u32)]) {
    let mut records = Vec::new();
    let mut dirty = HashSet::new();
    for &(wd, fd, notes) in events {
        if let Some(dir) = shared.backend.dirs.get(&wd) {
            observe(dir, wd, fd, notes, &mut records, &mut dirty);
        }
    }
    let mut changes = Changes::default();
    for &wd in &dirty {
        let backend = &mut shared.backend;
        if let Some(dir) = backend.dirs.get_mut(&wd)
            && let Err(error) = dir.refresh(&backend.queue, wd, &shared.table, &mut changes)
        {
            let mask = if error.kind() == io::ErrorKind::NotFound { IN_DELETE_SELF } else { IN_UNMOUNT };
            records.push(Record { wd, mask, cookie: 0, name: Vec::new() });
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

fn observe(dir: &Directory, wd: i32, fd: RawFd, notes: u32, records: &mut Vec<Record>, dirty: &mut HashSet<i32>) {
    let gone = notes & (libc::NOTE_DELETE | libc::NOTE_RENAME | libc::NOTE_REVOKE) != 0;
    let write = notes & (libc::NOTE_WRITE | libc::NOTE_EXTEND) != 0;
    let mut mask = if notes & (libc::NOTE_ATTRIB | libc::NOTE_LINK) != 0 { IN_ATTRIB } else { 0 };
    let name = if dir.file.as_raw_fd() == fd {
        if gone {
            mask = IN_DELETE_SELF;
        } else if write {
            dirty.insert(wd);
        }
        Vec::new()
    } else {
        if gone {
            dirty.insert(wd);
            return;
        }
        let Some(name) = dir.names.get(&fd) else { return };
        if write {
            mask |= IN_MODIFY;
        }
        name.clone()
    };
    if mask != 0 {
        records.push(Record { wd, mask, cookie: 0, name });
    }
}
