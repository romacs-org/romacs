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

    pub(super) fn remove(&self, wd: i32) {
        let _ = crate::host::inotify_rm_watch(self.0.as_fd(), wd);
    }
}

pub(super) fn watch_loop(state: &State, inotify_raw: &impl AsRawFd, ctrl_read: &std::fs::File) {
    let fds = [(inotify_raw.as_raw_fd(), libc::POLLIN), (ctrl_read.as_raw_fd(), libc::POLLIN)];
    loop {
        if state.stop.load(Ordering::Acquire) {
            return;
        }
        let timeout = {
            let shared = state.lock();
            shared.table.deadline().map(|d| d.saturating_duration_since(crate::host::monotonic()))
        };
        let Ok(revents) = crate::subprocess::poll(&fds, timeout) else {
            return;
        };
        if state.stop.load(Ordering::Acquire) {
            return;
        }
        if revents[1] != 0 {
            drain_eventfd(ctrl_read);
        }
        let mut shared = state.lock();
        drain_locked(&mut shared, state, revents[0] != 0);
    }
}

fn drain_locked(shared: &mut Shared, state: &State, readable: bool) {
    let now = crate::host::monotonic();
    let mut out = Vec::new();
    let mut rm_wds = Vec::new();
    let mut saw_overflow = false;
    if readable && let Ok(bytes) = crate::host::inotify_read(shared.backend.0.as_fd()) {
        if bytes.is_empty() {
            shared.table.expire(now, &mut out, &mut rm_wds);
        } else {
            let recs = records(&bytes);
            saw_overflow = recs.iter().any(|r| r.mask & IN_Q_OVERFLOW != 0);
            shared.table.route(&recs, now, &mut out, &mut rm_wds);
        }
    } else {
        shared.table.expire(now, &mut out, &mut rm_wds);
    }
    if saw_overflow {
        revalidate_dirs(shared, &mut out, &mut rm_wds);
    }
    deliver(shared, state, out, rm_wds);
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
                let _ = crate::host::inotify_rm_watch(shared.backend.0.as_fd(), got);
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
    use std::os::unix::ffi::OsStrExt;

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
}
