//! Bounded fair sampling for kqueue directory watches and deferred explicit
//! file watches under descriptor pressure.
//!
//! Selection and metadata diffing are pure over ordered directory snapshots so
//! idle work stays O(log N + batch) per tick regardless of directory size, with
//! fair round-robin progress and eventual delivery. Only [`probe_batch`]
//! touches the host (`lstat`, never following symlinks), off the shared lock.
use super::snapshot::{Identity, Listing};
use super::table::{IN_ATTRIB, IN_MODIFY};
use crate::host;
use crate::prim::InotifyRecord as Record;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::ffi::OsStr;
use std::io;
use std::ops::Bound;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

/// Per-directory cap on opportunistic child descriptors for directory watches.
pub(super) const CHILD_LIMIT: usize = 32;
/// Backend-wide cap on opportunistic child descriptors across all directories.
pub(super) const TOTAL_DIR_CHILD_LIMIT: usize = 64;
/// How many descriptors the watcher may hold of LIMIT, the process's; `None`
/// is no limit. Only kqueue holds one for each file.
#[cfg(any(target_os = "macos", test))]
pub(super) fn share(limit: Option<u64>) -> usize {
    limit.and_then(|limit| usize::try_from(limit / 2).ok()).unwrap_or(usize::MAX)
}
/// Maximum entries examined per active timer tick for one watched directory.
/// Covers 10,000 entries in 8 active ticks (2.0 s worst-case, ~1.0 s ordinary
/// at the 250 ms kqueue timer) while capping per-tick work O(1) at any size.
pub(super) const SAMPLE_BATCH_LIMIT: usize = 1_280;
/// Minimum quiet batches before idle stride doubles (4 s at 250 ms/tick).
const QUIET_BATCHES_BEFORE_BACKOFF: u32 = 16;
/// Maximum timer ticks between batches on a long-idle directory (1 s at 250 ms/tick).
const MAX_IDLE_STRIDE: u32 = 4;
/// Maximum consecutive timer-driven refresh retries under sustained `EMFILE`/`ENFILE`.
pub(super) const MAX_REFRESH_RETRIES: u32 = 16;
/// Maximum timer ticks between refresh retries under persistent pressure (2 s at 250 ms/tick).
const MAX_REFRESH_RETRY_STRIDE: u32 = 8;

/// Outcome of recording descriptor pressure during a directory refresh.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum RefreshRetryOutcome {
    Scheduled,
    Exhausted,
}

/// Pure bounded retry scheduler for directory refreshes deferred by `EMFILE`/`ENFILE`.
///
/// The first retry runs on the next timer tick (`stride = 1`, 250 ms) so temporary
/// pressure delivers structural changes promptly; persistent pressure backs off
/// exponentially up to `MAX_REFRESH_RETRY_STRIDE` and bounds timer attempts by
/// `MAX_REFRESH_RETRIES` before returning [`RefreshRetryOutcome::Exhausted`].
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct RefreshRetry {
    pending: bool,
    attempts: u32,
    stride: u32,
    skip_remaining: u32,
}

impl RefreshRetry {
    pub(super) const fn is_pending(&self) -> bool {
        self.pending
    }

    pub(super) const fn clear(&mut self) {
        self.pending = false;
        self.attempts = 0;
        self.stride = 0;
        self.skip_remaining = 0;
    }

    /// Record a refresh failure due to `EMFILE`/`ENFILE`. Only timer-driven
    /// retries consume the bounded attempt budget so event bursts cannot exhaust it.
    pub(super) fn on_pressure(&mut self, from_timer: bool) -> RefreshRetryOutcome {
        if !self.pending {
            self.pending = true;
            self.attempts = 0;
            self.stride = 1;
            self.skip_remaining = 0;
            return RefreshRetryOutcome::Scheduled;
        }
        if !from_timer {
            return RefreshRetryOutcome::Scheduled;
        }
        self.attempts = self.attempts.saturating_add(1);
        if self.attempts >= MAX_REFRESH_RETRIES {
            self.clear();
            return RefreshRetryOutcome::Exhausted;
        }
        self.stride = (self.stride.max(1) * 2).min(MAX_REFRESH_RETRY_STRIDE);
        self.skip_remaining = self.stride.saturating_sub(1);
        RefreshRetryOutcome::Scheduled
    }

    /// Advance one timer tick; returns `true` when a deferred refresh should retry now.
    pub(super) const fn on_timer_tick(&mut self) -> bool {
        if !self.pending {
            return false;
        }
        if self.skip_remaining > 0 {
            self.skip_remaining -= 1;
            return false;
        }
        true
    }
}

/// Strategy for observing in-place child changes under a directory watch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum CoverPlan {
    DirectChildren,
    Sample,
}

/// Choose direct child descriptors only while both per-directory and backend
/// descriptor budgets remain within bounds.
pub(super) const fn cover_plan(
    already_sampling: bool,
    dir_entries: usize,
    needed_new_children: usize,
    global_dir_children: usize,
) -> CoverPlan {
    if already_sampling
        || dir_entries > CHILD_LIMIT
        || global_dir_children.saturating_add(needed_new_children) > TOTAL_DIR_CHILD_LIMIT
    {
        CoverPlan::Sample
    } else {
        CoverPlan::DirectChildren
    }
}

/// True when ERR indicates the process or system descriptor table is full.
pub(super) fn is_fd_pressure(err: &io::Error) -> bool {
    matches!(err.raw_os_error(), Some(libc::EMFILE | libc::ENFILE))
}

/// One directory entry selected for off-lock `lstat` probing.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Probe {
    pub(super) name: Vec<u8>,
    pub(super) identity: Identity,
}

/// Regular-file metadata snapshot observed through `lstat`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Stamp {
    pub(super) identity: Identity,
    pub(super) modified: std::time::SystemTime,
    pub(super) length: u64,
    pub(super) attributes: (u32, u32, u32, u64),
    pub(super) changed: (i64, i64),
}

/// Result of probing one entry off the lock.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Observation {
    Regular(Stamp),
    Skip,
}

/// Pure round-robin key cursor over ordered names.
///
/// Keying by the last examined name keeps sweep progress stable across
/// directory refreshes, insertions, and deletions without O(N) skipping.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct FairCursor {
    after: Option<Vec<u8>>,
}

impl FairCursor {
    /// Examine at most `budget` distinct entries in `listing` after the cursor,
    /// wrapping once at the end, and push probes for entries accepted by `include`.
    pub(super) fn select(
        &mut self,
        listing: &Listing,
        budget: usize,
        mut include: impl FnMut(&[u8]) -> bool,
        out: &mut Vec<Probe>,
    ) -> usize {
        if listing.is_empty() {
            self.after = None;
            return 0;
        }
        if budget == 0 {
            return 0;
        }
        let mut inspected = 0;
        let mut last = None;
        if let Some(prev) = self.after.as_deref() {
            let tail = listing.range::<[u8], _>((Bound::Excluded(prev), Bound::Unbounded));
            visit_listing(tail, budget, &mut inspected, &mut last, &mut include, out);
            if inspected < budget {
                let head = listing.range::<[u8], _>((Bound::Unbounded, Bound::Included(prev)));
                visit_listing(head, budget, &mut inspected, &mut last, &mut include, out);
            }
        } else {
            visit_listing(listing.range::<[u8], _>(..), budget, &mut inspected, &mut last, &mut include, out);
        }
        if let Some(key) = last {
            self.after = Some(key.to_vec());
        }
        inspected
    }

    /// Examine at most `budget` distinct deferred explicit names after the cursor,
    /// emitting probes for those currently present in `listing` and accepted by `include`.
    pub(super) fn select_names(
        &mut self,
        names: &BTreeSet<Vec<u8>>,
        listing: &Listing,
        budget: usize,
        mut include: impl FnMut(&[u8]) -> bool,
        out: &mut Vec<Probe>,
    ) -> usize {
        if names.is_empty() {
            self.after = None;
            return 0;
        }
        if budget == 0 {
            return 0;
        }
        let mut inspected = 0;
        let mut last = None;
        if let Some(prev) = self.after.as_deref() {
            let tail = names.range::<[u8], _>((Bound::Excluded(prev), Bound::Unbounded));
            visit_names(tail, listing, budget, &mut inspected, &mut last, &mut include, out);
            if inspected < budget {
                let head = names.range::<[u8], _>((Bound::Unbounded, Bound::Included(prev)));
                visit_names(head, listing, budget, &mut inspected, &mut last, &mut include, out);
            }
        } else {
            visit_names(names.range::<[u8], _>(..), listing, budget, &mut inspected, &mut last, &mut include, out);
        }
        if let Some(key) = last {
            self.after = Some(key.to_vec());
        }
        inspected
    }
}

fn visit_listing<'a>(
    range: std::collections::btree_map::Range<'a, Vec<u8>, Identity>,
    budget: usize,
    inspected: &mut usize,
    last: &mut Option<&'a [u8]>,
    include: &mut impl FnMut(&[u8]) -> bool,
    out: &mut Vec<Probe>,
) {
    for (name, &identity) in range {
        if *inspected >= budget {
            break;
        }
        *inspected += 1;
        *last = Some(name.as_slice());
        if include(name) {
            out.push(Probe { name: name.clone(), identity });
        }
    }
}

fn visit_names<'a>(
    range: std::collections::btree_set::Range<'a, Vec<u8>>,
    listing: &Listing,
    budget: usize,
    inspected: &mut usize,
    last: &mut Option<&'a [u8]>,
    include: &mut impl FnMut(&[u8]) -> bool,
    out: &mut Vec<Probe>,
) {
    for name in range {
        if *inspected >= budget {
            break;
        }
        *inspected += 1;
        *last = Some(name.as_slice());
        if let Some(&identity) = listing.get(name)
            && include(name)
        {
            out.push(Probe { name: name.clone(), identity });
        }
    }
}

/// Pure tick-based idle pacer: probes every timer tick while active, backs off
/// exponentially up to `MAX_IDLE_STRIDE` after sustained quiet sweeps to save
/// energy, and resets immediately on observed file or directory activity.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Pacer {
    stride: u32,
    skip_remaining: u32,
    quiet_batches: u32,
}

impl Pacer {
    const fn new() -> Self {
        Self { stride: 1, skip_remaining: 0, quiet_batches: 0 }
    }

    const fn should_probe(&mut self) -> bool {
        if self.skip_remaining > 0 {
            self.skip_remaining -= 1;
            return false;
        }
        self.skip_remaining = self.stride.saturating_sub(1);
        true
    }

    const fn note_activity(&mut self) {
        self.stride = 1;
        self.skip_remaining = 0;
        self.quiet_batches = 0;
    }

    fn note_quiet_batch(&mut self, scope_len: usize, batch_limit: usize) {
        let sweep_batches = u32::try_from(scope_len.max(1).div_ceil(batch_limit.max(1))).unwrap_or(u32::MAX);
        let threshold = sweep_batches.saturating_mul(2).max(QUIET_BATCHES_BEFORE_BACKOFF);
        self.quiet_batches = self.quiet_batches.saturating_add(1);
        if self.quiet_batches >= threshold && self.stride < MAX_IDLE_STRIDE {
            self.stride = (self.stride * 2).min(MAX_IDLE_STRIDE);
            self.quiet_batches = 0;
        }
    }
}

pub(super) struct Sample {
    generation: u64,
    since: std::time::SystemTime,
    dir_cursor: FairCursor,
    explicit_cursor: FairCursor,
    pacer: Pacer,
    last_scope_len: usize,
    last_budget: usize,
    entries: HashMap<Vec<u8>, Stamp>,
}

impl Sample {
    pub(super) fn new(generation: u64) -> Self {
        Self::with_since(generation, host::clock())
    }

    pub(super) fn with_since(generation: u64, since: std::time::SystemTime) -> Self {
        Self {
            generation,
            since,
            dir_cursor: FairCursor::default(),
            explicit_cursor: FairCursor::default(),
            pacer: Pacer::new(),
            last_scope_len: 0,
            last_budget: SAMPLE_BATCH_LIMIT,
            entries: HashMap::new(),
        }
    }

    pub(super) const fn generation(&self) -> u64 {
        self.generation
    }

    #[cfg(test)]
    pub(super) const fn stride(&self) -> u32 {
        self.pacer.stride
    }

    /// Drop cached stamps whose entry disappeared or changed `(dev, ino)` and
    /// wake the idle pacer after structural directory activity.
    pub(super) fn forget_stale(&mut self, after: &Listing) {
        self.pacer.note_activity();
        if !self.entries.is_empty() {
            self.entries.retain(|name, stamp| after.get(name) == Some(&stamp.identity));
        }
    }

    /// Advance one timer tick under the adaptive idle pacer, returning an empty
    /// batch with zero `lstat` work on skipped long-idle ticks.
    pub(super) fn plan_tick(
        &mut self,
        listing: &Listing,
        deferred: &BTreeSet<Vec<u8>>,
        watch_dir: bool,
        is_covered: impl Fn(&[u8]) -> bool,
        budget: usize,
    ) -> Vec<Probe> {
        if !self.pacer.should_probe() {
            return Vec::new();
        }
        self.plan_batch(listing, deferred, watch_dir, is_covered, budget)
    }

    /// Select a strictly bounded batch (`<= budget` entries examined) combining
    /// deferred explicit file watches and directory entries fairly.
    pub(super) fn plan_batch(
        &mut self,
        listing: &Listing,
        deferred: &BTreeSet<Vec<u8>>,
        watch_dir: bool,
        is_covered: impl Fn(&[u8]) -> bool,
        budget: usize,
    ) -> Vec<Probe> {
        self.last_scope_len = if watch_dir { listing.len() } else { deferred.len() };
        self.last_budget = budget;
        if budget == 0 || listing.is_empty() {
            if listing.is_empty() {
                self.dir_cursor.after = None;
            }
            return Vec::new();
        }
        let mut probes = Vec::with_capacity(budget.min(listing.len()));
        let deferred_cap = if watch_dir { budget / 2 } else { budget };
        let explicit_inspected =
            self.explicit_cursor.select_names(deferred, listing, deferred_cap, |name| !is_covered(name), &mut probes);
        let remaining = budget.saturating_sub(explicit_inspected);
        if watch_dir && remaining > 0 {
            if probes.is_empty() {
                self.dir_cursor.select(listing, remaining, |name| !is_covered(name), &mut probes);
            } else {
                let picked: HashSet<&[u8]> = probes.iter().map(|p| p.name.as_slice()).collect();
                let mut extra = Vec::with_capacity(remaining.min(listing.len()));
                self.dir_cursor.select(
                    listing,
                    remaining,
                    |name| !is_covered(name) && !picked.contains(name),
                    &mut extra,
                );
                probes.extend(extra);
            }
        }
        probes
    }

    /// Merge probed observations into cached stamps and emit records for changed
    /// entries still eligible under `emit_for`.
    pub(super) fn apply_observations(
        &mut self,
        wd: i32,
        observations: &[(Vec<u8>, Observation)],
        mut emit_for: impl FnMut(&[u8]) -> bool,
    ) -> Vec<Record> {
        let mut records = Vec::new();
        for (name, observation) in observations {
            match observation {
                Observation::Regular(stamp) => {
                    let mask = self.difference(name, stamp);
                    self.entries.insert(name.clone(), stamp.clone());
                    if mask != 0 && emit_for(name) {
                        records.push(Record { wd, mask, cookie: 0, name: name.clone() });
                    }
                }
                Observation::Skip => {
                    self.entries.remove(name);
                }
            }
        }
        if records.is_empty() {
            self.pacer.note_quiet_batch(self.last_scope_len, self.last_budget);
        } else {
            self.pacer.note_activity();
        }
        records
    }

    fn difference(&self, name: &[u8], new: &Stamp) -> u32 {
        let Some(old) = self.entries.get(name).filter(|old| old.identity == new.identity) else {
            // The first observation runs after registration. Catch writes in that gap.
            if new.modified >= self.since {
                return IN_MODIFY;
            }
            let since = self.since.duration_since(std::time::SystemTime::UNIX_EPOCH).unwrap_or_default();
            let seconds = i64::try_from(since.as_secs()).unwrap_or(i64::MAX);
            return if new.changed >= (seconds, since.subsec_nanos().into()) { IN_ATTRIB } else { 0 };
        };
        let mut mask = 0;
        if old.modified != new.modified || old.length != new.length {
            mask |= IN_MODIFY;
        }
        if old.attributes != new.attributes || (mask == 0 && old.changed != new.changed) {
            mask |= IN_ATTRIB;
        }
        mask
    }
}

/// Probe a bounded batch of entries off the registration lock using `lstat`.
/// Never follows symlinks and stops early when `stop` is signalled.
pub(super) fn probe_batch(path: &Path, probes: &[Probe], stop: &AtomicBool) -> Vec<(Vec<u8>, Observation)> {
    let mut results = Vec::with_capacity(probes.len());
    for probe in probes {
        if stop.load(Ordering::Acquire) {
            break;
        }
        results.push((probe.name.clone(), probe_one(path, probe)));
    }
    results
}

fn probe_one(path: &Path, probe: &Probe) -> Observation {
    let Ok(meta) = host::symlink_metadata(path.join(OsStr::from_bytes(&probe.name))) else {
        return Observation::Skip;
    };
    if !meta.file_type().is_file() || (meta.dev(), meta.ino()) != probe.identity {
        return Observation::Skip;
    }
    let Ok(modified) = meta.modified() else {
        return Observation::Skip;
    };
    Observation::Regular(Stamp {
        identity: probe.identity,
        modified,
        length: meta.len(),
        attributes: (meta.mode(), meta.uid(), meta.gid(), meta.nlink()),
        changed: (meta.ctime(), meta.ctime_nsec()),
    })
}

#[cfg(test)]
mod tests;
