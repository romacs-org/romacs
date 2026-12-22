//! The processes one connection started. Each owns a thread that moves its
//! output into local pipes, so one whose pipe nobody drains delays nothing
//! else: the connection's reader only queues. The agent keeps a process's
//! queue within `PROC_WINDOW`, and holds its output there until this side
//! acknowledges what it wrote, so nothing is dropped and the process blocks
//! as it would on a full local pipe.
use std::collections::{HashMap, VecDeque};
use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::OwnedFd;
use std::sync::{Arc, Mutex, OnceLock, Weak};

use crossbeam_channel::{Receiver, Sender, unbounded};
use romacs_remote_proto::msg::{ErrorCode, Event, PROC_WINDOW, Request, Response, RpcError};

use super::conn::{self, Quit, RemoteConn};
use crate::lock;

/// One message of a process's input, and how many the agent may still have
/// to write before the forwarder stops reading more.
const INPUT_CHUNK: usize = 64 * 1024;
const INPUT_CHUNKS: usize = PROC_WINDOW / INPUT_CHUNK;

/// How a remote process ended, as this side knows it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Exit {
    Code(i32),
    Signal(i32),
    /// The connection ended first, so the agent never told.
    Lost,
}

/// A handle on one process of one connection. It names no process of a
/// later connection to the same host, whose agent counts from 1 again.
#[derive(Debug, Clone, Default)]
pub struct RemoteProcess {
    id: u64,
    conn: Weak<RemoteConn>,
    exit: Arc<OnceLock<Exit>>,
}

impl RemoteProcess {
    /// How it ended, set before its output reaches end of file.
    pub fn exit(&self) -> Option<Exit> {
        self.exit.get().copied()
    }

    pub fn signal(&self, signal: i32) -> Result<(), RpcError> {
        self.send(Request::ProcSignal { proc_id: self.id, signal })
    }

    pub fn resize(&self, cols: u16, rows: u16) -> Result<(), RpcError> {
        self.send(Request::ProcResize { proc_id: self.id, cols, rows })
    }

    fn send(&self, op: Request) -> Result<(), RpcError> {
        self.conn.upgrade().ok_or_else(conn::closed)?.fire_and_forget(op)
    }
}

/// Local pipe ends bridging a remote multiplexed process directly into
/// `romacs-vm`'s normal `subprocess.rs` channel table or `romacs-term` helper.
pub struct RemoteProcBridge {
    pub process: RemoteProcess,
    pub remote_pid: u32,
    pub tty_name: Option<String>,
    pub stdout_read: OwnedFd,
    pub stdin_write: OwnedFd,
    pub stderr_read: Option<OwnedFd>,
}

/// What a process has to run, and how.
pub struct Launch {
    pub program: String,
    pub args: Vec<String>,
    pub cwd: String,
    pub env: Vec<(String, String)>,
    pub pty: Option<(u16, u16)>,
    pub separate_stderr: bool,
}

/// The events of one process: queued until its reply names it, then read by
/// its writer. Its exit drops `tx`, and so does the connection's end.
struct Queue {
    tx: Option<Sender<Event>>,
    unclaimed: Option<Receiver<Event>>,
}

#[derive(Default)]
struct Table {
    /// Spawns whose reply is still to come: the only unknown processes.
    spawning: usize,
    queues: HashMap<u64, Queue>,
}

/// The processes of one connection, or `None` once it ended.
pub(super) struct Procs(Mutex<Option<Table>>);

impl Default for Procs {
    fn default() -> Self {
        Self(Mutex::new(Some(Table::default())))
    }
}

impl Procs {
    /// Queue EVENT for its process. Return one that belongs to none.
    pub(super) fn deliver(&self, event: Event) -> Option<Event> {
        let (id, ends) = match &event {
            Event::ProcOutput { proc_id, .. } => (*proc_id, false),
            Event::ProcExit { proc_id, .. } => (*proc_id, true),
            _ => return Some(event),
        };
        let mut guard = lock(&self.0);
        let Some(table) = guard.as_mut() else { return Some(event) };
        if table.spawning > 0 {
            table.queues.entry(id).or_insert_with(|| {
                let (tx, rx) = unbounded();
                Queue { tx: Some(tx), unclaimed: Some(rx) }
            });
        }
        let Some(queue) = table.queues.get_mut(&id) else { return Some(event) };
        let _ = queue.tx.as_ref().map(|tx| tx.send(event));
        if ends {
            queue.tx = None;
            if queue.unclaimed.is_none() {
                table.queues.remove(&id);
            }
        }
        None
    }

    /// The connection ended: every queue still open does too.
    pub(super) fn close(&self) {
        *lock(&self.0) = None;
    }

    /// Expect events of a process no reply has named yet.
    fn spawning(&self) -> Option<Spawning<'_>> {
        lock(&self.0).as_mut()?.spawning += 1;
        Some(Spawning(self))
    }
}

/// While one lives, events of unknown processes are kept for its claim.
struct Spawning<'a>(&'a Procs);

impl Spawning<'_> {
    /// The events of process ID, from its first.
    fn claim(&self, id: u64) -> Option<Receiver<Event>> {
        let mut guard = lock(&self.0.0);
        let table = guard.as_mut()?;
        let Some(queue) = table.queues.get_mut(&id) else {
            let (tx, rx) = unbounded();
            table.queues.insert(id, Queue { tx: Some(tx), unclaimed: None });
            return Some(rx);
        };
        let rx = queue.unclaimed.take();
        if queue.tx.is_none() {
            table.queues.remove(&id);
        }
        rx
    }
}

impl Drop for Spawning<'_> {
    fn drop(&mut self) {
        let mut guard = lock(&self.0.0);
        let Some(table) = guard.as_mut() else { return };
        table.spawning -= 1;
        if table.spawning == 0 {
            table.queues.retain(|_, queue| queue.unclaimed.is_none());
        }
    }
}

/// Where a process's output goes. A pipe whose reader left takes no more.
struct Sink {
    stdout: Option<File>,
    stderr: Option<File>,
}

impl Sink {
    fn write(&mut self, stderr: bool, data: &[u8]) {
        let target = if stderr && self.stderr.is_some() { &mut self.stderr } else { &mut self.stdout };
        if target.as_mut().is_some_and(|file| file.write_all(data).is_err()) {
            *target = None;
        }
    }

    /// Write EVENTS out until the process exits or its connection ends, and
    /// say which through EXIT before the pipes close: the VM asks as soon as
    /// it sees end of file. WROTE hears how much left the queue.
    fn drain(mut self, events: &Receiver<Event>, exit: &OnceLock<Exit>, mut wrote: impl FnMut(usize)) {
        let mut end = Exit::Lost;
        while let Ok(event) = events.recv() {
            match event {
                Event::ProcOutput { stderr, data, .. } => {
                    self.write(stderr, &data);
                    wrote(data.len());
                }
                Event::ProcExit { exit_code: Some(code), .. } => end = Exit::Code(code),
                Event::ProcExit { signal: Some(signal), .. } => end = Exit::Signal(signal),
                _ => {}
            }
        }
        let _ = exit.set(end);
    }
}

type Pipe = (OwnedFd, OwnedFd);

fn pipe() -> Result<Pipe, RpcError> {
    crate::sys::pipe(false).map_err(|e| RpcError::from_io(&e))
}

impl RemoteConn {
    /// Start LAUNCH on this connection, bridged to local pipes.
    pub fn spawn_process(self: &Arc<Self>, launch: Launch, quit: &mut Quit<'_>) -> Result<RemoteProcBridge, RpcError> {
        start(self, launch, quit)
    }
}

fn start(conn: &Arc<RemoteConn>, launch: Launch, quit: &mut Quit<'_>) -> Result<RemoteProcBridge, RpcError> {
    let Launch { program, args, cwd, env, pty, separate_stderr } = launch;
    let (stdout_read, stdout) = pipe()?;
    let (stdin_read, stdin_write) = pipe()?;
    let (stderr_read, stderr) = if separate_stderr { pipe().map(|(r, w)| (Some(r), Some(w)))? } else { (None, None) };
    let sink = Sink { stdout: Some(stdout.into()), stderr: stderr.map(File::from) };

    let spawning = conn.live.procs.spawning().ok_or_else(conn::closed)?;
    let (id, remote_pid, tty_name) =
        match conn.ask(Request::ProcSpawn { program, args, cwd, env, pty, separate_stderr }, quit)? {
            Response::ProcSpawned { proc_id, pid, tty_name } => (proc_id, pid, tty_name),
            other => return Err(RpcError::new(ErrorCode::Io, format!("unexpected spawn reply: {other:?}"))),
        };
    let process = RemoteProcess { id, conn: Arc::downgrade(conn), exit: Arc::default() };
    let events = spawning.claim(id).ok_or_else(conn::closed)?;
    move_output(&process, sink, events)
        .and_then(|()| move_input(Arc::clone(conn), id, stdin_read.into()))
        .inspect_err(|_| {
            let _ = process.signal(rustix::process::Signal::KILL.as_raw());
        })?;
    Ok(RemoteProcBridge { process, remote_pid, tty_name, stdout_read, stdin_write, stderr_read })
}

/// Drain PROCESS's EVENTS into SINK, acknowledging a quarter window at a time.
fn move_output(process: &RemoteProcess, sink: Sink, events: Receiver<Event>) -> Result<(), RpcError> {
    let RemoteProcess { id, conn, exit } = process.clone();
    conn::spawn("romacs-rpout", move || {
        let mut owed = 0;
        sink.drain(&events, &exit, |bytes| {
            owed += bytes;
            if owed >= PROC_WINDOW / 4
                && let Some(conn) = conn.upgrade()
            {
                let _ = conn.fire_and_forget(Request::ProcAck { proc_id: id, bytes: owed as u64 });
                owed = 0;
            }
        });
    })
}

/// Send what arrives on INPUT to process ID until end of file. The agent
/// answers a chunk once the process took it, and at most `INPUT_CHUNKS`
/// wait, so a process that reads nothing fills INPUT as it would a pipe.
/// Input it refuses closes INPUT, whose writer then learns as it would there.
fn move_input(conn: Arc<RemoteConn>, id: u64, mut input: File) -> Result<(), RpcError> {
    conn::spawn("romacs-rpin", move || {
        let mut unanswered: VecDeque<Receiver<Response>> = VecDeque::new();
        let mut chunk = vec![0; INPUT_CHUNK];
        loop {
            let Ok(size) = input.read(&mut chunk) else { return };
            let op = Request::ProcInput { proc_id: id, data: chunk[..size].to_vec(), eof: size == 0 };
            let Ok(answer) = conn.start(op) else { return };
            if size == 0 {
                return;
            }
            unanswered.push_back(answer);
            while let Some(answer) = unanswered.front() {
                let answer = if unanswered.len() < INPUT_CHUNKS && answer.is_empty() {
                    break;
                } else {
                    answer.recv()
                };
                if !matches!(answer, Ok(Response::Ok)) {
                    return;
                }
                unanswered.pop_front();
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::thread;

    fn output(data: &[u8]) -> Event {
        Event::ProcOutput { proc_id: 1, stderr: false, data: data.to_vec() }
    }

    fn exit(code: i32) -> Event {
        Event::ProcExit { proc_id: 1, exit_code: Some(code), signal: None }
    }

    /// Drain EVENTS to a pipe; return its read end and the exit.
    fn drain(events: Receiver<Event>) -> (File, Arc<OnceLock<Exit>>) {
        let (read, write) = pipe().unwrap();
        let exit = Arc::<OnceLock<Exit>>::default();
        let end = Arc::clone(&exit);
        thread::spawn(move || Sink { stdout: Some(write.into()), stderr: None }.drain(&events, &end, |_| {}));
        (read.into(), exit)
    }

    fn text(mut read: File) -> String {
        let mut text = String::new();
        read.read_to_string(&mut text).unwrap();
        text
    }

    #[test]
    fn output_and_exit_before_the_claim_reach_its_pipe_and_close_it() {
        let procs = Procs::default();
        let spawning = procs.spawning().unwrap();
        for event in [output(b"40 120\n"), output(b"PTY_OK\n"), exit(7)] {
            assert_eq!(procs.deliver(event), None);
        }
        let (read, end) = drain(spawning.claim(1).unwrap());
        assert_eq!(text(read), "40 120\nPTY_OK\n", "every early output, in order, then end of file");
        assert_eq!(end.get(), Some(&Exit::Code(7)));
        assert!(lock(&procs.0).as_ref().unwrap().queues.is_empty());
    }

    #[test]
    fn output_beyond_a_pipe_blocks_no_delivery_and_keeps_its_order() {
        let procs = Procs::default();
        let spawning = procs.spawning().unwrap();
        let chunk = 16 * 1024;
        for _ in 0..64 {
            procs.deliver(output(&vec![b'x'; chunk]));
        }
        let (mut read, end) = drain(spawning.claim(1).unwrap());
        // Nobody reads the pipe yet, and each delivery still returns.
        for _ in 0..64 {
            procs.deliver(output(&vec![b'y'; chunk]));
        }
        procs.deliver(output(b"tail"));
        procs.deliver(exit(3));
        assert_eq!(end.get(), None, "the exit follows the output");
        let mut bytes = Vec::new();
        read.read_to_end(&mut bytes).unwrap();
        assert_eq!(bytes.len(), 128 * chunk + 4);
        assert!(bytes[..64 * chunk].iter().all(|&b| b == b'x'));
        assert!(bytes.ends_with(b"ytail"), "output after the claim follows the early output");
        assert_eq!(end.get(), Some(&Exit::Code(3)));
    }

    #[test]
    fn failed_spawns_leave_no_buffer_for_late_events() {
        let procs = Procs::default();
        let spawning = procs.spawning().unwrap();
        procs.deliver(output(b"early"));
        drop(spawning);
        assert_eq!(procs.deliver(output(b"late")), Some(output(b"late")));
        assert!(lock(&procs.0).as_ref().unwrap().queues.is_empty());
    }

    #[test]
    fn a_lost_connection_ends_its_processes_after_their_output() {
        let procs = Procs::default();
        let events = procs.spawning().unwrap().claim(1).unwrap();
        procs.deliver(output(b"live"));
        procs.close();
        let (read, end) = drain(events);
        assert_eq!(text(read), "live");
        assert_eq!(end.get(), Some(&Exit::Lost));
        assert!(procs.spawning().is_none());
    }
}
