//! Which sessions' files were written, by any process: one inotify queue
//! over the state root, its marks and every session directory. A watch is
//! placed before its directory is read, and the queue is drained before a
//! question is answered, so an answer holds every write made before it.
//! A queue that lost events, or a directory no watch could be placed on, is
//! an error: the caller compares every session's files instead.
use super::super::is_candidate_name;
// HOST(rustix::file, use-host, pure): flag types for the store's nonblocking change queue
use rustix::fs::inotify::{CreateFlags, ReadFlags, WatchFlags};
use rustix::io::Errno;
use std::collections::HashMap;
use std::io;
use std::mem::MaybeUninit;
use std::os::fd::OwnedFd;
use std::path::{Path, PathBuf};

/// Files are renamed into place or marked, so an append alone is no event.
fn whole() -> WatchFlags {
    WatchFlags::MOVED_TO | WatchFlags::MOVED_FROM | WatchFlags::CLOSE_WRITE | WatchFlags::DELETE | WatchFlags::ATTRIB
}

/// A session's directory: with APPENDS, its journal's growth too, which
/// dates a session whose host writes no status.
fn mask(appends: bool) -> WatchFlags {
    let whole = whole() | WatchFlags::ONLYDIR;
    if appends { whole | WatchFlags::MODIFY } else { whole }
}

/// What the watch on a directory came to.
pub(super) enum Watched {
    On(i32),
    /// Gone, or no directory.
    None,
}

pub(crate) struct Feed {
    queue: OwnedFd,
    root: PathBuf,
    root_watch: i32,
    marks_watch: Option<i32>,
    dirs: HashMap<i32, String>,
    watches: HashMap<String, i32>,
}

/// The place on the queue of an `add_watch`, from any thread.
fn add(queue: &OwnedFd, path: &Path, flags: WatchFlags) -> io::Result<Watched> {
    // HOST(rustix::file, acquisition): watch this directory before reading it
    match rustix::fs::inotify::add_watch(queue, path, flags) {
        Ok(wd) => Ok(Watched::On(wd)),
        Err(Errno::NOENT | Errno::NOTDIR) => Ok(Watched::None),
        Err(err) => Err(err.into()),
    }
}

impl Feed {
    pub(super) fn open(root: &Path) -> io::Result<Self> {
        // HOST(rustix::file, acquisition): one private nonblocking change queue for this VM's store
        let queue = rustix::fs::inotify::init(CreateFlags::CLOEXEC | CreateFlags::NONBLOCK)?;
        let Watched::On(root_watch) = add(&queue, root, whole() | WatchFlags::CREATE)? else {
            return Err(io::Error::from(io::ErrorKind::NotFound));
        };
        let marks_watch = match add(&queue, &root.join("marks"), whole() | WatchFlags::ONLYDIR)? {
            Watched::On(wd) => Some(wd),
            Watched::None => None,
        };
        Ok(Self { queue, root: root.to_owned(), root_watch, marks_watch, dirs: HashMap::new(), watches: HashMap::new() })
    }

    /// Watch session ID, from any thread: `keep` records what it answers.
    pub(super) fn place(&self, id: &str, appends: bool) -> io::Result<Watched> {
        add(&self.queue, &self.root.join(id), mask(appends))
    }

    /// Record ID's watch. False when another name leads to its directory.
    pub(super) fn keep(&mut self, id: &str, watched: &Watched) -> bool {
        let Watched::On(wd) = *watched else { return true };
        self.watches.insert(id.to_owned(), wd);
        self.dirs.insert(wd, id.to_owned()).is_none_or(|other| other == id)
    }

    /// ID's directory was made, moved or removed: its watch goes.
    pub(super) fn forget(&mut self, id: &str) {
        let Some(wd) = self.watches.remove(id) else { return };
        if self.dirs.get(&wd).is_some_and(|dir| dir == id) {
            self.dirs.remove(&wd);
            // HOST(rustix::file, escape): release a replaced or deleted session's watch
            let _ = rustix::fs::inotify::remove_watch(&self.queue, wd);
        }
    }

    /// Give NOTE each session written since the last look.
    ///
    /// # Errors
    /// The queue lost events, or the root itself went.
    pub(super) fn drain(&mut self, mut note: impl FnMut(&str)) -> io::Result<()> {
        let mut buf = [MaybeUninit::uninit(); 8192];
        let mut moved = Vec::new();
        // HOST(rustix::file, take): consume the queued directory changes
        let mut reader = rustix::fs::inotify::Reader::new(&self.queue, &mut buf);
        loop {
            let event = match reader.next() {
                Ok(event) => event,
                Err(Errno::AGAIN) => break,
                Err(err) => return Err(err.into()),
            };
            if event.events().intersects(ReadFlags::QUEUE_OVERFLOW | ReadFlags::UNMOUNT) {
                return Err(io::Error::other("lost agent directory events"));
            }
            let name = event.file_name().and_then(|name| name.to_str().ok());
            if event.wd() == self.root_watch {
                if event.events().contains(ReadFlags::IGNORED) {
                    return Err(io::Error::other("lost agent root watch"));
                }
                match name {
                    // Marks made or replaced: every one of them is new.
                    Some("marks") => return Err(io::Error::other("agent marks directory replaced")),
                    Some(id) if is_candidate_name(id) => moved.push(id.to_owned()),
                    _ => {}
                }
            } else if Some(event.wd()) == self.marks_watch {
                if let Some(id) = name.and_then(|name| name.strip_suffix(".owed")) { note(id); }
            } else if name.is_none_or(|name| super::scan::FILES.iter().any(|file| file[1..] == *name))
                && let Some(id) = self.dirs.get(&event.wd())
            {
                note(id);
            }
        }
        for id in moved {
            self.forget(&id);
            note(&id);
        }
        Ok(())
    }
}
