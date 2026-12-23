//! The frame socket and its framing: records out whole or not at all, and
//! the display's records in, waited for or not.

use std::io;
use std::os::fd::BorrowedFd;
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

use romacs_record::{Decoder, Record};
use rustix::io::Errno;
use rustix::net::RecvFlags;

/// What became of a record. One cut short is neither: it breaks the stream.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Sent {
    Whole,
    /// The deadline passed before the socket took a byte: the stream is as
    /// it was.
    Nothing,
}

/// The helper's end of the socket. Every error it returns means the stream
/// can carry no more records.
pub(super) struct Link {
    pub stream: UnixStream,
    decoder: Decoder,
    seq: u64,
    pub closed: bool,
}

impl Link {
    pub fn new(stream: UnixStream) -> Self { Self { stream, decoder: Decoder::default(), seq: 0, closed: false } }

    /// Close the socket for good; the display sees its end now, not when
    /// the helper exits.
    pub fn close(&mut self) {
        self.closed = true;
        let _ = self.stream.shutdown(std::net::Shutdown::Both);
    }

    /// A fresh sequence number. One whose record does not go is skipped.
    pub fn number(&mut self) -> u64 {
        self.seq += 1;
        self.seq
    }

    /// Send a record, FDS with its first byte, before DEADLINE.
    ///
    /// # Errors
    /// The socket failed, or took part of the record and no more in time.
    pub fn send(&self, seq: u64, class: u16, kind: u16, payload: &[u8], fds: &[BorrowedFd<'_>], deadline: Instant) -> Result<Sent, String> {
        let mut bytes = Vec::new();
        romacs_record::record::encode(seq, class, kind, payload, &mut bytes);
        let mut sent = self.send_some(&bytes, fds, deadline)?;
        if sent == 0 {
            return Ok(Sent::Nothing);
        }
        while sent < bytes.len() {
            match self.send_some(&bytes[sent..], &[], deadline)? {
                0 => return Err(format!("a record was cut short: {sent} of {} bytes went in time", bytes.len())),
                more => sent += more,
            }
        }
        Ok(Sent::Whole)
    }

    /// How many of BYTES the socket took before DEADLINE, 0 for none.
    fn send_some(&self, bytes: &[u8], fds: &[BorrowedFd<'_>], deadline: Instant) -> Result<usize, String> {
        let Some(left) = remaining(deadline) else { return Ok(0) };
        self.stream.set_write_timeout(Some(left)).map_err(|error| error.to_string())?;
        match romacs_record::channel::send(&self.stream, bytes, fds) {
            Err(error) if matches!(error.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => Ok(0),
            // Darwin can report EMSGSIZE when a full stream has no room
            // even for the rights attached to the first byte of a frame.
            #[cfg(target_os = "macos")]
            Err(error) if !fds.is_empty() && error.raw_os_error() == Some(Errno::MSGSIZE.raw_os_error()) => Ok(0),
            result => result.map_err(|error| format!("sending a record: {error}")),
        }
    }

    /// The display's next record, waited for until DEADLINE; `None` when
    /// it did not come. Without a deadline, or past it, what already came
    /// is read and nothing waited for.
    ///
    /// # Errors
    /// The socket failed or ended, or what came is no record.
    pub fn next(&mut self, deadline: Option<Instant>) -> Result<Option<Record>, String> {
        let mut buffer = [0u8; 4096];
        loop {
            if let Some(record) = self.decoder.pop().map_err(|error| format!("the display's records: {error}"))? {
                return Ok(Some(record));
            }
            let flags = match deadline.and_then(remaining) {
                Some(left) => {
                    self.stream.set_read_timeout(Some(left)).map_err(|error| error.to_string())?;
                    RecvFlags::empty()
                }
                None => RecvFlags::DONTWAIT,
            };
            match rustix::net::recv(&self.stream, &mut buffer, flags) {
                Ok((_, 0)) => return Err("the display closed the frame socket".into()),
                Ok((_, count)) => self.decoder.push(&buffer[..count]),
                Err(Errno::AGAIN) => return Ok(None),
                Err(Errno::INTR) => {}
                Err(error) => return Err(format!("reading the frame socket: {error}")),
            }
        }
    }
}

fn remaining(deadline: Instant) -> Option<Duration> {
    Some(deadline.saturating_duration_since(Instant::now())).filter(|left| !left.is_zero())
}
