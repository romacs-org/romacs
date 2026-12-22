//! Linux source for the native file watcher.
use super::table::{Delivery, IN_Q_OVERFLOW, Spec, Table};
use super::worker::{Shared, State, deliver, drain_eventfd};
use crate::prim::inotify_records as records;
use std::ffi::CString;
use std::io;
use std::os::fd::{AsFd, AsRawFd, OwnedFd, RawFd};
use std::sync::atomic::Ordering;

pub(super) struct Backend(OwnedFd);

impl Backend {
    pub(super) fn start(_: &std::fs::File) -> io::Result<(Self, RawFd)> {
        let fd = crate::host::inotify_init()?;
        let raw = fd.as_raw_fd();
        Ok((Self(fd), raw))
    }

    pub(super) fn add(&self, table: &Table, spec: &Spec) -> io::Result<(i32, u32)> {
        let dir = spec.target.dir();
        if let Some(mask) = table.needed_kernel_mask(dir, spec.change, spec.attributes) {
            let path =
                CString::new(dir).map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "file name contains NUL"))?;
            Ok((crate::host::inotify_add_watch(self.0.as_fd(), &path, mask)?, mask))
        } else {
            let wd = table.wd_for_dir(dir).ok_or_else(|| io::Error::other("missing cached watch descriptor"))?;
            Ok((wd, 0))
        }
    }

    /// The kernel holds one watch for all of WD's, so it stays until the last leaves.
    pub(super) fn release(&self, wd: i32, table: &Table) {
        if !table.has_dir(wd) {
            let _ = crate::host::inotify_rm_watch(self.0.as_fd(), wd);
        }
    }
}

pub(super) fn watch_loop(state: &State, inotify_raw: &impl AsRawFd, ctrl_read: &std::fs::File) -> io::Result<()> {
    let fds = [(inotify_raw.as_raw_fd(), libc::POLLIN), (ctrl_read.as_raw_fd(), libc::POLLIN)];
    loop {
        if state.stop.load(Ordering::Acquire) {
            return Ok(());
        }
        let timeout = {
            let shared = state.lock();
            shared.table.deadline().map(|d| d.saturating_duration_since(crate::host::monotonic()))
        };
        let revents = crate::subprocess::poll(&fds, timeout)?;
        if state.stop.load(Ordering::Acquire) {
            return Ok(());
        }
        if revents[1] != 0 {
            drain_eventfd(ctrl_read);
        }
        let mut shared = state.lock();
        drain_locked(&mut shared, state, revents[0] != 0)?;
    }
}

/// What READ took from the queue. An interrupted one took nothing, and the
/// next poll finds the records still there.
fn taken(read: io::Result<Vec<u8>>) -> io::Result<Vec<u8>> {
    match read {
        Err(error) if error.kind() == io::ErrorKind::Interrupted => Ok(Vec::new()),
        read => read,
    }
}

fn drain_locked(shared: &mut Shared, state: &State, readable: bool) -> io::Result<()> {
    let bytes = if readable { taken(crate::host::inotify_read(shared.backend.0.as_fd()))? } else { Vec::new() };
    let recs = records(&bytes);
    let now = crate::host::monotonic();
    let mut out = Vec::new();
    let mut rm_wds = Vec::new();
    shared.table.route(&recs, now, &mut out, &mut rm_wds);
    if recs.iter().any(|r| r.mask & IN_Q_OVERFLOW != 0) {
        revalidate_dirs(shared, &mut out, &mut rm_wds);
    }
    deliver(shared, state, out, rm_wds);
    Ok(())
}

/// After `IN_Q_OVERFLOW` (which may have dropped `IN_IGNORED` or
/// `IN_MOVE_SELF`), probe every watched directory to confirm its kernel WD
/// still refers to the same directory inode at its registered path.
fn revalidate_dirs(shared: &mut Shared, out: &mut Vec<Delivery>, rm_wds: &mut Vec<i32>) {
    for (wd, dir_bytes, mask) in shared.table.dir_probes() {
        let Ok(dir_cstr) = CString::new(dir_bytes) else {
            shared.table.invalidate_dir(wd, true, out, rm_wds);
            continue;
        };
        match crate::host::inotify_add_watch(shared.backend.0.as_fd(), &dir_cstr, mask) {
            Ok(got) if got == wd => {}
            Ok(got) => {
                // A watch the probe made. One another path holds stays.
                shared.release(got);
                shared.table.invalidate_dir(wd, true, out, rm_wds);
            }
            Err(_) => {
                shared.table.invalidate_dir(wd, true, out, rm_wds);
            }
        }
    }
}

// Linux's: the watcher is inotify's.
#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;
    use crate::file_watch::FileWatch;
    use crate::file_watch::table::{Action, Client, Target};
    use crate::file_watch::worker::tests::{expect_event, subscribe};
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::symlink;

    #[test]
    fn overflow_revalidation_invalidates_replaced_directory() {
        let base = std::env::temp_dir().join(format!("romacs-fw-ovf-{}", std::process::id()));
        let watched = base.join("d");
        let moved = base.join("d-moved");
        let _ = std::fs::remove_dir_all(&base);
        std::fs::create_dir_all(&watched).unwrap();
        let dir_bytes = watched.as_os_str().as_bytes().to_vec();

        let mut fw = FileWatch::default();
        let id = fw
            .add(Spec { target: Target::Directory(dir_bytes), change: true, attributes: false, client: Client::Buffer })
            .unwrap();
        // Hold the shared lock while replacing the directory so the reader
        // thread does not consume IN_MOVE_SELF first, simulating a lost
        // IN_MOVE_SELF / IN_IGNORED during IN_Q_OVERFLOW.
        let mut out = Vec::new();
        let mut rm_wds = Vec::new();
        {
            let worker = fw.worker.as_ref().unwrap();
            let mut shared = worker.state.lock();
            std::fs::rename(&watched, &moved).unwrap();
            std::fs::create_dir_all(&watched).unwrap();
            revalidate_dirs(&mut shared, &mut out, &mut rm_wds);
            for wd in &rm_wds {
                let _ = crate::host::inotify_rm_watch(shared.backend.0.as_fd(), *wd);
            }
        }
        assert!(!fw.valid(id), "replaced directory watch must be invalidated");
        assert!(out.iter().any(|d| d.id == id && d.action == Action::Stopped));
        let _ = std::fs::remove_dir_all(&base);
    }

    /// Two paths can reach one directory, and the kernel gives it one watch.
    #[test]
    fn overflow_revalidation_keeps_a_directory_another_path_now_reaches() {
        let tmp = tempfile::tempdir().unwrap();
        let (kept, link) = (tmp.path().join("x/d"), tmp.path().join("link"));
        std::fs::create_dir_all(&kept).unwrap();
        std::fs::create_dir_all(tmp.path().join("y/d")).unwrap();
        symlink(tmp.path().join("y"), &link).unwrap();
        let mut watch = FileWatch::default();
        let keep = subscribe(&mut watch, &kept, None);
        let moved = subscribe(&mut watch, &link.join("d"), None);
        std::fs::remove_file(&link).unwrap();
        symlink(tmp.path().join("x"), &link).unwrap();
        {
            let state = &watch.worker.as_ref().unwrap().state;
            let mut shared = state.lock();
            let (mut out, mut rm_wds) = (Vec::new(), Vec::new());
            revalidate_dirs(&mut shared, &mut out, &mut rm_wds);
            deliver(&mut shared, state, out, rm_wds);
        }
        assert!(!watch.valid(moved));
        let file = kept.join("f");
        std::fs::write(&file, "x").unwrap();
        expect_event(&mut watch, keep, Action::Created, &file);
    }

    #[test]
    fn only_an_interrupted_read_is_tried_again() {
        let read = |errno| taken(Err(io::Error::from_raw_os_error(errno)));
        assert_eq!(read(libc::EINTR).unwrap(), Vec::<u8>::new());
        assert_eq!(read(libc::EINVAL).unwrap_err().raw_os_error(), Some(libc::EINVAL));
    }

    #[test]
    fn a_queue_that_cannot_be_read_stops_its_watches_and_the_next_add_works() {
        let tmp = tempfile::tempdir().unwrap();
        let mut watch = FileWatch::default();
        let id = subscribe(&mut watch, tmp.path(), None);
        // The reader still polls the real queue, and reads what cannot be one.
        let _queue = {
            let mut shared = watch.worker.as_ref().unwrap().state.lock();
            let null = std::fs::File::open("/dev/null").unwrap();
            std::mem::replace(&mut shared.backend, Backend(null.into()))
        };
        std::fs::write(tmp.path().join("f"), "x").unwrap();
        expect_event(&mut watch, id, Action::Stopped, tmp.path());
        assert!(watch.is_empty());
        let again = subscribe(&mut watch, tmp.path(), None);
        let file = tmp.path().join("g");
        std::fs::write(&file, "x").unwrap();
        expect_event(&mut watch, again, Action::Created, &file);
    }
}
