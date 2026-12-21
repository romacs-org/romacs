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
}

pub(super) struct Worker {
    pub(super) state: Arc<State>,
    main_wake: std::fs::File,
    ctrl_wake: std::fs::File,
    thread: Option<JoinHandle<()>>,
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
                Err(e) => Err((e, table.is_empty() && shared.deliveries.is_empty())),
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
            #[cfg(target_os = "macos")]
            let previous = shared.table.directory_of(id);
            let (rm_wd, pending_deleted, deadline_changed) = shared.table.remove(id);
            if let Some(wd) = rm_wd {
                shared.backend.remove(wd);
            }
            #[cfg(target_os = "macos")]
            if let Some(wd) = previous {
                let Shared { backend, table, .. } = &mut *shared;
                backend.prune(wd, table);
            }
            if shared.deliveries.is_empty() {
                worker.state.has_deliveries.store(false, Ordering::Release);
                drain_eventfd(&worker.main_wake);
            }
            let empty_table = shared.table.is_empty();
            worker.state.has_watches.store(!empty_table, Ordering::Release);
            let stop = empty_table && shared.deliveries.is_empty();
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
            worker.state.has_deliveries.store(false, Ordering::Release);
            drain_eventfd(&worker.main_wake);
            let empty_table = shared.table.is_empty();
            worker.state.has_watches.store(!empty_table, Ordering::Release);
            (deliveries, empty_table)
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
        let thread = builder.spawn(move || watch_loop(&thread_state, &reader, &ctrl_read))?;
        self.worker = Some(Worker { state, main_wake, ctrl_wake, thread: Some(thread) });
        Ok(())
    }

    fn stop_worker(&mut self) {
        let Some(mut worker) = self.worker.take() else { return };
        worker.state.stop.store(true, Ordering::Release);
        signal_eventfd(&worker.ctrl_wake);
        if let Some(thread) = worker.thread.take() {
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
        shared.backend.remove(wd);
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
mod tests {
    use super::*;
    use crate::file_watch::table::{Client, Target};
    use std::os::unix::ffi::OsStrExt;

    #[test]
    fn stopped_reader_without_deliveries_restarts_on_add() {
        let dir = tempfile::tempdir().unwrap();
        let mut watch = FileWatch::default();
        watch.ensure_worker().unwrap();
        let previous = Arc::clone(&watch.worker.as_ref().unwrap().state);
        previous.stop.store(true, Ordering::Release);
        let id = watch
            .add(Spec {
                target: Target::Directory(dir.path().as_os_str().as_bytes().to_vec()),
                change: true,
                attributes: false,
                client: Client::Callback,
            })
            .unwrap();
        assert!(watch.valid(id));
        assert!(!Arc::ptr_eq(&previous, &watch.worker.as_ref().unwrap().state));
        watch.remove(id);
        assert!(watch.is_empty());
    }

    #[test]
    fn watch_ids_never_recycle_across_worker_restarts() {
        let dir = std::env::temp_dir().join(format!("romacs-fw-id-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let dir_bytes = dir.as_os_str().as_bytes().to_vec();
        let spec = || Spec {
            target: Target::Directory(dir_bytes.clone()),
            change: true,
            attributes: false,
            client: Client::Callback,
        };
        let mut fw = FileWatch::default();
        let id1 = fw.add(spec()).unwrap();
        fw.remove(id1);
        assert!(fw.is_empty(), "worker stops when last watch leaves");

        let id2 = fw.add(spec()).unwrap();
        assert!(id2 > id1, "replacement watch must get a fresh VM-lifetime ID");
        // Removing the stale stopped ID must not touch the new watch.
        fw.remove(id1);
        assert!(fw.valid(id2));
        fw.remove(id2);
        let _ = std::fs::remove_dir(&dir);
    }
}
