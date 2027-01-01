//! How a daemon gives way to the one of a newer editor: it takes no more
//! requests, answers those it has and only then lets go of the index.

use super::{ServerHandle, WriteCmd, hang_up};
use crate::model::MailError;
use crossbeam_channel::{Receiver, Sender, unbounded};
use serde_json::Value;
use std::fs::{File, TryLockError};
use std::net::Shutdown;
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::sync::atomic::Ordering;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

/// How long a client that reads no answers is waited for: longer than a send
/// takes with every step just within its timeout, as its answer must arrive.
const UNREAD_GRACE: Duration = Duration::from_mins(10);

/// How often a wait that nothing wakes looks again.
const POLL: Duration = Duration::from_millis(20);

/// What the daemon compares and tells when a client may want another one.
pub(super) struct Retirement {
    program: Option<(u64, u64)>,
    begin: Sender<()>,
    asked: Receiver<()>,
}

impl Retirement {
    pub(super) fn new() -> Self {
        let (begin, asked) = unbounded();
        // Now: once an install replaced the file, it has no path any more.
        let program = std::env::current_exe().ok().and_then(|path| file_id(&path));
        Self { program, begin, asked }
    }

    /// Whether `client`'s `params` ask for another daemon, which then begins.
    pub(super) fn asks(&self, params: &Value) -> bool {
        let theirs = params["program"].as_str().and_then(|path| file_id(Path::new(path)));
        let other = theirs.is_some() && self.program.is_some() && theirs != self.program;
        let retire = other || params["retire"] == true;
        if retire {
            let _ = self.begin.send(());
        }
        retire
    }
}

fn file_id(path: &Path) -> Option<(u64, u64)> {
    std::fs::metadata(path).ok().map(|meta| (meta.dev(), meta.ino()))
}

fn index_lock(index: &Path) -> Result<File, MailError> {
    if let Some(parent) = index.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let mut name = index.as_os_str().to_owned();
    name.push(".lock");
    Ok(File::options().create(true).truncate(false).write(true).open(name)?)
}

/// Hold the daemon's index lock for the lifetime of an offline writer.
///
/// # Errors
/// Returns an error if another writer holds the lock or the file cannot be locked.
pub fn lock_offline(index: &Path) -> Result<File, MailError> {
    let file = index_lock(index)?;
    match file.try_lock() {
        Ok(()) => Ok(file),
        Err(TryLockError::WouldBlock) => Err(MailError::Invalid(format!("mail index in use: {}", index.display()))),
        Err(TryLockError::Error(err)) => Err(err.into()),
    }
}

/// The lock of the one daemon that may write `index` and send, held for as
/// long as the file is open; `None` when one already answers at `socket`.
/// One that retires holds it until its last request is answered.
pub(super) fn become_the_daemon(index: &Path, socket: &Path) -> Result<Option<File>, MailError> {
    let file = index_lock(index)?;
    let answers = || UnixStream::connect(socket).is_ok();
    loop {
        if answers() {
            return Ok(None);
        }
        match file.try_lock() {
            // One of before this lock was kept answers without holding it.
            Ok(()) => return Ok(if answers() { None } else { Some(file) }),
            Err(TryLockError::WouldBlock) => thread::sleep(POLL),
            Err(TryLockError::Error(err)) => return Err(err.into()),
        }
    }
}

/// A connected client: its socket, and the thread that ends once all it
/// asked is answered.
pub(super) struct Session {
    pub(super) stream: UnixStream,
    pub(super) thread: JoinHandle<()>,
}

/// Take nothing new from `sessions` and wait until they have their answers.
fn answer_all(sessions: &[Session]) {
    for session in sessions {
        let _ = session.stream.shutdown(Shutdown::Read);
    }
    let end = Instant::now() + UNREAD_GRACE;
    while Instant::now() < end && sessions.iter().any(|s| !s.thread.is_finished()) {
        thread::sleep(POLL);
    }
}

impl ServerHandle {
    /// Serve until a client asks for another daemon; every request taken is
    /// then answered.  The index's lock is still held in what this returns.
    #[must_use]
    pub fn serve(self) -> File {
        let _ = self.shared.retirement.asked.recv();
        self.end(true)
    }

    /// Signal shutdown and wait for the server threads to finish.
    pub fn stop(self) {
        drop(self.end(false));
    }

    fn end(self, answer: bool) -> File {
        let shared = &self.shared;
        shared.sync.stop_all();
        shared.closing.store(true, Ordering::SeqCst);
        let _ = UnixStream::connect(&shared.paths.socket_path);
        let sessions = self.accept_thread.join().unwrap_or_default();
        let _ = std::fs::remove_file(&shared.paths.socket_path);
        if answer {
            answer_all(&sessions);
        }
        for session in &sessions {
            hang_up(&session.stream);
        }
        for session in sessions {
            let _ = session.thread.join();
        }
        shared.shutdown.store(true, Ordering::SeqCst);
        let _ = shared.writer_tx.send(WriteCmd::Shutdown);
        let _ = self.writer_thread.join();
        self.lock
    }
}
