//! The transport under one connection, and how any thread ends it.
use std::io;
use std::os::fd::{AsFd, OwnedFd};
use std::process::Child;
use std::sync::Mutex;

use crate::lock;

/// What carries a connection's bytes. A dead or closed link ends the
/// connection's reader, which is the one place a connection is torn down.
pub enum Link {
    /// A local command whose standard streams reach the agent.
    Child(Mutex<Child>),
    /// A socket whose reader and writer are duplicates of this descriptor,
    /// so dropping either one of them ends nothing.
    Socket(OwnedFd),
}

impl Link {
    pub fn child(child: Child) -> Self {
        Self::Child(Mutex::new(child))
    }

    pub fn socket(stream: &impl AsFd) -> io::Result<Self> {
        Ok(Self::Socket(stream.as_fd().try_clone_to_owned()?))
    }

    /// End the transport: reads and writes blocked on it return. A link
    /// already closed or dead stays so.
    pub fn close(&self) {
        match self {
            Self::Child(child) => {
                let mut child = lock(child);
                let _ = child.kill();
                let _ = child.wait();
            }
            Self::Socket(socket) => {
                let _ = rustix::net::shutdown(socket, rustix::net::Shutdown::Both);
            }
        }
    }
}
