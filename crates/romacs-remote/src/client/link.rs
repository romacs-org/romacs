//! The transport under one connection, and how any thread ends it.
use std::io::{self, Read};
use std::os::fd::{AsFd, OwnedFd};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use romacs_remote_proto::msg::{ErrorCode, RpcError};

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

    /// Wait for a local command that closed its output. Killed, it failed.
    /// It is only looked at under the lock, which `close` needs to kill it.
    fn succeeded(&self) -> bool {
        let Self::Child(child) = self else { return false };
        loop {
            let status = lock(child).try_wait();
            match status {
                Ok(None) => thread::sleep(Duration::from_millis(5)),
                ended => return ended.is_ok_and(|status| status.is_some_and(|status| status.success())),
            }
        }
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

/// One attempt to connect, made on a thread of its own, which whoever waits
/// for it can end: it holds the link the attempt now depends on.
#[derive(Default)]
pub struct Attempt(Mutex<Stage>);

#[derive(Default)]
enum Stage {
    #[default]
    Idle,
    Trying(Arc<Link>),
    Ended,
}

impl Attempt {
    /// Go on with LINK, unless the attempt has ended.
    pub fn try_link(&self, link: Link) -> Result<Arc<Link>, RpcError> {
        let link = Arc::new(link);
        let mut stage = lock(&self.0);
        if matches!(*stage, Stage::Ended) {
            drop(stage);
            link.close();
            return Err(RpcError::new(ErrorCode::Cancelled, "quit"));
        }
        *stage = Stage::Trying(Arc::clone(&link));
        Ok(link)
    }

    /// End the attempt, and with it whatever it waits for.
    pub fn end(&self) {
        let stage = std::mem::replace(&mut *lock(&self.0), Stage::Ended);
        if let Stage::Trying(link) = stage {
            link.close();
        }
    }

    /// What COMMAND prints, if it succeeds.
    pub fn output(&self, command: &mut Command) -> Option<Vec<u8>> {
        let mut child = command.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().ok()?;
        let mut stdout = child.stdout.take()?;
        let link = self.try_link(Link::child(child)).ok()?;
        let mut text = Vec::new();
        stdout.read_to_end(&mut text).ok()?;
        link.succeeded().then_some(text)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A command that closed its output and goes on still ends with its attempt.
    #[test]
    fn a_command_that_closed_its_output_can_be_ended() {
        let attempt = Arc::new(Attempt::default());
        let (trying, (done, ended)) = (Arc::clone(&attempt), crossbeam_channel::bounded(1));
        thread::spawn(move || done.send(trying.output(Command::new("sh").args(["-c", "exec >&-; exec sleep 60"]))));
        thread::sleep(Duration::from_millis(200));
        thread::spawn(move || attempt.end());
        assert_eq!(ended.recv_timeout(Duration::from_secs(10)), Ok(None));
    }
}
