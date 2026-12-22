//! Reads from another client's descriptor, bounded by a deadline and a size.
//!
//! Every Linux backend waits on a selection owner it does not control: the
//! data-control pipe, `wl-paste`'s output, the X11 socket.

use std::io::{self, ErrorKind, Read};
use std::os::fd::AsFd;
use std::time::Instant;

use rustix::event::{PollFd, PollFlags, Timespec, poll};
use rustix::io::Errno;

/// Bytes accumulated from a streamed transfer, refusing to grow past a limit.
pub(super) struct BoundedBytes {
    bytes: Vec<u8>,
    limit: usize,
}

/// A streamed transfer passed its limit.
#[derive(Debug, Eq, PartialEq)]
pub(super) struct Exceeded;

impl BoundedBytes {
    pub(super) fn new(limit: usize) -> Self {
        Self {
            bytes: Vec::new(),
            limit,
        }
    }

    pub(super) fn extend(&mut self, chunk: &[u8]) -> Result<(), Exceeded> {
        if chunk.len() > self.limit - self.bytes.len() {
            return Err(Exceeded);
        }
        self.bytes.extend_from_slice(chunk);
        Ok(())
    }

    pub(super) fn into_bytes(self) -> Vec<u8> {
        self.bytes
    }
}

/// Wait until SOURCE can be read (or is closed): `false` when DEADLINE
/// passes first.
pub(super) fn readable_before(source: &impl AsFd, deadline: Instant) -> io::Result<bool> {
    loop {
        // CLOCK: the request's own deadline bounds the wait for its owner.
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Ok(false);
        }
        let timeout = Timespec::try_from(remaining).map_err(io::Error::other)?;
        match poll(&mut [PollFd::new(source, PollFlags::IN)], Some(&timeout)) {
            Ok(0) | Err(Errno::INTR) => {}
            Ok(_) => return Ok(true),
            Err(err) => return Err(err.into()),
        }
    }
}

/// READER's bytes until EOF, or `None` once they pass LIMIT (the read stops
/// there and the owner sees its pipe close).
pub(super) fn read_to_end_before(
    reader: &mut (impl Read + AsFd),
    deadline: Instant,
    limit: usize,
) -> Result<Option<Vec<u8>>, String> {
    let mut bytes = BoundedBytes::new(limit);
    let mut chunk = [0_u8; 8192];
    loop {
        if !readable_before(reader, deadline)
            .map_err(|err| format!("clipboard transfer poll: {err}"))?
        {
            return Err("clipboard transfer timed out".to_owned());
        }
        match reader.read(&mut chunk) {
            Ok(0) => return Ok(Some(bytes.into_bytes())),
            Ok(n) => {
                if bytes.extend(&chunk[..n]).is_err() {
                    return Ok(None);
                }
            }
            Err(err) if err.kind() == ErrorKind::Interrupted => {}
            Err(err) => return Err(format!("clipboard transfer read: {err}")),
        }
    }
}

#[cfg(test)]
#[path = "tests/bounded_read_test.rs"]
mod tests;
