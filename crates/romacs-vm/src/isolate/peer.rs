//! One packet per control socket send. A report goes straight to the
//! process table. A frame waits in the inbox for Lisp to take it.
use super::{Result, Value, hello};
use crate::frozen::{Backing, FreezeError, INLINE_LIMIT};
use std::borrow::Cow;
use std::collections::VecDeque;
use std::io;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd, OwnedFd};
use std::sync::{Arc, Mutex, PoisonError, Weak};
use std::time::Duration;

const HEADER: usize = 10;
/// A packet buffer: the header, an inline frozen encoding, and slack for
/// hello.
pub(super) const PACKET: usize = INLINE_LIMIT + 1024;
/// The frozen encoding is a Linux memfd sealed against writes: immutable.
pub(super) const FLAG_SEALED: u8 = 1;
/// The payload is in a region the peer can still write (`romacs-record`):
/// the body is its length, a u64, and the region rides beside it. Copied
/// out before it is read, never taken as sealed.
pub(super) const FLAG_REGION: u8 = 2;
/// The largest packet sent whole. Darwin's local datagrams hold 2048 bytes
/// (`net.local.dgram.maxdgram`), with room kept for a descriptor.
pub(super) const WIRE: usize = if cfg!(target_os = "macos") { 1024 } else { PACKET };
/// The longest hello: a build identity, a boot, or a refusal's reason.
pub(super) const HELLO_LIMIT: usize = 64 << 10;
/// The most payload bytes a frame of KIND carries, inline or in a region:
/// the one cap its sender and receiver both enforce. A frozen frame has
/// none, as a sealed one has none: its region's copy is bounded by the
/// machine's memory and allocated fallibly (`host::read_packet_region`).
fn limit(kind: Kind) -> usize {
    match kind {
        Kind::Text => INLINE_LIMIT,
        Kind::Hello => HELLO_LIMIT,
        _ => usize::MAX,
    }
}

/// Frame kinds. `fork` (spawner to zygote: make a child, whose socket
/// rides beside the frame), `forked` (zygote to spawner: its pid and
/// pidfd) and `reaped` (zygote to spawner: a child's wait status) are the
/// zygote protocol (worker-vms design §2.2); `died` is never sent.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u8)]
pub(crate) enum Kind {
    Hello = 1, Job = 2, Result = 3, Error = 4, Message = 5, Child = 6, Retire = 7, Bye = 8, Died = 9, Interrupt = 10,
    Fork = 11, Forked = 12, Reaped = 13, Memory = 14, Text = 15,
}

impl Kind {
    pub(super) fn name(self) -> &'static str {
        match self {
            Kind::Hello => "hello", Kind::Job => "job", Kind::Result => "result", Kind::Error => "error", Kind::Message => "message",
            Kind::Child => "child", Kind::Retire => "retire", Kind::Bye => "bye", Kind::Died => "died", Kind::Interrupt => "interrupt",
            Kind::Fork => "fork", Kind::Forked => "forked", Kind::Reaped => "reaped", Kind::Memory => "memory", Kind::Text => "text",
        }
    }
    /// The kinds Lisp posts (`romacs--isolate-post`).
    const POSTED: [Kind; 10] = [Kind::Hello, Kind::Job, Kind::Result, Kind::Error, Kind::Message, Kind::Child, Kind::Retire,
                               Kind::Bye, Kind::Interrupt, Kind::Text];

    pub(crate) fn parse(name: &str) -> Option<Self> {
        Self::POSTED.into_iter().find(|k| k.name() == name)
    }

    fn of(byte: u8) -> Option<Self> {
        let native = [Self::Fork, Self::Forked, Self::Reaped, Self::Memory];
        Self::POSTED.into_iter().chain(native).find(|kind| *kind as u8 == byte)
    }
}

pub(super) enum Payload {
    None,
    Frozen(Backing),
    /// A frame whose value cannot be read (a sealed frame that came
    /// without its descriptor): taken as its generation's frame error.
    Unreadable(&'static str),
    Text(String),
    Status(i32),
    /// A `fork` frame's socket, the child's end.
    Socket(OwnedFd),
}

pub(super) fn inline_text(bytes: &[u8]) -> Result<&str> {
    if bytes.len() > INLINE_LIMIT {
        return Err(format!("Isolate text frame exceeds the {INLINE_LIMIT}-byte inline limit"));
    }
    std::str::from_utf8(bytes).map_err(|_| "Isolate text frame requires valid UTF-8".into())
}

fn invalid(reason: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, reason)
}

/// A region frame's payload: its length checked against KIND's limit,
/// then copied out of the one descriptor beside it.
fn receive_region(kind: Kind, body: &[u8], fds: &mut Vec<OwnedFd>) -> std::result::Result<Vec<u8>, &'static str> {
    let len = <[u8; 8]>::try_from(body).map(u64::from_le_bytes).map_err(|_| "region frame without its length")?;
    let [fd] = std::mem::take(fds).try_into().map_err(|_| "region frame without one descriptor")?;
    if usize::try_from(len).map_or(true, |len| len > limit(kind)) {
        return Err("region frame exceeds its kind's limit");
    }
    crate::host::read_packet_region(fd.as_fd(), len).map_err(|_| "region frame's descriptor is unreadable")
}

/// A text or hello frame's string: inline with no descriptor, or a region.
fn receive_text(kind: Kind, body: &[u8], flags: u8, fds: &mut Vec<OwnedFd>) -> io::Result<Payload> {
    let region;
    let bytes = match flags {
        0 if fds.is_empty() => body,
        FLAG_REGION => {
            region = receive_region(kind, body, fds).map_err(invalid)?;
            &region
        }
        _ => return Err(invalid("Isolate text or hello frame must be inline or a region")),
    };
    let text = match kind {
        Kind::Text => inline_text(bytes).map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?.to_owned(),
        _ => String::from_utf8_lossy(bytes).into_owned(),
    };
    Ok(Payload::Text(text))
}

/// A frozen frame: inline bytes, a sealed memfd taken as it is, or a
/// region copied into private bytes, which forward after the sender is gone.
fn receive_frozen(bytes: &[u8], flags: u8, fds: &mut Vec<OwnedFd>) -> Payload {
    match flags {
        FLAG_SEALED => {
            let Some(fd) = fds.pop() else { return Payload::Unreadable("sealed frame without a descriptor") };
            Payload::Frozen(Backing::Sealed(Arc::new(std::fs::File::from(fd))))
        }
        FLAG_REGION => match receive_region(Kind::Message, bytes, fds) {
            Ok(bytes) => Payload::Frozen(Backing::Inline(Arc::new(bytes))),
            Err(reason) => Payload::Unreadable(reason),
        },
        _ => Payload::Frozen(Backing::Inline(Arc::new(bytes.to_vec()))),
    }
}

pub(super) fn send_error(error: &io::Error) -> FreezeError {
    match error.kind() {
        io::ErrorKind::WouldBlock => FreezeError::QueueFull,
        _ if matches!(error.raw_os_error(), Some(libc::EPIPE | libc::ECONNRESET | libc::ENOTCONN | libc::EDESTADDRREQ)) => FreezeError::PeerGone,
        _ => FreezeError::Failed(format!("isolate send: {error}")),
    }
}

/// What a frame reports, taken as it is read rather than queued for Lisp:
/// a worker's subprocess spawned (`child`) or reaped (`retire`), a
/// zygote's child forked (`forked`, for the spawner's worker ID) or reaped
/// (`reaped`).
pub(super) enum Report {
    Child(i32, Option<OwnedFd>),
    Retire(i32),
    Forked { id: u64, pid: i32, pidfd: Option<OwnedFd> },
    Reaped { pid: i32, status: i32 },
}

fn packet(kind: Kind, generation: u64, flags: u8, body: &[u8]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(HEADER + body.len());
    bytes.push(kind as u8);
    bytes.extend_from_slice(&generation.to_le_bytes());
    bytes.push(flags);
    bytes.extend_from_slice(body);
    bytes
}

/// How a frame crosses the socket: one packet, with a descriptor beside it
/// when its payload has one, or a region for a body too large for one.
#[derive(Debug)]
pub(super) enum Wire<'a> {
    Packet { flags: u8, body: Cow<'a, [u8]>, fd: Option<BorrowedFd<'a>> },
    Region(&'a [u8]),
}

/// How PAYLOAD of KIND crosses in packets of at most BUDGET bytes. A body
/// past KIND's limit is refused here, before any send.
pub(super) fn wire(kind: Kind, payload: &Payload, budget: usize) -> io::Result<Wire<'_>> {
    let (body, flags, fd): (&[u8], _, _) = match payload {
        Payload::Status(status) => return Ok(Wire::Packet { flags: 0, body: Cow::Owned(status.to_le_bytes().into()), fd: None }),
        Payload::None => (&[], 0, None),
        Payload::Text(text) => (text.as_bytes(), 0, None),
        Payload::Frozen(Backing::Inline(inline)) => (inline, 0, None),
        Payload::Frozen(Backing::Sealed(file)) => (&[], FLAG_SEALED, Some(file.as_fd())),
        Payload::Socket(socket) => (&[], 0, Some(socket.as_fd())),
        Payload::Unreadable(reason) => return Err(invalid(reason)),
    };
    let spills = matches!(payload, Payload::Text(_) | Payload::Frozen(Backing::Inline(_)));
    if spills && body.len() > limit(kind) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, format!("Isolate {} frame exceeds its {}-byte limit", kind.name(), limit(kind))));
    }
    Ok(if spills && HEADER + body.len() > budget { Wire::Region(body) } else { Wire::Packet { flags, body: Cow::Borrowed(body), fd } })
}

pub(super) struct Frame {
    pub(super) kind: Kind,
    pub(super) generation: u64,
    pub(super) payload: Payload,
}

enum Incoming {
    Frame(Frame),
    Report(Report),
}

fn decode(bytes: &[u8], fds: &mut Vec<OwnedFd>) -> io::Result<Incoming> {
    let Some((&[tag, generation @ .., flags], body)) = bytes.split_first_chunk::<HEADER>() else {
        return Err(invalid("short isolate frame"));
    };
    let kind = Kind::of(tag).ok_or_else(|| invalid("unknown isolate frame"))?;
    let generation = u64::from_le_bytes(generation);
    if generation > Value::MAX_FIXNUM as u64 {
        return Err(invalid("isolate frame generation is outside the fixnum range"));
    }
    if flags & !(FLAG_SEALED | FLAG_REGION) != 0 || flags == FLAG_SEALED | FLAG_REGION {
        return Err(invalid("unknown isolate frame flags"));
    }
    let carries = matches!(kind, Kind::Hello | Kind::Text | Kind::Job | Kind::Result | Kind::Error | Kind::Message);
    if flags & FLAG_REGION != 0 && !carries {
        return Err(invalid("region frame of a kind without a payload"));
    }
    let mut ints = body.as_chunks::<4>().0.iter().copied().map(i32::from_le_bytes);
    let mut int = || ints.next().ok_or_else(|| invalid("short report frame"));
    let payload = match kind {
        Kind::Child => return Ok(Incoming::Report(Report::Child(int()?, fds.pop()))),
        Kind::Retire => return Ok(Incoming::Report(Report::Retire(int()?))),
        Kind::Forked => return Ok(Incoming::Report(Report::Forked { id: generation, pid: int()?, pidfd: fds.pop() })),
        Kind::Reaped => return Ok(Incoming::Report(Report::Reaped { pid: int()?, status: int()? })),
        Kind::Fork => Payload::Socket(fds.pop().ok_or_else(|| invalid("fork frame without a socket"))?),
        Kind::Hello | Kind::Text => receive_text(kind, body, flags, fds)?,
        Kind::Bye | Kind::Interrupt | Kind::Memory => Payload::None,
        Kind::Job | Kind::Result | Kind::Error | Kind::Message => receive_frozen(body, flags, fds),
        Kind::Died => unreachable!("never sent"),
    };
    Ok(Incoming::Frame(Frame { kind, generation, payload }))
}

/// One end of a control socket and the frames read from it.
pub(super) struct Peer {
    pub(super) socket: Arc<OwnedFd>,
    pub(super) inbox: VecDeque<Frame>,
    pub(super) closed: bool,
}

impl Peer {
    pub(super) fn new(socket: OwnedFd) -> Self {
        Peer { socket: Arc::new(socket), inbox: VecDeque::new(), closed: false }
    }

    /// Off-thread subprocess reports share the socket to this worker's spawner.
    pub(super) fn parent(socket: OwnedFd) -> Self {
        let _ = crate::host::set_nonblocking(socket.as_fd());
        let peer = Self::new(socket);
        *PARENT_SOCKET.lock().unwrap_or_else(PoisonError::into_inner) = Arc::downgrade(&peer.socket);
        peer
    }

    pub(super) fn send_hello(&self, boot: &str) -> Result<()> {
        self.send(Kind::Hello, 0, &Payload::Text(hello(boot)), Delivery::Reply).map_err(|e| e.to_string())
    }

    /// Send PAYLOAD as a frame of KIND. A region is made once, before
    /// any retry, and closed after the send: the peer holds its own.
    pub(super) fn send(&self, kind: Kind, generation: u64, payload: &Payload, delivery: Delivery) -> io::Result<()> {
        let region;
        let (bytes, fd) = match wire(kind, payload, WIRE)? {
            Wire::Packet { flags, body, fd } => (packet(kind, generation, flags, &body), fd),
            Wire::Region(body) => {
                region = crate::host::packet_region(body)?;
                (packet(kind, generation, FLAG_REGION, &(body.len() as u64).to_le_bytes()), Some(region.as_fd()))
            }
        };
        deliver(self.socket.as_fd(), &bytes, fd, delivery)
    }

    pub(super) fn report_fork(&self, id: u64, pid: i32, pidfd: Option<BorrowedFd<'_>>) -> io::Result<()> {
        let bytes = packet(Kind::Forked, id, 0, &pid.to_le_bytes());
        deliver(self.socket.as_fd(), &bytes, pidfd, Delivery::Reply)
    }

    pub(super) fn report_exit(&self, pid: i32, status: i32) -> io::Result<()> {
        let body = [pid.to_le_bytes(), status.to_le_bytes()];
        let bytes = packet(Kind::Reaped, 0, 0, body.as_flattened());
        deliver(self.socket.as_fd(), &bytes, None, Delivery::Reply)
    }

    /// Read every packet the socket holds now (`receive` each), and the one
    /// after or the close: how many. A busy peer refills the socket as it is
    /// read, so what comes later waits, ready, for the next drain.
    pub(super) fn drain(&mut self, mut report: impl FnMut(Report)) -> io::Result<usize> {
        if self.closed { return Ok(0); }
        let queued = crate::host::queued_bytes(self.socket.as_fd())?;
        let (mut packets, mut bytes) = (0, 0);
        while bytes <= queued && let Received::Frame(size) = self.receive(&mut report)? {
            packets += 1;
            bytes += size;
        }
        Ok(packets)
    }

    /// Read one packet into the inbox: the frame, or a process report,
    /// which REPORT takes.
    pub(super) fn receive(&mut self, report: &mut impl FnMut(Report)) -> io::Result<Received> {
        let received = match crate::host::recv_packet(self.socket.as_fd(), PACKET) {
            // A peer that died with frames of ours unread: the error comes
            // once, ahead of its own last frames and then the close.
            Err(e) if e.raw_os_error() == Some(libc::ECONNRESET) => crate::host::recv_packet(self.socket.as_fd(), PACKET),
            first => first,
        };
        let (bytes, mut fds) = match received {
            Ok(Some(packet)) => packet,
            Ok(None) => {
                self.closed = true;
                return Ok(Received::Closed);
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => return Ok(Received::Nothing),
            Err(e) => return Err(e),
        };
        let size = bytes.len();
        match decode(&bytes, &mut fds)? {
            Incoming::Report(event) => report(event),
            Incoming::Frame(frame) => self.inbox.push_back(frame),
        }
        Ok(Received::Frame(size))
    }
}

/// What `Peer::receive` read: a packet, by its bytes, or none.
pub(super) enum Received { Frame(usize), Nothing, Closed }

/// The worker's parent socket, for what runs off the VM: the reports of the
/// commands it starts (`process_jobs.rs`, `subprocess.rs`) and a job's
/// memory exit. Weak, so it ends with the VM's parent peer; a forked child
/// drops the zygote's and adopts its own (`fork_child_reinit`).
static PARENT_SOCKET: Mutex<Weak<OwnedFd>> = Mutex::new(Weak::new());

fn parent_socket() -> Option<Arc<OwnedFd>> {
    PARENT_SOCKET.lock().unwrap_or_else(PoisonError::into_inner).upgrade()
}

#[derive(Clone, Copy)]
pub(super) enum Delivery {
    Now,
    /// Mandatory worker replies wait until termination or a closed peer.
    Reply,
    /// A command or memory report can be lost when the spawner is busy.
    Until(std::time::Instant),
}

const REPORT_WAIT: Duration = Duration::from_secs(1);

fn deliver(socket: BorrowedFd<'_>, bytes: &[u8], fd: Option<BorrowedFd<'_>>, delivery: Delivery) -> io::Result<()> {
    let mut backoff = Duration::from_millis(1);
    crate::host::send_packet(socket, bytes, fd, || {
        let timeout = match delivery {
            Delivery::Now => return Ok(false),
            Delivery::Reply if crate::host::terminate_pending() => return Ok(false),
            Delivery::Reply => Duration::from_millis(200),
            Delivery::Until(deadline) => deadline.saturating_duration_since(crate::host::monotonic()),
        };
        if timeout.is_zero() { return Ok(false); }
        // Local datagram writability does not track the peer's queue.
        if cfg!(target_os = "macos") {
            std::thread::sleep(timeout.min(backoff));
            backoff = (backoff * 2).min(Duration::from_millis(32));
            return Ok(true);
        }
        let ready = crate::subprocess::poll(&[(socket.as_raw_fd(), libc::POLLOUT)], Some(timeout))?;
        if matches!(delivery, Delivery::Reply) && ready.first().is_some_and(|r| r & (libc::POLLERR | libc::POLLHUP) != 0) {
            return Ok(false);
        }
        Ok(true)
    })
}

/// The fixed exit status of a job child that grew past its budget: a
/// diagnostic only; the reason travels as a `memory` frame.
const JOB_MEMORY_EXIT: i32 = 87;

/// End this job child at once, its heap grown past its budget: native, no
/// Lisp and no unwinding. One `memory' frame tells its spawner first, which
/// replies for the job with the budget it forked the child under; if that
/// frame finds no room the death reads as an ordinary one. The job's handlers,
/// finalizers, `post-gc-hook' and cleanups never see it; as for any death, its
/// spawner signals the groups of the commands it reported.
pub(crate) fn job_memory_exit() -> ! {
    if let Some(socket) = parent_socket() {
        let bytes = packet(Kind::Memory, 0, 0, &[]);
        let _ = deliver(socket.as_fd(), &bytes, None, Delivery::Until(crate::host::monotonic() + REPORT_WAIT));
    }
    crate::host::exit_at_once(JOB_MEMORY_EXIT)
}

/// A child PID was spawned by this process: a worker reports it with a
/// pidfd, so its spawner can reach the child's group at the worker's death
/// (`subprocess::spawn`, `process_jobs`). Best effort: a command it could not
/// report outlives it, as after a crash (VM2-ISOLATE-MEMORY).
pub(crate) fn child_spawned(pid: i32) {
    if let Some(socket) = parent_socket() {
        // Without one the spawner reports the child as unreachable.
        let pidfd = crate::host::passable_pidfd(pid);
        let bytes = packet(Kind::Child, 0, 0, &pid.to_le_bytes());
        let _ = deliver(socket.as_fd(), &bytes, pidfd.as_ref().map(AsFd::as_fd), Delivery::Until(crate::host::monotonic() + REPORT_WAIT));
    }
}

/// A child PID was reaped: its report is retired.
pub(crate) fn child_reaped(pid: i32) {
    if let Some(socket) = parent_socket() {
        let bytes = packet(Kind::Retire, 0, 0, &pid.to_le_bytes());
        let _ = deliver(socket.as_fd(), &bytes, None, Delivery::Now);
    }
}

#[cfg(test)]
#[path = "peer_region_tests.rs"]
mod region_tests;
