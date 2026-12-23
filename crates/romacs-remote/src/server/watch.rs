//! Native Linux `inotify` watcher pushing `WatchEvent`, `CacheInvalidate` and
//! `CacheUnwatched` events to the client.
use std::collections::HashMap;
use std::mem::MaybeUninit;
use std::os::fd::{AsFd, OwnedFd};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{SystemTime, UNIX_EPOCH};

use crossbeam_channel::Sender;
use romacs_remote_proto::msg::{Event, Frame, RpcError, WatchEventKind};
use rustix::fs::inotify::{self, CreateFlags, ReadFlags, Reader, WatchFlags};

use crate::lock;

/// How many directories a session watches for the client's cache.
const MAX_CACHE_DIRS: usize = 256;

/// What every watch asks for. The kernel keeps one watch per inode, whose
/// latest request replaces the others, so all of them ask for the same.
const EVENTS: WatchFlags = WatchFlags::CREATE
    .union(WatchFlags::DELETE)
    .union(WatchFlags::DELETE_SELF)
    .union(WatchFlags::MODIFY)
    .union(WatchFlags::CLOSE_WRITE)
    .union(WatchFlags::MOVED_FROM)
    .union(WatchFlags::MOVED_TO)
    .union(WatchFlags::MOVE_SELF)
    .union(WatchFlags::ATTRIB);

/// A watch the client asked for, on one path.
struct UserWatch {
    id: u64,
    path: PathBuf,
    attributes: bool,
}

/// Who listens to one kernel watch: the client's cache, under each name it
/// knows the directory by, and the client's own watches.
#[derive(Default)]
struct Listeners {
    cached: Vec<PathBuf>,
    users: Vec<UserWatch>,
}

#[derive(Default)]
struct Watches {
    last_id: u64,
    by_wd: HashMap<i32, Listeners>,
    /// The kernel watch each directory in some `Listeners::cached` has.
    cached: HashMap<PathBuf, i32>,
}

impl Watches {
    /// Stop listening to WD for the cache. Return the directories it was for.
    fn uncache(&mut self, wd: i32) -> Vec<PathBuf> {
        let dirs = self.by_wd.get_mut(&wd).map(|on| std::mem::take(&mut on.cached)).unwrap_or_default();
        for dir in &dirs {
            self.cached.remove(dir);
        }
        dirs
    }
}

pub struct Watcher {
    fd: Arc<OwnedFd>,
    stop: Arc<AtomicBool>,
    watches: Arc<Mutex<Watches>>,
    tx: Sender<Frame>,
}

impl Watcher {
    pub fn start(tx: Sender<Frame>) -> Result<Self, RpcError> {
        let fd = inotify::init(CreateFlags::CLOEXEC | CreateFlags::NONBLOCK)
            .map_err(|e| RpcError::from_io(&std::io::Error::from(e)))?;
        // A client that reconnects still holds the ids of the session before,
        // so each session counts from the time it starts.
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_micros();
        let watches = Watches { last_id: u64::try_from(now).unwrap_or(0), ..Watches::default() };
        let watches = Arc::new(Mutex::new(watches));
        let watcher = Self { fd: Arc::new(fd), stop: Arc::default(), watches, tx: tx.clone() };
        let (fd, stop, watches) = (Arc::clone(&watcher.fd), Arc::clone(&watcher.stop), Arc::clone(&watcher.watches));
        thread::Builder::new()
            .name("romacs-remote-watch".into())
            .spawn(move || watch_loop(&fd, &stop, &watches, &tx))
            .map_err(|e| RpcError::from_io(&e))?;
        Ok(watcher)
    }

    pub fn add_watch(&self, path: &Path, attributes: bool) -> Result<u64, RpcError> {
        // Under the lock, so that the loop finds the listener of any event.
        let mut watches = lock(&self.watches);
        let wd = inotify::add_watch(self.fd.as_fd(), path, EVENTS)
            .map_err(|e| RpcError::from_io(&std::io::Error::from(e)))?;
        watches.last_id += 1;
        let id = watches.last_id;
        watches.by_wd.entry(wd).or_default().users.push(UserWatch { id, path: path.to_path_buf(), attributes });
        Ok(id)
    }

    /// Watch DIR for the client's cache, and say whether a push now follows
    /// any change to what it holds. Asking the kernel each time is what
    /// tells a directory from another that took its name.
    pub fn watch_dir_for_cache(&self, dir: &Path) -> bool {
        let mut watches = lock(&self.watches);
        let known = watches.cached.get(dir).copied();
        if known.is_none() && watches.cached.len() >= MAX_CACHE_DIRS {
            return false;
        }
        let Ok(wd) = inotify::add_watch(self.fd.as_fd(), dir, EVENTS | WatchFlags::ONLYDIR) else {
            return false;
        };
        if known == Some(wd) {
            return true;
        }
        if let Some(old) = known {
            // Another directory has the name, though the old one never moved:
            // one above it did. What the client keeps is about the old one.
            let mut pushes = Pushes::default();
            pushes.uncache(&self.fd, &mut watches, old);
            pushes.send(&self.tx);
        }
        watches.cached.insert(dir.to_path_buf(), wd);
        watches.by_wd.entry(wd).or_default().cached.push(dir.to_path_buf());
        true
    }

    /// Whether DIR itself is watched for the cache already.
    pub fn watches_dir(&self, dir: &Path) -> bool {
        let known = lock(&self.watches).cached.contains_key(dir);
        known && self.watch_dir_for_cache(dir)
    }

    pub fn remove_watch(&self, watch_id: u64) {
        let mut watches = lock(&self.watches);
        let found = watches.by_wd.iter_mut().find_map(|(&wd, on)| {
            let at = on.users.iter().position(|user| user.id == watch_id)?;
            on.users.swap_remove(at);
            Some(wd)
        });
        if let Some(wd) = found {
            release(&self.fd, &mut watches, wd);
        }
    }
}

impl Drop for Watcher {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
    }
}

/// End kernel watch WD once nobody listens to it.
fn release(fd: &OwnedFd, watches: &mut Watches, wd: i32) {
    if watches.by_wd.get(&wd).is_some_and(|on| on.cached.is_empty() && on.users.is_empty()) {
        watches.by_wd.remove(&wd);
        let _ = inotify::remove_watch(fd.as_fd(), wd);
    }
}

fn watch_loop(fd: &OwnedFd, stop: &AtomicBool, watches: &Mutex<Watches>, tx: &Sender<Frame>) {
    let mut raw = [const { MaybeUninit::<u8>::uninit() }; 4096];
    while !stop.load(Ordering::Relaxed) {
        let mut pfds = [rustix::event::PollFd::new(fd, rustix::event::PollFlags::IN)];
        let timeout = rustix::event::Timespec { tv_sec: 0, tv_nsec: 100_000_000 };
        match rustix::event::poll(&mut pfds, Some(&timeout)) {
            Ok(0) | Err(rustix::io::Errno::INTR) => continue,
            Ok(_) => {}
            Err(_) => break,
        }
        let mut reader = Reader::new(fd.as_fd(), &mut raw);
        let mut pushes = Pushes::default();
        let mut watches = lock(watches);
        while let Ok(ev) = reader.next() {
            let name = ev.file_name().map(|c| c.to_string_lossy().into_owned());
            pushes.take(fd, &mut watches, ev.wd(), ev.events(), name.as_deref());
        }
        drop(watches);
        if !pushes.send(tx) {
            break;
        }
    }
}

fn map_kind(flags: ReadFlags) -> Option<WatchEventKind> {
    if flags.contains(ReadFlags::CREATE) || flags.contains(ReadFlags::MOVED_TO) {
        Some(WatchEventKind::Created)
    } else if flags.contains(ReadFlags::DELETE) || flags.contains(ReadFlags::DELETE_SELF) || flags.contains(ReadFlags::MOVED_FROM) {
        Some(WatchEventKind::Deleted)
    } else if flags.contains(ReadFlags::MODIFY) || flags.contains(ReadFlags::CLOSE_WRITE) {
        Some(WatchEventKind::Changed)
    } else if flags.contains(ReadFlags::ATTRIB) {
        Some(WatchEventKind::AttributeChanged)
    } else if flags.contains(ReadFlags::IGNORED) {
        Some(WatchEventKind::Stopped)
    } else {
        None
    }
}

fn text(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

/// What one batch of kernel events tells the client.
#[derive(Default)]
struct Pushes {
    events: Vec<Event>,
    changed: Vec<String>,
    unwatched: Vec<String>,
}

impl Pushes {
    fn take(&mut self, fd: &OwnedFd, watches: &mut Watches, wd: i32, flags: ReadFlags, name: Option<&str>) {
        if flags.contains(ReadFlags::QUEUE_OVERFLOW) {
            // Some change went untold, so nothing cached is sure any more.
            for wd in watches.by_wd.keys().copied().collect::<Vec<_>>() {
                self.uncache(fd, watches, wd);
            }
            return;
        }
        let Some(on) = watches.by_wd.get(&wd) else { return };
        if let Some(kind) = map_kind(flags) {
            let named = |path: &Path| match name {
                Some(name) if !name.is_empty() => text(&path.join(name)),
                _ => text(path),
            };
            for dir in &on.cached {
                self.changed.extend([text(dir), named(dir)]);
            }
            for user in on.users.iter().filter(|user| user.attributes || kind != WatchEventKind::AttributeChanged) {
                self.events.push(Event::WatchEvent { watch_id: user.id, path: named(&user.path), kind, renamed_to: None });
            }
        }
        // Its name now means another directory or none.
        if flags.intersects(ReadFlags::MOVE_SELF | ReadFlags::DELETE_SELF | ReadFlags::IGNORED) {
            self.uncache(fd, watches, wd);
        }
        if flags.contains(ReadFlags::IGNORED) {
            watches.by_wd.remove(&wd);
        }
    }

    fn uncache(&mut self, fd: &OwnedFd, watches: &mut Watches, wd: i32) {
        self.unwatched.extend(watches.uncache(wd).iter().map(|dir| text(dir)));
        release(fd, watches, wd);
    }

    /// False once the session is gone.
    fn send(self, tx: &Sender<Frame>) -> bool {
        let changed = (!self.changed.is_empty()).then_some(Event::CacheInvalidate { paths: self.changed });
        let unwatched = (!self.unwatched.is_empty()).then_some(Event::CacheUnwatched { dirs: self.unwatched });
        self.events.into_iter().chain(changed).chain(unwatched).all(|event| tx.send(Frame::Event(event)).is_ok())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_lost_event_takes_back_every_promise() {
        let (tx, rx) = crossbeam_channel::unbounded();
        let watcher = Watcher::start(tx).unwrap();
        let (one, two) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        for dir in [&one, &two] {
            assert!(watcher.watch_dir_for_cache(dir.path()));
        }
        let id = watcher.add_watch(two.path(), false).unwrap();
        let mut pushes = Pushes::default();
        pushes.take(&watcher.fd, &mut lock(&watcher.watches), -1, ReadFlags::QUEUE_OVERFLOW, None);
        pushes.unwatched.sort();
        let mut dirs = [text(one.path()), text(two.path())];
        dirs.sort();
        assert_eq!(pushes.unwatched, dirs);
        let watches = lock(&watcher.watches);
        assert!(watches.cached.is_empty());
        let kept: Vec<u64> = watches.by_wd.values().flat_map(|on| &on.users).map(|user| user.id).collect();
        assert_eq!(kept, [id], "the client's own watch lives on");
        assert!(rx.is_empty());
    }
}
