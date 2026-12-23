//! Shared watcher lifecycle. Only the worker reads kernel events. Main
//! registers watches synchronously and wakes for routed deliveries.
#[cfg(target_os = "linux")]
use super::inotify::{Backend, watch_loop};
#[cfg(target_os = "macos")]
use super::kqueue::{Backend, watch_loop};
use super::table::{Delivery, Spec, Table, WatchId, push_delivery};
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::JoinHandle;

pub(super) struct Shared {
    pub(super) backend: Backend,
    pub(super) table: Table,
    deliveries: Vec<Delivery>,
    main_wake_tx: std::fs::File,
}

pub(super) struct State {
    // CELL(Plain)
    inner: Mutex<Shared>,
    has_deliveries: AtomicBool,
    has_watches: AtomicBool,
    pub(super) stop: AtomicBool,
}

impl State {
    pub(super) fn lock(&self) -> MutexGuard<'_, Shared> {
        self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// The reader can see no more events. Main hears that every watch stopped,
    /// and once it has, the next `add` starts another reader.
    fn fail(&self) {
        let mut shared = self.lock();
        if self.stop.swap(true, Ordering::AcqRel) {
            return;
        }
        let mut out = Vec::new();
        let mut rm_wds = Vec::new();
        for (wd, _, _) in shared.table.dir_probes() {
            shared.table.invalidate_dir(wd, true, &mut out, &mut rm_wds);
        }
        deliver(&mut shared, self, out, rm_wds);
    }
}

pub(super) struct Worker {
    pub(super) state: Arc<State>,
    main_wake: std::fs::File,
    ctrl_wake: std::fs::File,
    thread: Option<JoinHandle<()>>,
}

impl Shared {
    /// Let go of what no watch still needs of directory WD.
    pub(super) fn release(&mut self, wd: i32) {
        self.backend.release(wd, &self.table);
    }
}

impl Worker {
    /// Publish what SHARED still holds after main took or cancelled
    /// deliveries. True when no watch and no delivery is left to stay for.
    fn settle(&self, shared: &Shared) -> bool {
        let delivered = shared.deliveries.is_empty();
        if delivered {
            self.state.has_deliveries.store(false, Ordering::Release);
            drain_eventfd(&self.main_wake);
        }
        let watching = !shared.table.is_empty();
        self.state.has_watches.store(watching, Ordering::Release);
        delivered && !watching
    }
}

/// Native file-watch instance for `filenotify.el` and `autorevert.el`, kept
/// apart from the raw `inotify-*` descriptor on `Vm`.
pub(crate) struct FileWatch {
    next_id: WatchId,
    pub(super) worker: Option<Worker>,
}

impl Default for FileWatch {
    fn default() -> Self {
        Self { next_id: 1, worker: None }
    }
}

impl FileWatch {
    /// True when no watcher thread or OS descriptor is held (image capture).
    pub(crate) fn is_empty(&self) -> bool {
        self.worker.is_none()
    }

    /// True while at least one watch is active or a delivery waits for main.
    pub(crate) fn is_watching(&self) -> bool {
        self.worker.as_ref().is_some_and(|w| {
            w.state.has_watches.load(Ordering::Acquire) || w.state.has_deliveries.load(Ordering::Acquire)
        })
    }

    /// One atomic load: whether routed deliveries are waiting for main.
    pub(crate) fn has_deliveries(&self) -> bool {
        self.worker.as_ref().is_some_and(|w| w.state.has_deliveries.load(Ordering::Acquire))
    }

    /// Wake descriptor readable while deliveries wait for main, for keyboard waits.
    pub(crate) fn wake_fd(&self) -> Option<RawFd> {
        self.worker.as_ref().map(|w| w.main_wake.as_raw_fd())
    }

    /// Synchronously register SPEC on main, starting the watcher thread on
    /// the first watch. IDs are allocated monotonically for the VM's lifetime
    /// so stopped descriptors can never alias later watches after a restart.
    pub(crate) fn add(&mut self, spec: Spec) -> io::Result<WatchId> {
        self.ensure_worker()?;
        let id = self.next_id;
        self.next_id = self.next_id.checked_add(1).unwrap_or(1);
        let result = {
            let Some(worker) = self.worker.as_ref() else {
                return Err(io::Error::other("file-watch worker unavailable"));
            };
            let mut shared = worker.state.lock();
            if worker.state.stop.load(Ordering::Acquire) {
                return Err(io::Error::other("file-watch reader stopped"));
            }
            let Shared { backend, table, .. } = &mut *shared;
            match backend.add(table, &spec) {
                Ok((wd, mask)) => {
                    table.add(id, wd, mask, spec);
                    worker.state.has_watches.store(true, Ordering::Release);
                    Ok(id)
                }
                Err(e) => Err((e, worker.settle(&shared))),
            }
        };
        match result {
            Ok(id) => Ok(id),
            Err((e, stop)) => {
                if stop {
                    self.stop_worker();
                }
                Err(e)
            }
        }
    }

    /// Synchronously remove watch ID, cancelling any undelivered ordinary
    /// events queued for ID without reading kernel events on main. Returns an
    /// already-read pending `moved-from` for ID as `deleted` (matching GNU's
    /// `file-notify--pending-rename`), and wakes the reader thread if
    /// registration changes cleared its rename deadline.
    pub(crate) fn remove(&mut self, id: WatchId) -> Option<Delivery> {
        let worker = self.worker.as_ref()?;
        let (pending_deleted, should_stop, wake_reader) = {
            let mut shared = worker.state.lock();
            shared.deliveries.retain(|d| d.id != id);
            let (wd, pending_deleted, deadline_changed) = shared.table.remove(id);
            if let Some(wd) = wd {
                shared.release(wd);
            }
            let stop = worker.settle(&shared);
            (pending_deleted, stop, !stop && deadline_changed)
        };
        if wake_reader {
            signal_eventfd(&worker.ctrl_wake);
        }
        if should_stop {
            self.stop_worker();
        }
        pending_deleted
    }

    /// Synchronously answer whether ID is currently watched.
    pub(crate) fn valid(&self, id: WatchId) -> bool {
        self.worker.as_ref().is_some_and(|w| w.state.lock().table.valid(id))
    }

    /// Take all routed deliveries queued by the watcher thread, shutting
    /// the thread down if no watches remain.
    pub(crate) fn take_deliveries(&mut self) -> Vec<Delivery> {
        if !self.has_deliveries() {
            return Vec::new();
        }
        let Some(worker) = self.worker.as_ref() else {
            return Vec::new();
        };
        let (deliveries, should_stop) = {
            let mut shared = worker.state.lock();
            let deliveries = std::mem::take(&mut shared.deliveries);
            let stop = worker.settle(&shared);
            (deliveries, stop)
        };
        if should_stop {
            self.stop_worker();
        }
        deliveries
    }

    fn ensure_worker(&mut self) -> io::Result<()> {
        if let Some(worker) = &self.worker {
            if !worker.state.stop.load(Ordering::Acquire) || !worker.state.lock().deliveries.is_empty() {
                return Ok(());
            }
            self.stop_worker();
        }
        let main_wake = std::fs::File::from(crate::host::eventfd()?);
        // HOST(pure): in-process: a duplicate in this process's own descriptor table
        let main_wake_tx = main_wake.try_clone()?;
        let ctrl_wake = std::fs::File::from(crate::host::eventfd()?);
        // HOST(pure): in-process: a duplicate in this process's own descriptor table
        let ctrl_read = ctrl_wake.try_clone()?;
        let (backend, reader) = Backend::start(&ctrl_read)?;
        let state = Arc::new(State {
            inner: Mutex::new(Shared { backend, table: Table::default(), deliveries: Vec::new(), main_wake_tx }),
            has_deliveries: AtomicBool::new(false),
            has_watches: AtomicBool::new(false),
            stop: AtomicBool::new(false),
        });
        let thread_state = Arc::clone(&state);
        let builder = std::thread::Builder::new().name("romacs-file-watch".into()).stack_size(128 * 1024);
        // HOST(pure): starts a thread of this process, no outside resource (rule 5)
        let thread = builder.spawn(move || {
            if watch_loop(&thread_state, &reader, &ctrl_read).is_err() {
                thread_state.fail();
            }
        })?;
        self.worker = Some(Worker { state, main_wake, ctrl_wake, thread: Some(thread) });
        Ok(())
    }

    fn stop_worker(&mut self) {
        let Some(mut worker) = self.worker.take() else { return };
        worker.state.stop.store(true, Ordering::Release);
        signal_eventfd(&worker.ctrl_wake);
        // A fork must find the thread gone. Only kqueue's reads directories,
        // where no fork is made: one on a dead volume ends without main.
        if let Some(thread) = worker.thread.take()
            && crate::host::forks_possible()
        {
            let _ = thread.join();
        }
    }
}

impl Drop for FileWatch {
    fn drop(&mut self) {
        self.stop_worker();
    }
}

pub(super) fn deliver(shared: &mut Shared, state: &State, out: Vec<Delivery>, rm_wds: Vec<i32>) {
    for wd in rm_wds {
        shared.release(wd);
    }
    if !out.is_empty() {
        for delivery in out {
            let is_dir = shared.table.is_dir_watch(delivery.id);
            push_delivery(&mut shared.deliveries, delivery, is_dir);
        }
        if !state.has_deliveries.swap(true, Ordering::Release) {
            signal_eventfd(&shared.main_wake_tx);
        }
    }
    state.has_watches.store(!shared.table.is_empty(), Ordering::Release);
}

fn signal_eventfd(fd: &std::fs::File) {
    // HOST(pure): signal the private watcher wake descriptor within this process
    let _ = (&*fd).write_all(&1u64.to_ne_bytes());
}

pub(super) fn drain_eventfd(fd: &std::fs::File) {
    let _ = (&*fd).read(&mut [0u8; 8]);
}

#[cfg(test)]
pub(super) mod tests;
