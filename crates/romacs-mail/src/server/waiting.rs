//! Clients that come before the index is ready.  The socket is there first,
//! so they wait for a daemon that lives, and are told what it does.

use crate::model::MailError;
use crate::proto::format_event_line;
use serde_json::json;
use std::io::Write;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::thread::{self, JoinHandle};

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

impl Waiting {
    pub(super) fn open(socket: &Path) -> Result<Self, MailError> {
        let listener = UnixListener::bind(socket)?;
        let room = Arc::new(Mutex::new(Room::default()));
        let shared = Arc::clone(&room);
        let accept = thread::spawn(move || {
            for mut client in listener.incoming().flatten() {
                let mut room = shared.lock().unwrap_or_else(PoisonError::into_inner);
                let _ = client.write_all(room.said.as_bytes());
                room.clients.push(client);
                if room.closed {
                    break;
                }
            }
            listener
        });
        Ok(Self { room, accept, socket: socket.to_owned() })
    }

    /// Tell all who wait, and who still come, that the index is upgraded.
    pub(super) fn say_upgrading(&self) {
        self.say(&format_event_line("upgrading", &json!({})));
    }

    fn say(&self, line: &str) {
        let mut room = self.room.lock().unwrap_or_else(PoisonError::into_inner);
        line.clone_into(&mut room.said);
        for client in &mut room.clients {
            let _ = client.write_all(line.as_bytes());
        }
    }

    /// The socket, and those who came.
    pub(super) fn close(self) -> Result<(UnixListener, Vec<UnixStream>), MailError> {
        self.room.lock().unwrap_or_else(PoisonError::into_inner).closed = true;
        drop(UnixStream::connect(&self.socket)?);
        let listener = self.accept.join().map_err(|_| MailError::Internal("no clients can be taken".into()))?;
        let mut room = self.room.lock().unwrap_or_else(PoisonError::into_inner);
        Ok((listener, std::mem::take(&mut room.clients)))
    }

    /// Tell them why there will be no daemon.
    pub(super) fn fail(self, why: &MailError) {
        let upgrade = !self.room.lock().unwrap_or_else(PoisonError::into_inner).said.is_empty();
        let (op, rest) = if upgrade { ("index upgrade", ". The index is whole, no mail or tag is lost") } else { ("index", "") };
        self.say(&format_event_line("error", &json!({ "op": op, "message": format!("{why}{rest}") })));
        let _ = std::fs::remove_file(&self.socket);
    }
}
