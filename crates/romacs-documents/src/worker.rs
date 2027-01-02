//! The worker threads: each takes jobs off the shared queue and keeps its
//! own `MuPDF` handle per open document, opened when it first needs one.

use std::collections::HashMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};

use mupdf::Document;

use crate::queue::{Lane, Queue};
use crate::registry::{IDLE_KEEP, Registry, lock};
use crate::{DocId, Error};

/// What a job does, given the handles of the worker that runs it.
pub(crate) type Work = Box<dyn FnOnce(&mut Handles) + Send>;

pub(crate) struct Job {
    pub(crate) cancelled: Arc<AtomicBool>,
    pub(crate) work: Work,
}

#[derive(Default)]
pub(crate) struct State {
    pub(crate) queue: Queue<Job>,
    pub(crate) stopping: bool,
    /// A document lost its last holder since a worker last reaped.
    released: bool,
    /// How many documents were closed: a worker that saw them all has no
    /// handle to drop.
    closed: u64,
}

/// What the engine and its workers share.
#[derive(Default)]
pub(crate) struct Shared {
    pub(crate) state: Mutex<State>,
    pub(crate) wake: Condvar,
    pub(crate) registry: Arc<Registry>,
}

impl Shared {
    pub(crate) fn push(&self, lane: Lane, doc: Option<DocId>, job: Job) {
        lock(&self.state).queue.push(lane, doc, job);
        self.wake.notify_one();
    }

    /// Drops `doc`'s pending jobs, and wakes idle workers to drop its handles.
    pub(crate) fn drop_doc(&self, doc: DocId) {
        let dropped = {
            let mut state = lock(&self.state);
            state.closed += 1;
            state.queue.remove_doc(doc)
        };
        drop(dropped);
        self.wake.notify_all();
    }

    pub(crate) fn reap_soon(&self) {
        lock(&self.state).released = true;
        self.wake.notify_one();
    }

    fn reap(&self) {
        for gone in self.registry.reap(IDLE_KEEP) {
            self.drop_doc(gone);
        }
    }

    pub(crate) fn stop(&self) {
        lock(&self.state).stopping = true;
        self.wake.notify_all();
    }
}

/// One worker's open documents.
pub(crate) struct Handles {
    registry: Arc<Registry>,
    docs: HashMap<DocId, Document>,
    /// `State::closed` when closed documents were last dropped.
    seen_closed: u64,
}

impl Handles {
    /// This worker's handle on `id`, opened now if it has none.
    pub(crate) fn document(&mut self, id: DocId) -> Result<&Document, Error> {
        if !self.docs.contains_key(&id) {
            let entry = self.registry.entry(id)?;
            self.docs.insert(id, entry.open(crate::mupdf_doc::open)?);
        }
        self.docs.get(&id).ok_or(Error::NotOpen(id))
    }

    /// Runs `f`, turning a panic into an error and dropping `id`'s handle,
    /// which the panic may have left half-changed.
    pub(crate) fn guarded<T>(
        &mut self,
        id: DocId,
        f: impl FnOnce(&mut Handles) -> Result<T, Error>,
    ) -> Result<T, Error> {
        let entry = self.registry.entry(id)?;
        entry.unchanged()?;
        let answer = catch_unwind(AssertUnwindSafe(|| f(self))).unwrap_or_else(|panic| {
            self.docs.remove(&id);
            Err(Error::Panicked(panic_message(panic.as_ref())))
        });
        // Unchanged after the read means every byte of it was this edition's.
        entry.unchanged()?;
        answer
    }

    /// Drops the documents closed since the last time, if any of `closed` were.
    fn prune(&mut self, closed: u64) {
        if self.seen_closed == closed {
            return;
        }
        self.seen_closed = closed;
        let registry = &self.registry;
        self.docs.retain(|id, _| registry.is_open(*id));
    }
}

fn panic_message(panic: &(dyn std::any::Any + Send)) -> String {
    panic
        .downcast_ref::<&str>()
        .map(|message| (*message).to_owned())
        .or_else(|| panic.downcast_ref::<String>().cloned())
        .unwrap_or_else(|| "a panic with no message".to_owned())
}

/// A worker's life: run jobs until the engine stops.
pub(crate) fn run(shared: &Shared) {
    let mut handles = Handles {
        registry: Arc::clone(&shared.registry),
        docs: HashMap::new(),
        seen_closed: 0,
    };
    while let Some(job) = next_job(shared, &mut handles) {
        if !job.cancelled.load(Ordering::Acquire) {
            // A panicking callback must not take the worker with it.
            let _ = catch_unwind(AssertUnwindSafe(|| (job.work)(&mut handles)));
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
enum Next<T> {
    Wait,
    Run(T),
    Prune(u64, Option<T>),
}

fn next<T>(job: Option<T>, closed: u64, seen_closed: u64) -> Next<T> {
    if closed == seen_closed {
        job.map_or(Next::Wait, Next::Run)
    } else {
        Next::Prune(closed, job)
    }
}

/// Drop closed handles outside the queue lock, even under sustained load.
fn next_job(shared: &Shared, handles: &mut Handles) -> Option<Job> {
    let mut state = lock(&shared.state);
    loop {
        if state.stopping {
            return None;
        }
        if std::mem::take(&mut state.released) {
            drop(state);
            shared.reap();
            state = lock(&shared.state);
            continue;
        }
        match next(state.queue.pop(), state.closed, handles.seen_closed) {
            Next::Run(job) => return Some(job),
            Next::Prune(closed, job) => {
                drop(state);
                handles.prune(closed);
                if job.is_some() {
                    return job;
                }
                state = lock(&shared.state);
            }
            Next::Wait => {
                state = shared.wake.wait(state).unwrap_or_else(std::sync::PoisonError::into_inner);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use crate::mupdf_doc;
    use super::*;
    use crate::registry::Source;

    const PAGE: &str = "%PDF-1.4\n1 0 obj <</Type/Catalog/Pages 2 0 R>> endobj\n\
        2 0 obj <</Type/Pages/Kids[3 0 R]/Count 1>> endobj\n\
        3 0 obj <</Type/Page/Parent 2 0 R/MediaBox[0 0 9 9]>> endobj\n\
        trailer <</Root 1 0 R>>\n";

    #[test]
    fn replacement_during_a_worker_open_keeps_the_held_pdf() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("book.pdf");
        std::fs::write(&path, PAGE).unwrap();
        let engine = crate::Engine::with_cache(1, Some(path.clone()));
        let view = engine.view(&path, None).unwrap();
        let entry = engine.entry(view.id()).unwrap();
        let result = entry.open(|source| {
            let doc = mupdf_doc::open(source)?;
            let next = dir.path().join("next.pdf");
            std::fs::write(&next, "replacement").unwrap();
            std::fs::rename(next, &path).unwrap();
            Ok(doc)
        });
        // On macOS the descriptor resolves to a name that no longer holds.
        assert!(result.is_ok() || (cfg!(target_os = "macos") && matches!(result, Err(Error::Changed))));
    }

    #[test]
    fn queued_work_does_not_delay_closed_handles() {
        assert_eq!(next(Some("query"), 4, 3), Next::Prune(4, Some("query")));
        assert_eq!(next(Some("query"), 4, 4), Next::Run("query"));
        assert_eq!(next(None::<()>, 4, 3), Next::Prune(4, None));
        assert_eq!(next(None::<()>, 4, 4), Next::Wait);

        let shared = Shared::default();
        let mut handles = Handles {
            registry: Arc::clone(&shared.registry),
            docs: HashMap::new(),
            seen_closed: 0,
        };
        let job = Job { cancelled: Arc::new(AtomicBool::new(false)), work: Box::new(|_| {}) };
        shared.push(Lane::Query, Some(DocId(2)), job);
        shared.drop_doc(DocId(1));
        assert!(next_job(&shared, &mut handles).is_some());
        assert_eq!(handles.seen_closed, 1);
    }

    #[test]
    fn an_idle_worker_looks_at_its_documents_only_after_a_close() {
        let path = std::env::temp_dir().join(format!("romacs-documents-{}-worker.pdf", std::process::id()));
        std::fs::write(&path, PAGE).expect("write");
        let source = Source { path: path.clone(), revision: None, password: None };
        let shared = Shared::default();
        let summary = mupdf_doc::summary(&mupdf_doc::open(&source).expect("open")).expect("summary");
        let id = shared.registry.register(source, summary).0.id;
        let mut handles = Handles {
            registry: Arc::clone(&shared.registry),
            docs: HashMap::new(),
            seen_closed: 0,
        };
        handles.document(id).expect("handle");
        std::fs::remove_file(&path).expect("remove");

        // Forgotten, but no close said so yet: a look would find it gone.
        shared.registry.forget(id);
        handles.prune(lock(&shared.state).closed);
        assert_eq!(handles.docs.len(), 1);
        shared.drop_doc(id);
        handles.prune(lock(&shared.state).closed);
        assert!(handles.docs.is_empty());
    }
}
