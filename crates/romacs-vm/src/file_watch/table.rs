//! Pure routing and state table for the native file watcher: one kernel
//! watch per directory, basename routing, rename pairing with a 0.1 s
//! deadline, GNU's stop rule (preserving watches on backup renames),
//! reference-counted directory teardown, and buffer-event folding.
//!
//! Holds no Lisp values and performs no I/O; unit tests feed it raw
//! [`Record`] slices directly.
use crate::prim::InotifyRecord as Record;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;

pub(crate) const IN_MODIFY: u32 = 0x0000_0002;
pub(crate) const IN_ATTRIB: u32 = 0x0000_0004;
pub(crate) const IN_MOVED_FROM: u32 = 0x0000_0040;
pub(crate) const IN_MOVED_TO: u32 = 0x0000_0080;
pub(crate) const IN_CREATE: u32 = 0x0000_0100;
pub(crate) const IN_DELETE: u32 = 0x0000_0200;
pub(crate) const IN_DELETE_SELF: u32 = 0x0000_0400;
pub(crate) const IN_MOVE_SELF: u32 = 0x0000_0800;
pub(crate) const IN_UNMOUNT: u32 = 0x0000_2000;
pub(crate) const IN_Q_OVERFLOW: u32 = 0x0000_4000;
pub(crate) const IN_IGNORED: u32 = 0x0000_8000;
pub(crate) const IN_DONT_FOLLOW: u32 = 0x0200_0000;
pub(crate) const IN_EXCL_UNLINK: u32 = 0x0400_0000;
pub(crate) const IN_MASK_ADD: u32 = 0x2000_0000;

pub(crate) const BASE_MASK: u32 = IN_DONT_FOLLOW | IN_EXCL_UNLINK;
pub(crate) const CHANGE_MASK: u32 =
    IN_CREATE | IN_DELETE | IN_DELETE_SELF | IN_MODIFY | IN_MOVE_SELF | IN_MOVED_FROM | IN_MOVED_TO;
pub(crate) const ATTRIB_MASK: u32 = IN_ATTRIB;

/// Wait before an unpaired `IN_MOVED_FROM` turns into `deleted`, matching
/// GNU `filenotify.el`'s 0.1 s `file-notify--check-pending-rename` timer.
pub(crate) const RENAME_DEADLINE: Duration = Duration::from_millis(100);

pub(crate) type WatchId = u64;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Target {
    File { dir: Vec<u8>, name: Vec<u8> },
    Directory(Vec<u8>),
}

impl Target {
    pub(crate) fn dir(&self) -> &[u8] {
        match self {
            Self::File { dir, .. } | Self::Directory(dir) => dir,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Client {
    Callback,
    Buffer,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Spec {
    pub target: Target,
    pub change: bool,
    pub attributes: bool,
    pub client: Client,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Action {
    Created,
    Changed,
    AttributeChanged,
    Deleted,
    Renamed,
    Stopped,
    /// `IN_Q_OVERFLOW` for a [`Client::Buffer`] watch: main runs a native
    /// stale check on the buffer instead of dropping the event.
    Overflow,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Delivery {
    pub id: WatchId,
    pub action: Action,
    pub file: Vec<u8>,
    pub file1: Option<Vec<u8>>,
    pub client: Client,
}

#[derive(Debug)]
struct Watch {
    id: WatchId,
    wd: i32,
    dir: Arc<[u8]>,
    name: Option<Vec<u8>>,
    change: bool,
    attributes: bool,
    client: Client,
}

impl Watch {
    fn full_path(&self) -> Vec<u8> {
        match &self.name {
            Some(name) => join_path(&self.dir, name),
            None => self.dir.to_vec(),
        }
    }

    fn is_dir_watch(&self) -> bool {
        self.name.is_none()
    }
}

#[derive(Debug)]
struct DirEntry {
    kernel_mask: u32,
    paths: Vec<Vec<u8>>,
    by_name: HashMap<Vec<u8>, Vec<WatchId>>,
    dir_watches: Vec<WatchId>,
    refcount: usize,
}

impl DirEntry {
    fn new(path: Vec<u8>, kernel_mask: u32) -> Self {
        Self {
            kernel_mask,
            paths: vec![path],
            by_name: HashMap::new(),
            dir_watches: Vec::new(),
            refcount: 0,
        }
    }

    fn matches(&self, name: &[u8], out: &mut Vec<WatchId>) {
        out.clear();
        out.extend_from_slice(&self.dir_watches);
        if !name.is_empty()
            && let Some(ids) = self.by_name.get(name)
        {
            out.extend_from_slice(ids);
        }
    }

    fn all_watches(&self) -> Vec<WatchId> {
        let mut ids = self.dir_watches.clone();
        for list in self.by_name.values() {
            ids.extend_from_slice(list);
        }
        ids
    }
}

#[derive(Debug)]
struct PendingRename {
    wd: i32,
    dir: Arc<[u8]>,
    name: Vec<u8>,
    cookie: u32,
    watches: Vec<WatchId>,
    deadline: std::time::Instant,
}

/// How a watched directory ended: deleted or moved itself, or merely
/// stopped (unmount, kernel `IN_IGNORED`, overflow revalidation).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum DirEnd {
    Gone,
    Stopped,
}

#[derive(Debug, Default)]
pub(crate) struct Table {
    watches: HashMap<WatchId, Watch>,
    dirs: HashMap<i32, DirEntry>,
    wd_by_dir: HashMap<Vec<u8>, i32>,
    pending_rename: Option<PendingRename>,
}

impl Table {
    pub(crate) fn is_empty(&self) -> bool {
        self.watches.is_empty()
    }

    pub(crate) fn valid(&self, id: WatchId) -> bool {
        self.watches.contains_key(&id)
    }

    pub(crate) fn is_dir_watch(&self, id: WatchId) -> bool {
        self.watches.get(&id).is_some_and(Watch::is_dir_watch)
    }

    /// Whether a watch still needs directory WD.
    pub(super) fn has_dir(&self, wd: i32) -> bool {
        self.dirs.contains_key(&wd)
    }

    #[cfg(target_os = "macos")]
    pub(super) fn watches_file(&self, wd: i32, name: &[u8]) -> bool {
        self.dirs.get(&wd).is_some_and(|entry| entry.by_name.contains_key(name))
    }

    #[cfg(target_os = "macos")]
    pub(super) fn watches_directory(&self, wd: i32) -> bool {
        self.dirs.get(&wd).is_some_and(|entry| !entry.dir_watches.is_empty())
    }

    #[cfg(target_os = "macos")]
    pub(super) fn watched_files(&self, wd: i32) -> impl Iterator<Item = &[u8]> {
        self.dirs.get(&wd).into_iter().flat_map(|entry| entry.by_name.keys().map(Vec::as_slice))
    }

    /// Mask needed from `inotify_add_watch`, or `None` when DIR already has
    /// a kernel watch covering CHANGE and ATTRIBUTES.
    pub(crate) fn needed_kernel_mask(&self, dir: &[u8], change: bool, attributes: bool) -> Option<u32> {
        let want = request_mask(change, attributes);
        let existing = self.wd_by_dir.get(dir).and_then(|wd| self.dirs.get(wd));
        let covered = existing.is_some_and(|entry| entry.kernel_mask & want == want);
        (!covered).then_some(want | IN_MASK_ADD)
    }

    pub(crate) fn wd_for_dir(&self, dir: &[u8]) -> Option<i32> {
        self.wd_by_dir.get(dir).copied()
    }

    /// Register SPEC under caller-allocated ID and kernel descriptor WD
    /// (after `inotify_add_watch` succeeded with `added_mask`, or reusing an
    /// existing WD).
    pub(crate) fn add(&mut self, id: WatchId, wd: i32, added_mask: u32, spec: Spec) -> WatchId {
        let (dir_vec, name) = match spec.target {
            Target::File { dir, name } => (dir, Some(name)),
            Target::Directory(dir) => (dir, None),
        };
        let entry = self.dirs.entry(wd).or_insert_with(|| DirEntry::new(dir_vec.clone(), added_mask));
        entry.kernel_mask |= added_mask;
        if !entry.paths.iter().any(|p| p == &dir_vec) {
            entry.paths.push(dir_vec.clone());
        }
        entry.refcount += 1;
        match &name {
            Some(base) => entry.by_name.entry(base.clone()).or_default().push(id),
            None => entry.dir_watches.push(id),
        }
        self.wd_by_dir.insert(dir_vec.clone(), wd);
        let Spec { change, attributes, client, .. } = spec;
        self.watches.insert(id, Watch { id, wd, dir: Arc::from(dir_vec), name, change, attributes, client });
        id
    }

    /// Remove watch ID, returning `(wd, pending_deleted, deadline_changed)`:
    /// the directory the watch was under, for the backend to release, an
    /// already-read pending `moved-from` for ID converted to `deleted` (matching
    /// GNU `file-notify--pending-rename`), and whether the rename deadline was
    /// cleared.
    pub(crate) fn remove(&mut self, id: WatchId) -> (Option<i32>, Option<Delivery>, bool) {
        let mut pending_deleted = None;
        let mut deadline_changed = false;
        if let Some(pending) = &mut self.pending_rename
            && let Some(pos) = pending.watches.iter().position(|&w| w == id)
        {
            pending.watches.swap_remove(pos);
            if let Some(watch) = self.watches.get(&id) {
                pending_deleted = Some(Delivery {
                    id,
                    action: Action::Deleted,
                    file: join_path(&watch.dir, &pending.name),
                    file1: None,
                    client: watch.client,
                });
            }
            if pending.watches.is_empty() {
                self.pending_rename = None;
                deadline_changed = true;
            }
        }
        let wd = self.watches.get(&id).map(|watch| watch.wd);
        self.unlink_watch(id);
        (wd, pending_deleted, deadline_changed)
    }

    /// Snapshot of `(wd, path, kernel_mask)` for every active directory watch,
    /// used to revalidate kernel subscriptions after `IN_Q_OVERFLOW`.
    pub(crate) fn dir_probes(&self) -> Vec<(i32, Vec<u8>, u32)> {
        self.dirs
            .iter()
            .filter_map(|(&wd, entry)| {
                entry.paths.first().map(|p| (wd, p.clone(), entry.kernel_mask))
            })
            .collect()
    }

    /// Stop all watches on directory WD after overflow revalidation finds it
    /// gone or replaced, dropping any queued `Overflow` for those watches.
    pub(crate) fn invalidate_dir(
        &mut self,
        wd: i32,
        need_rm_wd: bool,
        out: &mut Vec<Delivery>,
        rm_wds: &mut Vec<i32>,
    ) {
        let stopped: Vec<WatchId> = self.dirs.get(&wd).map(DirEntry::all_watches).unwrap_or_default();
        out.retain(|d| !(d.action == Action::Overflow && stopped.contains(&d.id)));
        self.drop_dir(wd, DirEnd::Stopped, need_rm_wd, out, rm_wds);
    }

    /// Next expiry time of a pending rename that still has interested watches.
    #[cfg(any(test, target_os = "linux"))]
    pub(crate) fn deadline(&self) -> Option<std::time::Instant> {
        self.pending_rename
            .as_ref()
            .filter(|p| !p.watches.is_empty())
            .map(|p| p.deadline)
    }

    /// Flush an expired pending rename as `deleted` (and `stopped` when it
    /// was the watched file itself).
    pub(crate) fn expire(&mut self, now: std::time::Instant, out: &mut Vec<Delivery>, rm_wds: &mut Vec<i32>) {
        if self.pending_rename.as_ref().is_some_and(|p| now >= p.deadline) {
            self.flush_pending_rename(out, rm_wds);
        }
    }

    /// Route kernel RECORDS at NOW into OUT, collecting any kernel WDs whose
    /// last watch stopped (other than via `IN_IGNORED`) into `rm_wds`.
    pub(crate) fn route(
        &mut self,
        records: &[Record],
        now: std::time::Instant,
        out: &mut Vec<Delivery>,
        rm_wds: &mut Vec<i32>,
    ) {
        let mut scratch = Vec::new();
        for record in records {
            if record.mask & IN_Q_OVERFLOW != 0 {
                self.route_overflow(out);
            }
            if !self.dirs.contains_key(&record.wd) {
                continue;
            }
            self.route_record(record, now, &mut scratch, out, rm_wds);
        }
        self.expire(now, out, rm_wds);
    }

    fn route_overflow(&self, out: &mut Vec<Delivery>) {
        let told: HashSet<WatchId> = out.iter().filter(|d| d.action == Action::Overflow).map(|d| d.id).collect();
        for watch in self.watches.values() {
            if watch.client != Client::Buffer || told.contains(&watch.id) {
                continue;
            }
            out.push(Delivery {
                id: watch.id,
                action: Action::Overflow,
                file: watch.full_path(),
                file1: None,
                client: Client::Buffer,
            });
        }
    }

    fn route_record(
        &mut self,
        record: &Record,
        now: std::time::Instant,
        scratch: &mut Vec<WatchId>,
        out: &mut Vec<Delivery>,
        rm_wds: &mut Vec<i32>,
    ) {
        let mask = record.mask;
        if mask & IN_CREATE != 0 {
            self.route_simple(record, Action::Created, true, false, scratch, out, rm_wds);
        }
        if mask & IN_MODIFY != 0 {
            self.route_simple(record, Action::Changed, true, false, scratch, out, rm_wds);
        }
        if mask & IN_ATTRIB != 0 {
            self.route_simple(record, Action::AttributeChanged, false, true, scratch, out, rm_wds);
        }
        if mask & IN_DELETE != 0 {
            self.route_simple(record, Action::Deleted, true, false, scratch, out, rm_wds);
        }
        if mask & (IN_DELETE_SELF | IN_MOVE_SELF) != 0 {
            self.drop_dir(record.wd, DirEnd::Gone, mask & IN_IGNORED == 0, out, rm_wds);
        }
        if mask & IN_MOVED_FROM != 0 {
            self.route_moved_from(record, now, scratch, out, rm_wds);
        }
        if mask & IN_MOVED_TO != 0 {
            self.route_moved_to(record, scratch, out, rm_wds);
        }
        if mask & (IN_UNMOUNT | IN_IGNORED) != 0 {
            self.drop_dir(record.wd, DirEnd::Stopped, mask & IN_IGNORED == 0, out, rm_wds);
        }
    }

    #[expect(clippy::too_many_arguments, reason = "internal routing helper sharing scratch and output buffers")]
    fn route_simple(
        &mut self,
        record: &Record,
        action: Action,
        need_change: bool,
        need_attrib: bool,
        scratch: &mut Vec<WatchId>,
        out: &mut Vec<Delivery>,
        rm_wds: &mut Vec<i32>,
    ) {
        let Some(entry) = self.dirs.get(&record.wd) else { return };
        entry.matches(&record.name, scratch);
        scratch.retain(|id| {
            self.watches.get(id).is_some_and(|w| {
                (need_change && w.change) || (need_attrib && w.attributes)
            })
        });
        if scratch.is_empty() {
            return;
        }
        self.flush_pending_rename(out, rm_wds);
        let ids = std::mem::take(scratch);
        for id in &ids {
            let Some(watch) = self.watches.get(id) else { continue };
            let file = join_path(&watch.dir, &record.name);
            let client = watch.client;
            let is_dir = watch.is_dir_watch();
            let should_stop = action == Action::Deleted && file == watch.full_path();
            push_delivery(out, Delivery { id: *id, action, file: file.clone(), file1: None, client }, is_dir);
            if should_stop {
                self.stop_watch(*id, file, client, out, rm_wds);
            }
        }
        *scratch = ids;
    }

    fn route_moved_from(
        &mut self,
        record: &Record,
        now: std::time::Instant,
        scratch: &mut Vec<WatchId>,
        out: &mut Vec<Delivery>,
        rm_wds: &mut Vec<i32>,
    ) {
        self.flush_pending_rename(out, rm_wds);
        if !self.dirs.contains_key(&record.wd) {
            return;
        }
        let watches = self.matching_change_watches(record.wd, &record.name, scratch);
        let dir = self.dir_bytes_for(record.wd, &watches, &Arc::from(&b""[..]));
        self.pending_rename = Some(PendingRename {
            wd: record.wd,
            dir,
            name: record.name.clone(),
            cookie: record.cookie,
            watches,
            deadline: now + RENAME_DEADLINE,
        });
    }

    fn route_moved_to(
        &mut self,
        record: &Record,
        scratch: &mut Vec<WatchId>,
        out: &mut Vec<Delivery>,
        rm_wds: &mut Vec<i32>,
    ) {
        let paired = self
            .pending_rename
            .as_ref()
            .is_some_and(|p| p.cookie == record.cookie);
        if !paired {
            self.route_simple(record, Action::Created, true, false, scratch, out, rm_wds);
            return;
        }
        let Some(mut pending) = self.pending_rename.take() else { return };
        let target_ids = self.matching_change_watches(record.wd, &record.name, scratch);
        let to_dir = self.dir_bytes_for(record.wd, &target_ids, &pending.dir);
        let mut all_ids = std::mem::take(&mut pending.watches);
        for id in target_ids {
            if !all_ids.contains(&id) {
                all_ids.push(id);
            }
        }
        self.deliver_paired_rename(&all_ids, &pending, record, &to_dir, out, rm_wds);
    }

    fn matching_change_watches(&self, wd: i32, name: &[u8], scratch: &mut Vec<WatchId>) -> Vec<WatchId> {
        let Some(entry) = self.dirs.get(&wd) else { return Vec::new() };
        entry.matches(name, scratch);
        scratch
            .iter()
            .copied()
            .filter(|id| self.watches.get(id).is_some_and(|w| w.change))
            .collect()
    }

    fn dir_bytes_for(&self, wd: i32, ids: &[WatchId], fallback: &Arc<[u8]>) -> Arc<[u8]> {
        ids.first()
            .and_then(|id| self.watches.get(id))
            .map(|w| Arc::clone(&w.dir))
            .or_else(|| self.dirs.get(&wd).and_then(|e| e.paths.first()).map(|p| Arc::from(p.as_slice())))
            .unwrap_or_else(|| Arc::clone(fallback))
    }

    fn deliver_paired_rename(
        &mut self,
        ids: &[WatchId],
        pending: &PendingRename,
        record: &Record,
        to_dir: &Arc<[u8]>,
        out: &mut Vec<Delivery>,
        rm_wds: &mut Vec<i32>,
    ) {
        for &id in ids {
            let Some(watch) = self.watches.get(&id) else { continue };
            let from_dir = if watch.wd == pending.wd { &watch.dir } else { &pending.dir };
            let dest_dir = if watch.wd == record.wd { &watch.dir } else { to_dir };
            let from_path = join_path(from_dir, &pending.name);
            let to_path = join_path(dest_dir, &record.name);
            let client = watch.client;
            let is_dir = watch.is_dir_watch();
            let should_stop = from_path == watch.full_path() && !is_backup_name(&to_path);
            push_delivery(
                out,
                Delivery { id, action: Action::Renamed, file: from_path.clone(), file1: Some(to_path), client },
                is_dir,
            );
            if should_stop {
                self.stop_watch(id, from_path, client, out, rm_wds);
            }
        }
    }

    /// Stop every watch under WD when its directory ends. On `DirEnd::Gone`
    /// (`IN_DELETE_SELF` / `IN_MOVE_SELF`) directory watches with `change`
    /// receive `Deleted` before `Stopped`; every other watch under that
    /// directory receives `Stopped` so auto-revert rebinds or polls.
    fn drop_dir(&mut self, wd: i32, end: DirEnd, need_rm_wd: bool, out: &mut Vec<Delivery>, rm_wds: &mut Vec<i32>) {
        if self.pending_rename.as_ref().is_some_and(|p| p.wd == wd) {
            self.flush_pending_rename(out, rm_wds);
        }
        let Some(entry) = self.dirs.remove(&wd) else { return };
        self.forget_dir_paths(wd, &entry.paths);
        for id in entry.all_watches() {
            if let Some(watch) = self.watches.remove(&id) {
                let file = watch.full_path();
                if end == DirEnd::Gone && watch.is_dir_watch() && watch.change {
                    out.push(Delivery {
                        id,
                        action: Action::Deleted,
                        file: file.clone(),
                        file1: None,
                        client: watch.client,
                    });
                }
                out.push(Delivery {
                    id,
                    action: Action::Stopped,
                    file,
                    file1: None,
                    client: watch.client,
                });
            }
        }
        if need_rm_wd {
            rm_wds.push(wd);
        }
    }

    /// Drop each of PATHS from `wd_by_dir` while it still maps to WD.
    fn forget_dir_paths(&mut self, wd: i32, paths: &[Vec<u8>]) {
        for path in paths {
            if self.wd_by_dir.get(path) == Some(&wd) {
                self.wd_by_dir.remove(path);
            }
        }
    }

    fn flush_pending_rename(&mut self, out: &mut Vec<Delivery>, rm_wds: &mut Vec<i32>) {
        let Some(pending) = self.pending_rename.take() else { return };
        for id in pending.watches {
            let Some(watch) = self.watches.get(&id) else { continue };
            let file = join_path(&watch.dir, &pending.name);
            let client = watch.client;
            let is_dir = watch.is_dir_watch();
            let should_stop = file == watch.full_path();
            push_delivery(
                out,
                Delivery { id, action: Action::Deleted, file: file.clone(), file1: None, client },
                is_dir,
            );
            if should_stop {
                self.stop_watch(id, file, client, out, rm_wds);
            }
        }
    }

    fn stop_watch(&mut self, id: WatchId, file: Vec<u8>, client: Client, out: &mut Vec<Delivery>, rm_wds: &mut Vec<i32>) {
        if let Some(wd) = self.unlink_watch(id) {
            rm_wds.push(wd);
        }
        out.push(Delivery { id, action: Action::Stopped, file, file1: None, client });
    }

    fn unlink_watch(&mut self, id: WatchId) -> Option<i32> {
        let watch = self.watches.remove(&id)?;
        let entry = self.dirs.get_mut(&watch.wd)?;
        match &watch.name {
            Some(base) => {
                if let Some(list) = entry.by_name.get_mut(base) {
                    list.retain(|&w| w != id);
                    if list.is_empty() {
                        entry.by_name.remove(base);
                    }
                }
            }
            None => entry.dir_watches.retain(|&w| w != id),
        }
        entry.refcount = entry.refcount.saturating_sub(1);
        if entry.refcount == 0 {
            let removed = self.dirs.remove(&watch.wd)?;
            self.forget_dir_paths(watch.wd, &removed.paths);
            Some(watch.wd)
        } else {
            None
        }
    }
}

pub(crate) fn request_mask(change: bool, attributes: bool) -> u32 {
    BASE_MASK | if change { CHANGE_MASK } else { 0 } | if attributes { ATTRIB_MASK } else { 0 }
}

/// Append DELIVERY to OUT, folding redundant non-terminal notifications for
/// [`Client::Buffer`] watches within a single batch.
pub(crate) fn push_delivery(out: &mut Vec<Delivery>, delivery: Delivery, is_dir_watch: bool) {
    if delivery.client == Client::Buffer && can_fold(out, &delivery, is_dir_watch) {
        return;
    }
    out.push(delivery);
}

fn can_fold(out: &[Delivery], delivery: &Delivery, is_dir_watch: bool) -> bool {
    let Some(last) = out.iter().rev().find(|d| d.id == delivery.id) else {
        return false;
    };
    match delivery.action {
        Action::Overflow => last.action == Action::Overflow,
        Action::Changed | Action::AttributeChanged | Action::Created if !is_dir_watch => {
            matches!(last.action, Action::Created | Action::Changed | Action::AttributeChanged)
        }
        Action::Changed | Action::AttributeChanged => last.action == delivery.action,
        _ => false,
    }
}

fn join_path(dir: &[u8], name: &[u8]) -> Vec<u8> {
    if name.is_empty() {
        return dir.to_vec();
    }
    let mut path = Vec::with_capacity(dir.len() + 1 + name.len());
    path.extend_from_slice(dir);
    if !dir.ends_with(b"/") {
        path.push(b'/');
    }
    path.extend_from_slice(name);
    path
}

/// GNU `backup-file-name-p`: default matches names ending in `~`.
fn is_backup_name(path: &[u8]) -> bool {
    path.ends_with(b"~")
}

#[cfg(test)]
mod tests;
