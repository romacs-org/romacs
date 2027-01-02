//! Clients that come before the index is ready.  The socket is there first,
//! so they wait for a daemon that lives, and are told what it does.

use crate::lock::hold;
use crate::model::MailError;
use crate::proto::format_event_line;
use rustix::io::{Errno, FdFlags, fcntl_setfd, ioctl_fionbio};
use rustix::net::{AddressFamily, SocketAddrUnix, SocketType, connect, socket};
use serde_json::json;
use std::io::{self, Write};
use std::os::fd::OwnedFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

const ACCEPT_RETRY: Duration = Duration::from_millis(200);

/// Tell of a failed accept and wait: no descriptor left, say, lasts a while.
pub(super) fn accept_failed(err: &io::Error) {
    let _ = writeln!(io::stderr(), "romacs-mail: accept: {err}");
    thread::sleep(ACCEPT_RETRY);
}

/// Connect to the socket at `path` without waiting for a place in its queue.
fn connect_now(path: &Path) -> Result<OwnedFd, Errno> {
    let client = socket(AddressFamily::UNIX, SocketType::STREAM, None)?;
    fcntl_setfd(&client, FdFlags::CLOEXEC)?;
    ioctl_fionbio(&client, true)?;
    connect(&client, &SocketAddrUnix::new(path)?)?;
    Ok(client)
}

#[derive(Default)]
struct Room {
    /// What whoever comes is told.
    said: String,
    clients: Vec<UnixStream>,
    closed: bool,
}

pub(super) struct Waiting {
    room: Arc<Mutex<Room>>,
    accept: JoinHandle<UnixListener>,
    socket: PathBuf,
}

/// Take the clients of `incoming` into `room` until it is closed.  `failed`
/// waits, and so without the room's lock.
fn gather(
    incoming: impl Iterator<Item = io::Result<UnixStream>>,
    room: &Mutex<Room>,
    failed: impl Fn(&io::Error),
) {
    for client in incoming {
        if let Ok(mut client) = client.inspect_err(&failed) {
            let mut room = hold(room);
            let _ = client.write_all(room.said.as_bytes());
            room.clients.push(client);
        }
        if hold(room).closed {
            break;
        }
    }
}

impl Waiting {
    pub(super) fn open(socket: &Path) -> Result<Self, MailError> {
        let listener = UnixListener::bind(socket)?;
        let room = Arc::new(Mutex::new(Room::default()));
        let shared = Arc::clone(&room);
        let accept = thread::spawn(move || {
            gather(listener.incoming(), &shared, accept_failed);
            listener
        });
        Ok(Self { room, accept, socket: socket.to_owned() })
    }

    /// Tell all who wait, and who still come, that the index is upgraded.
    pub(super) fn say_upgrading(&self) {
        self.say(&format_event_line("upgrading", &json!({})));
    }

    fn say(&self, line: &str) {
        let mut room = hold(&self.room);
        line.clone_into(&mut room.said);
        for client in &mut room.clients {
            let _ = client.write_all(line.as_bytes());
        }
    }

    /// The socket, and those who came.  Who is still in its queue stays there.
    pub(super) fn close(self) -> Result<(UnixListener, Vec<UnixStream>), MailError> {
        hold(&self.room).closed = true;
        // Wake the accept.  A full queue, which macOS calls refused, wakes it
        // too, and must not be waited for: it may take no more clients.
        match connect_now(&self.socket) {
            Ok(_) | Err(Errno::AGAIN | Errno::CONNREFUSED) => {}
            Err(err) => return Err(io::Error::from(err).into()),
        }
        let listener = self.accept.join().map_err(|_| MailError::Internal("no clients can be taken".into()))?;
        let mut room = hold(&self.room);
        Ok((listener, std::mem::take(&mut room.clients)))
    }

    /// Tell them why there will be no daemon.
    pub(super) fn fail(self, why: &MailError) {
        let upgrade = !hold(&self.room).said.is_empty();
        let (op, rest) = if upgrade { ("index upgrade", ". The index is whole, no mail or tag is lost") } else { ("index", "") };
        self.say(&format_event_line("error", &json!({ "op": op, "message": format!("{why}{rest}") })));
        let _ = std::fs::remove_file(&self.socket);
    }
}

#[cfg(test)]
mod tests {
    use super::{Room, Waiting, connect_now, gather, hold};
    use crate::server::{accept_loop, tests::serve};
    use std::cell::Cell;
    use std::io;
    use std::os::unix::net::{UnixListener, UnixStream};
    use std::sync::{Arc, Mutex, atomic::Ordering, mpsc};
    use std::thread;
    use std::time::Duration;

    type Incoming<'a> = &'a mut dyn Iterator<Item = io::Result<UnixStream>>;

    /// How many results `accept` took and how many failures it waited after,
    /// of a failure, a client, a failure and more.  It is closed as the second
    /// failure comes, or only in the wait after it.
    fn drive(in_wait: bool, close: impl Fn(), accept: impl FnOnce(Incoming, &dyn Fn(&io::Error))) -> (u32, u32) {
        let (taken, waits) = (Cell::new(0), Cell::new(0));
        let full = || Err(io::Error::other("no descriptor left"));
        let client = UnixStream::pair().unwrap().0;
        let mut incoming = [full(), Ok(client), full(), full(), full()].into_iter().inspect(|_| {
            taken.set(taken.get() + 1);
            if taken.get() == 3 && !in_wait {
                close();
            }
        });
        accept(&mut incoming, &|_| {
            waits.set(waits.get() + 1);
            if waits.get() == 2 {
                close();
            }
        });
        (taken.get(), waits.get())
    }

    #[test]
    fn accept_retry_observes_close() {
        let dir = tempfile::tempdir().unwrap();
        let handle = serve(dir.path());
        let closing = &handle.shared.closing;
        let serving = [false, true].map(|in_wait| {
            closing.store(false, Ordering::SeqCst);
            drive(in_wait, || closing.store(true, Ordering::SeqCst), |incoming, failed| {
                let sessions = accept_loop(incoming, &handle.shared, failed);
                assert_eq!(sessions.len(), 1, "the client between two failures");
                for session in sessions {
                    session.thread.join().unwrap();
                }
            })
        });
        let waiting = [false, true].map(|in_wait| {
            let room = Mutex::new(Room::default());
            let close = || hold(&room).closed = true;
            let seen = drive(in_wait, close, |incoming, failed| gather(incoming, &room, failed));
            assert_eq!(hold(&room).clients.len(), 1, "the client between two failures");
            seen
        });
        handle.stop();
        assert_eq!((serving, waiting), ([(3, 1), (3, 2)], [(3, 2), (3, 2)]), "(taken, waits)");
    }

    #[test]
    fn a_full_queue_does_not_hold_up_close() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("mail.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        rustix::net::listen(&listener, 1).unwrap();
        let queued: Vec<_> = std::iter::from_fn(|| connect_now(&socket).ok()).collect();
        assert!(!queued.is_empty());

        let room = Arc::new(Mutex::new(Room::default()));
        let shared = Arc::clone(&room);
        let accept = thread::spawn(move || {
            let failure = std::iter::once(Err(io::Error::other("no descriptor left")));
            // Closed during the wait after it.
            let wait = |_: &io::Error| while !hold(&shared).closed { thread::yield_now(); };
            gather(failure.chain(listener.incoming()), &shared, wait);
            listener
        });
        let waiting = Waiting { room, accept, socket };
        let (done, closed) = mpsc::channel();
        thread::spawn(move || done.send(waiting.close()));
        let (listener, early) = closed.recv_timeout(Duration::from_secs(10)).expect("close returns").unwrap();
        listener.set_nonblocking(true).unwrap();
        let left = listener.incoming().map_while(Result::ok).count();
        assert_eq!((early.len(), left), (0, queued.len()), "all are left to the daemon");
    }
}
