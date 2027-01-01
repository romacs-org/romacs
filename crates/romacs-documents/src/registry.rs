//! The open documents: what any worker needs to open its own handle, and
//! what is computed once per document and shared.

use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};

use crate::artifact::{Artifact, Revision};
use crate::mupdf_doc::Summary;
use crate::{DocId, DocInfo, Error};

/// The path, revision and password a document was opened with: also its
/// identity, so a file rewritten in place opens afresh.
#[derive(Clone, PartialEq, Eq, Hash, Debug)]
pub(crate) struct Source {
    pub(crate) path: PathBuf,
    pub(crate) revision: Option<Revision>,
    pub(crate) password: Option<String>,
}

impl Source {
    /// Whether the file is still the edition this names.
    fn is_current(&self) -> bool {
        std::fs::metadata(&self.path).is_ok_and(|m| self.revision == Some(Revision::from(&m)))
    }

    /// Whether a source with a known revision holds other bytes by now.
    pub(crate) fn has_changed(&self) -> bool {
        self.revision.is_some() && !self.is_current()
    }
}

/// One open document.
pub(crate) struct Entry {
    pub(crate) artifact: OnceLock<Artifact>,
    pub(crate) source: Source,
    pub(crate) info: DocInfo,
    pub(crate) identity: OnceLock<String>,
    pub(crate) sizes: OnceLock<Arc<Vec<(f32, f32)>>>,
    pub(crate) labels: OnceLock<Arc<Vec<Option<String>>>>,
}

impl Entry {
    /// An id names bytes, not a path. Only a public file can change under it.
    pub(crate) fn unchanged(&self) -> Result<(), Error> {
        if self.artifact.get().is_none() && self.source.has_changed() {
            return Err(Error::Changed);
        }
        Ok(())
    }

    /// Whether a later open can find this by the public file it clones, which
    /// shares its room on disk until that file is replaced.
    fn stays_warm(&self, current: &impl Fn(&Source) -> bool) -> bool {
        self.artifact.get().is_none_or(|copy| copy.clone_of.as_ref().is_some_and(current))
    }
}

/// How a caller holds a document open: a pin until `close`, as a view
/// holds it, or a lease until released, as one question holds it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Hold {
    Pin,
    Lease,
}

/// How many documents nobody holds stay open, the least recently released
/// closed first: enough for a reader going back and forth between a few
/// books to find them warm, and no more however many it has read.
pub(crate) const IDLE_KEEP: usize = 8;

struct Slot {
    entry: Arc<Entry>,
    pinned: bool,
    leases: usize,
}

#[derive(Default)]
struct Table {
    next: u64,
    by_source: HashMap<Source, DocId>,
    slots: HashMap<DocId, Slot>,
    /// Documents open but held by nobody, least recently released first.
    idle: VecDeque<DocId>,
}

impl Table {
    /// Takes `hold` on `id`, which leaves the idle list if it was there.
    fn hold(&mut self, id: DocId, hold: Hold) -> Option<DocInfo> {
        let slot = self.slots.get_mut(&id)?;
        match hold {
            Hold::Pin => slot.pinned = true,
            Hold::Lease => slot.leases += 1,
        }
        let info = slot.entry.info.clone();
        self.idle.retain(|idle| *idle != id);
        Some(info)
    }

    /// Take `id` out. Its entry owns a file: drop it after the lock.
    #[must_use]
    fn remove(&mut self, id: DocId) -> Option<Slot> {
        let slot = self.slots.remove(&id);
        if let Some(slot) = &slot {
            let entry = &slot.entry;
            let public = entry.artifact.get().and_then(|copy| copy.clone_of.as_ref());
            for source in std::iter::once(&entry.source).chain(public) {
                if self.by_source.get(source) == Some(&id) {
                    self.by_source.remove(source);
                }
            }
        }
        self.idle.retain(|idle| *idle != id);
        slot
    }

    /// Take out the idle among `stale`, then the oldest beyond `keep`.
    #[must_use]
    fn retire(&mut self, stale: &[DocId], keep: usize) -> Vec<Slot> {
        let stale: Vec<DocId> = self.idle.iter().copied().filter(|id| stale.contains(id)).collect();
        let mut gone: Vec<Slot> = stale.into_iter().filter_map(|id| self.remove(id)).collect();
        while self.idle.len() > keep && let Some(&oldest) = self.idle.front() {
            gone.extend(self.remove(oldest));
        }
        gone
    }
}

/// The open documents, shared by the engine and its workers. The display
/// and the VM take its lock: no file is looked at or dropped under it.
#[derive(Default)]
pub(crate) struct Registry {
    table: Mutex<Table>,
}

/// Locks `mutex`, taking its state over from a thread that panicked.
pub(crate) fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Registry {
    /// `source`'s info, with `hold` taken on it, if it is open.
    pub(crate) fn find(&self, source: &Source, hold: Hold) -> Option<DocInfo> {
        let (id, entry) = {
            let table = lock(&self.table);
            let id = *table.by_source.get(source)?;
            (id, Arc::clone(&table.slots.get(&id)?.entry))
        };
        let cleared = entry.artifact.get().is_some() && !entry.source.is_current();
        let mut table = lock(&self.table);
        if cleared {
            // The cache was cleared: open the public file afresh.
            if table.by_source.get(source) == Some(&id) {
                table.by_source.remove(source);
            }
            return None;
        }
        table.hold(id, hold)
    }

    pub(crate) fn entry(&self, id: DocId) -> Result<Arc<Entry>, Error> {
        lock(&self.table)
            .slots
            .get(&id)
            .map(|slot| Arc::clone(&slot.entry))
            .ok_or(Error::NotOpen(id))
    }

    /// Makes `copy` the file of `id`, which a clone's public source now finds.
    /// False if another open cloned that edition first: an edition has one id.
    pub(crate) fn attach(&self, id: DocId, copy: Artifact) -> Result<bool, Error> {
        let mut table = lock(&self.table);
        let entry = Arc::clone(&table.slots.get(&id).ok_or(Error::NotOpen(id))?.entry);
        if let Some(public) = &copy.clone_of {
            let first = table.by_source.get(public).and_then(|id| table.slots.get(id));
            if first.is_some_and(|slot| slot.entry.artifact.get().is_some()) {
                drop(table);
                return Ok(false);
            }
            table.by_source.insert(public.clone(), id);
        }
        let attached = entry.artifact.set(copy);
        drop(table);
        attached.map(|()| true).map_err(|_| Error::MuPdf("Duplicate PDF snapshot".into()))
    }

    /// Keep a private file alive from submission through the worker's callback.
    pub(crate) fn hold_artifact(&self, id: DocId) -> Option<DocInfo> {
        let mut table = lock(&self.table);
        table.slots.get(&id)?.entry.artifact.get()?;
        table.hold(id, Hold::Lease)
    }

    pub(crate) fn is_open(&self, id: DocId) -> bool {
        lock(&self.table).slots.contains_key(&id)
    }

    /// Records `source` as open, unless an open raced this one in first,
    /// and takes `hold` on it. Returns its info, and whether this call made
    /// the entry.
    pub(crate) fn register(&self, source: Source, summary: Summary, hold: Hold) -> (DocInfo, bool) {
        let mut table = lock(&self.table);
        if let Some(id) = table.by_source.get(&source).copied()
            && let Some(info) = table.hold(id, hold)
        {
            return (info, false);
        }
        table.next += 1;
        let info = DocInfo {
            id: DocId(table.next),
            pages: summary.pages,
            title: summary.title,
            first_page: summary.first_page,
        };
        let entry = Entry {
            artifact: OnceLock::new(),
            source: source.clone(),
            info: info.clone(),
            identity: OnceLock::new(),
            sizes: OnceLock::new(),
            labels: OnceLock::new(),
        };
        let slot = Slot {
            entry: Arc::new(entry),
            pinned: hold == Hold::Pin,
            leases: usize::from(hold == Hold::Lease),
        };
        table.by_source.insert(source, info.id);
        table.slots.insert(info.id, slot);
        (info, true)
    }

    /// Ends a lease on `id`. Whether nobody holds it now: it is idle, and
    /// a worker is to `reap`.
    pub(crate) fn release(&self, id: DocId) -> bool {
        let mut table = lock(&self.table);
        let Some(slot) = table.slots.get_mut(&id) else { return false };
        slot.leases = slot.leases.saturating_sub(1);
        if slot.pinned || slot.leases > 0 {
            return false;
        }
        table.idle.push_back(id);
        true
    }

    /// Forget the idle documents no later open can find, and those beyond
    /// `keep`, and remove their files. Workers only: this waits on the disk.
    pub(crate) fn reap(&self, keep: usize) -> Vec<DocId> {
        self.reap_with(keep, Source::is_current)
    }

    fn reap_with(&self, keep: usize, current: impl Fn(&Source) -> bool) -> Vec<DocId> {
        let idle: Vec<Arc<Entry>> = {
            let table = lock(&self.table);
            table.idle.iter().filter_map(|id| table.slots.get(id)).map(|slot| Arc::clone(&slot.entry)).collect()
        };
        let stale: Vec<DocId> = idle.iter().filter(|entry| !entry.stays_warm(&current)).map(|entry| entry.info.id).collect();
        let gone = lock(&self.table).retire(&stale, keep);
        gone.iter().map(|slot| slot.entry.info.id).collect()
    }

    /// Revoke deferred opens: what is still queued finds nothing to read.
    pub(crate) fn clear(&self) {
        let all = std::mem::take(&mut *lock(&self.table));
        drop(all);
    }

    pub(crate) fn unpin(&self, id: DocId) -> bool {
        let mut table = lock(&self.table);
        let Some(slot) = table.slots.get_mut(&id) else { return false };
        slot.pinned = false;
        if slot.leases != 0 { return false; }
        table.idle.push_back(id);
        true
    }

    pub(crate) fn forget(&self, id: DocId) {
        let gone = lock(&self.table).remove(id);
        drop(gone);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn source(path: &str) -> Source {
        Source {
            path: PathBuf::from(path),
            revision: None,
            password: None,
        }
    }

    fn let_go(registry: &Registry, id: DocId, keep: usize) -> Vec<DocId> {
        if registry.release(id) { registry.reap(keep) } else { Vec::new() }
    }

    fn summary() -> Summary {
        Summary {
            pages: 3,
            title: None,
            first_page: (1.0, 1.0),
        }
    }

    #[test]
    fn the_same_source_keeps_its_id_until_forgotten() {
        let registry = Registry::default();
        let (first, made) = registry.register(source("/a.pdf"), summary(), Hold::Pin);
        assert!(made);
        let (again, made) = registry.register(source("/a.pdf"), summary(), Hold::Pin);
        assert!(!made);
        assert_eq!(first.id, again.id);
        assert_eq!(registry.find(&source("/a.pdf"), Hold::Pin), Some(first.clone()));
        registry.forget(first.id);
        assert!(!registry.is_open(first.id));
        assert_eq!(registry.find(&source("/a.pdf"), Hold::Pin), None);
        let (reopened, _) = registry.register(source("/a.pdf"), summary(), Hold::Pin);
        assert_ne!(reopened.id, first.id);
    }

    #[test]
    fn released_documents_stay_idle_up_to_keep_then_go_oldest_first() {
        let registry = Registry::default();
        let ids: Vec<DocId> = ["/a", "/b", "/c"]
            .iter()
            .map(|path| registry.register(source(path), summary(), Hold::Lease).0.id)
            .collect();
        assert!(let_go(&registry, ids[0], 2).is_empty());
        assert!(let_go(&registry, ids[1], 2).is_empty());
        assert_eq!(let_go(&registry, ids[2], 2), [ids[0]]);
        assert!(!registry.is_open(ids[0]));
        assert_eq!(registry.find(&source("/a"), Hold::Lease), None);
        // Leased again, an idle document leaves the idle list, so the next
        // release evicts the other one.
        assert_eq!(registry.find(&source("/b"), Hold::Lease).map(|i| i.id), Some(ids[1]));
        let (d, _) = registry.register(source("/d"), summary(), Hold::Lease);
        assert_eq!(let_go(&registry, d.id, 2), Vec::<DocId>::new());
        assert_eq!(let_go(&registry, ids[1], 2), [ids[2]]);
    }

    fn attach_copy(registry: &Registry, public: Option<&Source>) -> (DocId, PathBuf) {
        let path = tempfile::NamedTempFile::new().unwrap().into_temp_path();
        let file = path.to_path_buf();
        let source = crate::Engine::source(&file, None);
        let id = registry.register(source, summary(), Hold::Lease).0.id;
        let copy = Artifact { path, clone_of: public.cloned() };
        let first = registry.attach(id, copy).unwrap();
        assert_eq!(first, file.exists(), "a second clone of one edition goes");
        (id, file)
    }

    #[test]
    fn an_unread_clone_stays_warm_only_while_its_public_file_is_that_edition() {
        let book = tempfile::NamedTempFile::new().unwrap();
        let public = crate::Engine::source(book.path(), Some("password"));
        let registry = Registry::default();
        let (full, full_file) = attach_copy(&registry, None);
        assert_eq!(let_go(&registry, full, 8), [full]);
        assert!(!full_file.exists());

        let (clone, clone_file) = attach_copy(&registry, Some(&public));
        assert!(let_go(&registry, clone, 8).is_empty());
        assert_eq!(
            registry.find(&public, Hold::Lease).map(|i| i.id),
            Some(clone)
        );
        let other = Source {
            password: Some("different".into()),
            ..public.clone()
        };
        assert_eq!(registry.find(&other, Hold::Lease), None);
        // Two opens at once each cloned: the edition keeps its first id.
        let (twin, _) = attach_copy(&registry, Some(&public));
        assert_eq!(registry.find(&public, Hold::Lease).map(|i| i.id), Some(clone));
        assert!(let_go(&registry, twin, 8).is_empty());
        // Found twice above: two holds end before it is idle.
        assert!(let_go(&registry, clone, 8).is_empty());
        assert!(let_go(&registry, clone, 8).is_empty());
        assert!(clone_file.exists());
        std::fs::write(book.path(), "later edition").unwrap();
        assert_eq!(registry.hold_artifact(clone).map(|i| i.id), Some(clone));
        assert_eq!(let_go(&registry, clone, 8), [clone]);
        assert!(!clone_file.exists());
        assert_eq!(registry.find(&public, Hold::Lease), None);
    }

    #[test]
    fn slow_clone_metadata_does_not_block_another_view() {
        use std::sync::mpsc::channel;
        use std::time::Duration;
        let registry = Registry::default();
        let other = source("/other");
        let (info, _) = registry.register(other.clone(), summary(), Hold::Lease);
        let (clone, _) = attach_copy(&registry, Some(&source("/book")));
        assert!(registry.release(clone));
        let (checking, started) = channel();
        let (resume, gate) = channel();
        let (done, progress) = channel();
        std::thread::scope(|scope| {
            let shared = &registry;
            scope.spawn(move || {
                shared.reap_with(8, |_| {
                    checking.send(()).unwrap();
                    gate.recv().unwrap();
                    true
                });
            });
            started.recv_timeout(Duration::from_secs(5)).unwrap();
            scope.spawn(|| {
                assert!(registry.release(info.id));
                assert_eq!(registry.find(&other, Hold::Lease).unwrap().id, info.id);
                done.send(()).unwrap();
            });
            let result = progress.recv_timeout(Duration::from_secs(5));
            resume.send(()).unwrap();
            result.expect("release and find ran during the blocked metadata call");
        });
    }

    #[test]
    fn held_documents_are_never_evicted() {
        let registry = Registry::default();
        let (pinned, _) = registry.register(source("/pinned"), summary(), Hold::Pin);
        let (leased, _) = registry.register(source("/leased"), summary(), Hold::Lease);
        // A view opening a document a question holds pins it too.
        let (both, _) = registry.register(source("/both"), summary(), Hold::Lease);
        assert_eq!(
            registry.find(&source("/both"), Hold::Pin).map(|i| i.id),
            Some(both.id)
        );
        assert_eq!(
            registry.find(&source("/leased"), Hold::Lease).map(|i| i.id),
            Some(leased.id)
        );
        assert!(let_go(&registry, leased.id, 0).is_empty());
        assert!(let_go(&registry, both.id, 0).is_empty());
        assert!(let_go(&registry, pinned.id, 0).is_empty());
        assert!(
            registry.is_open(pinned.id) && registry.is_open(leased.id) && registry.is_open(both.id)
        );
        assert_eq!(let_go(&registry, leased.id, 0), [leased.id]);
        assert!(let_go(&registry, DocId(999), 0).is_empty());
    }
}
