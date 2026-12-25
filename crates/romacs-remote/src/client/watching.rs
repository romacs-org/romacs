//! The file watches a user has on one connection. They end with it, and the
//! user is told so, as nothing about them can arrive any more.
use std::collections::HashMap;
use std::sync::Mutex;

use romacs_remote_proto::msg::{Event, WatchEventKind};

use crate::lock;

/// The path of each watch by its id, or `None` once the connection ended.
pub(super) struct Watching(Mutex<Option<HashMap<u64, String>>>);

impl Default for Watching {
    fn default() -> Self {
        Self(Mutex::new(Some(HashMap::new())))
    }
}

impl Watching {
    /// Remember watch ID on PATH. False if it ended with the connection.
    pub(super) fn add(&self, id: u64, path: String) -> bool {
        lock(&self.0).as_mut().is_some_and(|paths| {
            paths.insert(id, path);
            true
        })
    }

    /// Forget watch ID. False if this connection has no such watch.
    pub(super) fn remove(&self, id: u64) -> bool {
        lock(&self.0).as_mut().is_some_and(|paths| paths.remove(&id).is_some())
    }

    /// End every watch. Return what tells its user.
    pub(super) fn end(&self) -> impl Iterator<Item = Event> {
        lock(&self.0).take().unwrap_or_default().into_iter().map(|(watch_id, path)| Event::WatchEvent {
            watch_id,
            path,
            kind: WatchEventKind::Stopped,
            renamed_to: None,
        })
    }
}
