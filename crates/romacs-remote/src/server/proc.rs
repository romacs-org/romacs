//! Multiplexed remote process execution (`Exec`) and long-lived async
//! processes/PTYs (`ProcSpawn`, `ProcInput`, `ProcResize`, `ProcSignal`).
use std::collections::HashMap;
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::{AsFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::thread;

use crossbeam_channel::{Sender, unbounded};
use romacs_keeper::spawn::{self, End, Pidfd, Spec};
use romacs_remote_proto::msg::{ErrorCode, Event, ExecResult, Frame, PROC_WINDOW, Response, RpcError};
use rustix::termios::{Winsize, tcsetwinsize};

use crate::child_end::ChildEnd;
use crate::lock;

struct ManagedProc {
    pid: i32,
    pidfd: Pidfd,
    pty_master: Option<OwnedFd>,
    input: Sender<Input>,
    window: Arc<Window>,
}

/// One `ProcInput`, and the call to answer once the process took it.
struct Input {
    id: u64,
    data: Vec<u8>,
    eof: bool,
}

/// How much of a process's output the client has yet to acknowledge. Its
/// pumps stop reading at `PROC_WINDOW`, so neither the session's queue nor
/// the client's grows past that, and the process waits on its own pipe.
struct Window {
    owed: Mutex<Option<usize>>,
    changed: Condvar,
}

impl Window {
    fn new() -> Self {
        Self { owed: Mutex::new(Some(0)), changed: Condvar::new() }
    }

    /// Wait for room. False once nobody will make any.
    fn wait(&self) -> bool {
        let full = |owed: &mut Option<usize>| owed.is_some_and(|bytes| bytes >= PROC_WINDOW);
        self.changed.wait_while(lock(&self.owed), full).unwrap_or_else(PoisonError::into_inner).is_some()
    }

    fn sent(&self, bytes: usize) {
        if let Some(owed) = lock(&self.owed).as_mut() {
            *owed += bytes;
        }
    }

    fn acknowledged(&self, bytes: u64) {
        if let Some(owed) = lock(&self.owed).as_mut() {
            *owed = owed.saturating_sub(usize::try_from(bytes).unwrap_or(usize::MAX));
        }
        self.changed.notify_all();
    }

    fn close(&self) {
        *lock(&self.owed) = None;
        self.changed.notify_all();
    }
}

/// The processes of one session, each named by the call that started it.
pub struct ProcManager {
    procs: Arc<Mutex<HashMap<u64, ManagedProc>>>,
    tx: Sender<Frame>,
}

impl ProcManager {
    pub fn new(tx: Sender<Frame>) -> Self {
        Self { procs: Arc::new(Mutex::new(HashMap::new())), tx }
    }

    pub fn spawn_async(
        &self,
        proc_id: u64,
        program: &str,
        args: &[String],
        cwd: &str,
        env: &[(String, String)],
        pty: Option<(u16, u16)>,
        separate_stderr: bool,
    ) -> Result<Response, RpcError> {
        let spec = child_spec(program, args, cwd, env, pty)?;
        let mut child = spawn::spawn(&spec).map_err(|e| RpcError::from_io(&e))?;
        let pid = child.pid;

        let (stdin, pty_master, readers) = split_child_fds(&mut child.fds, pty.is_some(), separate_stderr)?;
        let tty_name = pty_master.as_ref().and_then(pts_name);
        let window = Arc::new(Window::new());
        let input = spawn_input_writer(proc_id, stdin, pty.is_some(), self.tx.clone());
        let managed = ManagedProc { pid, pidfd: child.pidfd, pty_master, input, window: Arc::clone(&window) };
        lock(&self.procs).insert(proc_id, managed);

        spawn_io_pumps(proc_id, readers, &window, Arc::clone(&self.procs), self.tx.clone());
        Ok(Response::ProcSpawned { pid: pid.cast_unsigned(), tty_name })
    }

    /// Queue DATA, then end of file if EOF, for the process, whose own writer
    /// answers call ID. The client leaves few unanswered, so the queue stays
    /// short, and a process that reads nothing holds up nobody else.
    pub fn send_input(&self, id: u64, proc_id: u64, data: Vec<u8>, eof: bool) {
        let input = lock(&self.procs).get(&proc_id).map(|proc_entry| proc_entry.input.clone());
        let queued = input.is_some_and(|input| input.send(Input { id, data, eof }).is_ok());
        if !queued {
            let error = RpcError::new(ErrorCode::NotFound, format!("Remote process {proc_id} takes no input"));
            let _ = self.tx.send(Frame::Response { id, res: Response::Error(error) });
        }
    }

    /// The client has room for BYTES more of the process's output.
    pub fn acknowledge(&self, proc_id: u64, bytes: u64) {
        if let Some(proc_entry) = lock(&self.procs).get(&proc_id) {
            proc_entry.window.acknowledged(bytes);
        }
    }

    pub fn resize(&self, proc_id: u64, cols: u16, rows: u16) -> Result<Response, RpcError> {
        let guard = lock(&self.procs);
        let Some(proc_entry) = guard.get(&proc_id) else {
            return Err(RpcError::new(ErrorCode::NotFound, format!("Unknown remote process {proc_id}")));
        };
        if let Some(ref master) = proc_entry.pty_master {
            let ws = Winsize { ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0 };
            let _ = tcsetwinsize(master.as_fd(), ws);
        }
        Ok(Response::Ok)
    }

    pub fn signal(&self, proc_id: u64, sig: i32) -> Response {
        if let Some(proc_entry) = lock(&self.procs).get(&proc_id) {
            let _ = spawn::signal(&proc_entry.pidfd, Some(proc_entry.pid), sig);
        }
        Response::Ok
    }

    /// Kill process `PROC_ID`, if there is one: its caller gave up before the
    /// answer, so nobody will take its output.
    pub fn abandon(&self, proc_id: u64) {
        if let Some(proc_entry) = lock(&self.procs).get(&proc_id) {
            // The signal first: the closed window drops the pipe it writes to.
            let _ = spawn::signal(&proc_entry.pidfd, Some(proc_entry.pid), 9);
            proc_entry.window.close();
        }
    }

    /// The session ended: stop every process, and the pumps that would wait
    /// for its client.
    pub fn kill_all(&self) {
        for proc_entry in lock(&self.procs).values() {
            let _ = spawn::signal(&proc_entry.pidfd, Some(proc_entry.pid), 15);
            proc_entry.window.close();
        }
    }
}

/// Write what is queued for process `PROC_ID` to STDIN on a thread of its own,
/// until the process is forgotten. End of file or a failed write closes
/// STDIN, and what comes after is answered with an error, as its caller
/// waits. A PTY gets its end-of-file character and stays open.
fn spawn_input_writer(proc_id: u64, stdin: File, is_pty: bool, tx: Sender<Frame>) -> Sender<Input> {
    let (input, queue) = unbounded::<Input>();
    // Without the thread the queue has no reader, and input is refused.
    let _ = thread::Builder::new().name(format!("romacs-rpin-{proc_id}")).spawn(move || {
        let mut stdin = Some(stdin);
        for Input { id, mut data, eof } in queue {
            if eof && is_pty {
                data.push(0x04);
            }
            let closed = || Err(std::io::ErrorKind::BrokenPipe.into());
            let written = stdin.as_mut().map_or_else(closed, |stdin| stdin.write_all(&data));
            if written.is_err() || (eof && !is_pty) {
                stdin = None;
            }
            let res = written.map_or_else(|e| Response::Error(RpcError::from_io(&e)), |()| Response::Ok);
            let _ = tx.send(Frame::Response { id, res });
        }
    });
    input
}

/// A session-leading child on a fresh PTY: its pid, pidfd and master.
pub(super) struct PtyChild {
    pub pid: i32,
    pub pidfd: Pidfd,
    pub master: OwnedFd,
}

/// Spawn PROGRAM on a new PTY of SIZE (cols, rows) in its own session.
pub(super) fn spawn_pty(
    program: &str,
    args: &[String],
    cwd: &str,
    env: &[(String, String)],
    size: (u16, u16),
) -> Result<PtyChild, RpcError> {
    let spec = child_spec(program, args, cwd, env, Some(size))?;
    let mut child = spawn::spawn(&spec).map_err(|e| RpcError::from_io(&e))?;
    let master = child.fds.pop().ok_or_else(|| RpcError::new(ErrorCode::Io, "Missing PTY master fd"))?;
    Ok(PtyChild { pid: child.pid, pidfd: child.pidfd, master })
}

fn child_spec(
    program: &str,
    args: &[String],
    cwd: &str,
    env: &[(String, String)],
    pty: Option<(u16, u16)>,
) -> Result<Spec, RpcError> {
    let resolved = resolve_program(program)?;
    let fds = if pty.is_some() {
        vec![(0, End::Pty), (1, End::Pty), (2, End::Pty)]
    } else {
        vec![(0, End::Reads), (1, End::Writes), (2, End::Writes)]
    };
    Ok(Spec {
        argv: build_argv(&resolved, args),
        env: merged_env(std::env::vars_os(), env),
        cwd: cwd.as_bytes().to_vec(),
        umask: crate::sys::umask(),
        limits: Vec::new(),
        sigmask: 0,
        setsid: true,
        fds,
        pty_size: pty.unwrap_or((80, 24)),
    })
}

type ReaderStream = (File, bool);
type SplitFds = (File, Option<OwnedFd>, Vec<ReaderStream>);

fn split_child_fds(
    fds: &mut Vec<OwnedFd>,
    is_pty: bool,
    separate_stderr: bool,
) -> Result<SplitFds, RpcError> {
    if is_pty {
        let master = fds.pop().ok_or_else(|| RpcError::new(ErrorCode::Io, "Missing PTY master fd"))?;
        let reader_fd = master.try_clone().map_err(|e| RpcError::from_io(&e))?;
        let writer_fd = master.try_clone().map_err(|e| RpcError::from_io(&e))?;
        return Ok((File::from(writer_fd), Some(master), vec![(File::from(reader_fd), false)]));
    }
    let mut drain = fds.drain(..);
    let stdin_fd = drain.next().ok_or_else(|| RpcError::new(ErrorCode::Io, "Missing stdin fd"))?;
    let stdout_fd = drain.next().ok_or_else(|| RpcError::new(ErrorCode::Io, "Missing stdout fd"))?;
    let stderr_fd = drain.next();
    let mut readers = vec![(File::from(stdout_fd), false)];
    if let Some(err_fd) = stderr_fd {
        readers.push((File::from(err_fd), separate_stderr));
    }
    Ok((File::from(stdin_fd), None, readers))
}

/// Send what FILE yields as process `PROC_ID`'s output, as fast as WINDOW lets.
fn pump(proc_id: u64, mut file: File, stderr: bool, window: &Window, tx: &Sender<Frame>) {
    let mut buf = [0u8; 16_384];
    while window.wait() {
        let n = match file.read(&mut buf) {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        window.sent(n);
        let output = Event::ProcOutput { proc_id, stderr, data: buf[..n].to_vec() };
        if tx.send(Frame::Event(output)).is_err() {
            break;
        }
    }
}

fn spawn_io_pumps(
    proc_id: u64,
    readers: Vec<ReaderStream>,
    window: &Arc<Window>,
    procs: Arc<Mutex<HashMap<u64, ManagedProc>>>,
    tx: Sender<Frame>,
) {
    let handles: Vec<_> = readers
        .into_iter()
        .map(|(file, is_stderr)| {
            let (window, tx) = (Arc::clone(window), tx.clone());
            thread::Builder::new()
                .name(format!("romacs-rproc-{proc_id}"))
                .spawn(move || pump(proc_id, file, is_stderr, &window, &tx))
                .ok()
        })
        .collect();

    let _ = thread::Builder::new()
        .name(format!("romacs-rreap-{proc_id}"))
        .spawn(move || {
            for handle in handles.into_iter().flatten() {
                let _ = handle.join();
            }
            let (exit_code, signal) = wait_and_remove(proc_id, &procs).to_wire();
            let _ = tx.send(Frame::Event(Event::ProcExit { proc_id, exit_code, signal }));
        });
}

fn wait_and_remove(proc_id: u64, procs: &Mutex<HashMap<u64, ManagedProc>>) -> ChildEnd {
    loop {
        let poll_fd = {
            let mut guard = procs.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let Some(entry) = guard.get(&proc_id) else {
                return ChildEnd::Unknown;
            };
            if let Some(end) = spawn::wait(&entry.pidfd).and_then(ChildEnd::of) {
                guard.remove(&proc_id);
                return end;
            }
            entry.pidfd.try_clone().ok()
        };
        if let Some(fd) = poll_fd {
            let mut pfds = [rustix::event::PollFd::new(&fd, rustix::event::PollFlags::IN)];
            let timeout = rustix::event::Timespec { tv_sec: 0, tv_nsec: 25_000_000 };
            let _ = rustix::event::poll(&mut pfds, Some(&timeout));
        } else {
            return ChildEnd::Unknown;
        }
    }
}

/// Run a synchronous remote command (`process-file`) via `vfork` + kernel
/// `pidfd` with zero sleep latency and instant `cancelled` support.
pub fn exec_sync(
    program: &str,
    args: &[String],
    cwd: &str,
    env: &[(String, String)],
    stdin_bytes: Option<&[u8]>,
    capture_stdout: bool,
    capture_stderr: bool,
    cancelled: &AtomicBool,
) -> Result<Response, RpcError> {
    let resolved = resolve_program(program)?;
    let mut cmd = Command::new(&resolved);
    cmd.args(args)
        .current_dir(cwd)
        .stdin(if stdin_bytes.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(if capture_stdout { Stdio::piped() } else { Stdio::null() })
        .stderr(if capture_stderr { Stdio::piped() } else { Stdio::null() });
    for (k, v) in env {
        cmd.env(k, v);
    }
    let mut child = cmd.spawn().map_err(|e| RpcError::from_io(&e))?;
    let pidfd = i32::try_from(child.id()).ok().and_then(|pid| Pidfd::open(pid).ok());
    if let Some(bytes) = stdin_bytes
        && let Some(mut stdin) = child.stdin.take()
    {
        let owned = bytes.to_vec();
        thread::spawn(move || {
            let _ = stdin.write_all(&owned);
        });
    }
    let out_fd = child.stdout.take().map(OwnedFd::from);
    let err_fd = child.stderr.take().map(OwnedFd::from);
    collect_and_wait(&mut child, pidfd.as_ref(), out_fd, err_fd, cancelled).map(Response::Exec)
}

fn drain_pipe_nonblock(fd: &OwnedFd, out: &mut Vec<u8>) -> bool {
    let mut tmp = [0u8; 8192];
    loop {
        match rustix::io::read(fd, &mut tmp) {
            Ok(0) => return true,
            Ok(n) => out.extend_from_slice(&tmp[..n]),
            Err(rustix::io::Errno::AGAIN | rustix::io::Errno::INTR) => return false,
            Err(_) => return true,
        }
    }
}

fn set_nonblock(fd: Option<&OwnedFd>) {
    if let Some(f) = fd {
        let _ = rustix::io::ioctl_fionbio(f, true);
    }
}

fn collect_and_wait(
    child: &mut Child,
    pidfd: Option<&Pidfd>,
    mut out_fd: Option<OwnedFd>,
    mut err_fd: Option<OwnedFd>,
    cancelled: &AtomicBool,
) -> Result<ExecResult, RpcError> {
    set_nonblock(out_fd.as_ref());
    set_nonblock(err_fd.as_ref());
    let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
    let mut exit = None;
    loop {
        if cancelled.load(Ordering::Relaxed) {
            let _ = child.kill();
            let _ = child.wait();
            return Err(RpcError::new(ErrorCode::Cancelled, "Remote command cancelled"));
        }
        if exit.is_none()
            && let Ok(Some(status)) = child.try_wait()
        {
            exit = Some(ChildEnd::from(status));
        }
        if let Some(ref f) = out_fd
            && drain_pipe_nonblock(f, &mut stdout)
        {
            out_fd = None;
        }
        if let Some(ref f) = err_fd
            && drain_pipe_nonblock(f, &mut stderr)
        {
            err_fd = None;
        }
        if let Some(end) = exit
            && out_fd.is_none()
            && err_fd.is_none()
        {
            let (exit_code, signal) = end.to_wire();
            return Ok(ExecResult { exit_code, signal, stdout, stderr });
        }
        poll_exec_fds(if exit.is_none() { pidfd } else { None }, out_fd.as_ref(), err_fd.as_ref());
    }
}

fn poll_exec_fds(pidfd: Option<&Pidfd>, out_fd: Option<&OwnedFd>, err_fd: Option<&OwnedFd>) {
    let mut pfds = Vec::with_capacity(3);
    if let Some(p) = pidfd {
        pfds.push(rustix::event::PollFd::new(p, rustix::event::PollFlags::IN));
    }
    if let Some(f) = out_fd {
        pfds.push(rustix::event::PollFd::new(f, rustix::event::PollFlags::IN));
    }
    if let Some(f) = err_fd {
        pfds.push(rustix::event::PollFd::new(f, rustix::event::PollFlags::IN));
    }
    if !pfds.is_empty() {
        let timeout = rustix::event::Timespec { tv_sec: 0, tv_nsec: 20_000_000 };
        let _ = rustix::event::poll(&mut pfds, Some(&timeout));
    }
}

fn resolve_program(program: &str) -> Result<PathBuf, RpcError> {
    find_program(program, std::env::var_os("PATH").as_deref())
}

/// PROGRAM itself if it is a path, else the first executable file of that name
/// in `SEARCH_PATH`, looked up each time as files come and go under a daemon.
fn find_program(program: &str, search_path: Option<&OsStr>) -> Result<PathBuf, RpcError> {
    if program.contains('/') {
        return Ok(PathBuf::from(program));
    }
    if let Some(search_path) = search_path {
        for dir in std::env::split_paths(search_path) {
            let cand = dir.join(program);
            if cand.is_file() && super::fs::access_path(&cand, 1) {
                return Ok(cand);
            }
        }
    }
    Err(RpcError::new(ErrorCode::NotFound, format!("Program not found in remote PATH: {program}")))
}

fn build_argv(resolved: &Path, args: &[String]) -> Vec<Vec<u8>> {
    let mut argv = Vec::with_capacity(args.len() + 1);
    argv.push(resolved.as_os_str().as_bytes().to_vec());
    for a in args {
        argv.push(a.as_bytes().to_vec());
    }
    argv
}

/// The `NAME=value` entries of a child: BASE with EXTRA over it, the last of a
/// repeated name winning. Names and values stay the bytes they were.
fn merged_env(base: impl Iterator<Item = (OsString, OsString)>, extra: &[(String, String)]) -> Vec<Vec<u8>> {
    let extra = extra.iter().map(|(name, value)| (name.into(), value.into()));
    let merged: HashMap<OsString, OsString> = base.chain(extra).collect();
    merged.iter().map(|(name, value)| [name.as_bytes(), b"=", value.as_bytes()].concat()).collect()
}

fn pts_name(master: &OwnedFd) -> Option<String> {
    rustix::pty::ptsname(master.as_fd(), Vec::new())
        .ok()
        .and_then(|c| c.into_string().ok())
}

#[cfg(test)]
mod tests {
    use std::ffi::OsString;
    use std::fs;
    use std::os::unix::ffi::OsStringExt;
    use std::os::unix::fs::PermissionsExt;
    use std::path::{Path, PathBuf};

    use super::{ErrorCode, find_program, merged_env};

    #[test]
    fn child_environment_preserves_native_bytes_and_overrides() {
        let native = [(&b"K\xff"[..], &b"v\xfe"[..]), (b"TERM", b"\xfd"), (b"HOME", b"/h")];
        let child = |extra: &[(&str, &str)]| {
            let base = native.iter().map(|(k, v)| (OsString::from_vec(k.to_vec()), OsString::from_vec(v.to_vec())));
            let extra: Vec<_> = extra.iter().map(|&(k, v)| (k.to_owned(), v.to_owned())).collect();
            let mut entries = merged_env(base, &extra);
            entries.sort();
            entries
        };
        assert_eq!(child(&[]), [&b"HOME=/h"[..], b"K\xff=v\xfe", b"TERM=\xfd"]);
        assert_eq!(
            child(&[("TERM", "dumb"), ("NEW", "1"), ("TERM", "xterm")]),
            [&b"HOME=/h"[..], b"K\xff=v\xfe", b"NEW=1", b"TERM=xterm"]
        );
    }

    #[test]
    fn program_lookup_observes_path_order_changes() {
        let (first, second) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let search_path = std::env::join_paths([first.path(), second.path()]).unwrap();
        let find = |program: &str| find_program(program, Some(&search_path)).map_err(|e| e.code);
        let (early, late) = (first.path().join("tool"), second.path().join("tool"));
        let install = |path: &Path, mode| {
            fs::write(path, "").unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
        };
        install(&late, 0o755);
        assert_eq!(find("tool"), Ok(late.clone()));
        install(&early, 0o644);
        assert_eq!(find("tool"), Ok(late.clone()), "a file nobody may execute is no program");
        install(&early, 0o755);
        assert_eq!(find("tool"), Ok(early.clone()));
        fs::remove_file(&early).unwrap();
        assert_eq!(find("tool"), Ok(late.clone()));
        fs::remove_file(&late).unwrap();
        assert_eq!(find("tool"), Err(ErrorCode::NotFound));
        assert_eq!(find("./tool"), Ok(PathBuf::from("./tool")), "a path is taken as it is");
    }
}
