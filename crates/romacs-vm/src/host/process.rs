//! Process facts, user database, machine identity, child spawning, pipes,
//! ptys, termination signals and external call guards.
use serde_json::{Value as Json, json};
use std::ffi::{CStr, OsStr};
use std::io;
use std::os::fd::OwnedFd;
use std::os::unix::ffi::OsStrExt;
use std::path::PathBuf;
use std::process::Command;

use super::blocking::blocking;
use super::env::LAUNCH_MARKERS;
#[cfg(target_os = "linux")]
use super::fs::read_to_string;
use super::record::{
    Fact, building, capturing, encoded, errno, gate, host_fact, is_baked_system_name, p_read, path_json, pinned_pid, record,
};
use super::sys::{self, Passwd};
use super::os;

// Process facts.

type DiagnosticWriter = fn(&[u8]);
static EMERGENCY: std::sync::OnceLock<DiagnosticWriter> = std::sync::OnceLock::new();

/// Fatal cleanup cannot wait for a launcher to drain its stderr pipe.
/// The host installs this writer only when the process is ending.
// HOST(pure): process-local callback, no host access
pub fn set_emergency_writer(write: DiagnosticWriter) {
    let _ = EMERGENCY.set(write);
}

/// The process's last-resort diagnostic sink, if shutdown requires one.
// HOST(pure): process-local callback, no host access
pub fn emergency_writer() -> Option<DiagnosticWriter> { EMERGENCY.get().copied() }

/// Write TAG and VALUE to stderr as one line in one write: `TAG: {...}`,
/// the event lines launchers and harnesses parse (`romacs-world`,
/// `romacs-error`). `eprintln!("{}", value)` hands serde's pieces to
/// unbuffered stderr a write apiece, so another thread's output (a graphics
/// driver's warning) could land inside the line.
// HOST(escape): a line on stderr, which launchers parse: a send
pub fn event_line(tag: &str, value: &Json) {
    let mut line = format!("{tag}: ").into_bytes();
    let _ = serde_json::to_writer(&mut line, value);
    line.push(b'\n');
    if let Some(write) = emergency_writer() { return write(&line); }
    let _ = io::Write::write_all(&mut io::stderr().lock(), &line);
}

/// Return the working directory of the current process.
///
/// # Errors
/// Propagates errors locating the working directory, including when it has been
/// removed.
// HOST(pure): a process, user or system query
pub fn current_dir() -> io::Result<PathBuf> {
    if building() {
        p_read(Fact::CurrentDir, "working directory");
    }
    crate::host_calls::counted("cwd", std::env::current_dir)
}

/// Return the path to the running executable.
///
/// # Errors
/// Returns the host error if it cannot determine the executable path.
// HOST(pure): a process, user or system query
pub fn current_exe() -> io::Result<PathBuf> {
    let result = crate::host_calls::counted("exe", std::env::current_exe);
    if building() {
        host_fact("exe", match &result { Ok(p) => path_json(p), Err(e) => errno(e) });
    }
    result
}

// HOST(pure): a process, user or system query
pub fn pid() -> u32 {
    if capturing() {
        p_read(Fact::Pid, "pid");
        return pinned_pid();
    }
    crate::host_calls::counted("pid", std::process::id)
}

// HOST(pure): a process, user or system query
#[must_use]
pub fn uid() -> u32 {
    let uid = rustix::process::getuid().as_raw();
    if building() {
        host_fact("uid", json!(uid));
    }
    uid
}

/// Die with PARENT: SIGTERM when the thread that started this process
/// (on macOS the process itself) ends, and exit now if PARENT is gone
/// already or its end cannot be learnt. A child of a session thread then
/// never outlives the session.
// HOST(escape): sets the kernel's death signal and may exit: a process attribute the host keeps
pub fn die_with_parent(parent: u32) {
    let armed = watch_parent(parent.cast_signed());
    if let Err(why) = bound_to(parent, armed, std::os::unix::process::parent_id()) {
        eprintln!("romacs: {why}");
        std::process::exit(1);
    }
}

/// Whether this process, whose parent is NOW, ends with PARENT: its end is
/// watched for (ARMED), and it had not come before that.
fn bound_to(parent: u32, armed: io::Result<()>, now: u32) -> Result<(), String> {
    armed.map_err(|why| format!("cannot watch the parent process {parent}: {why}"))?;
    if now == parent { Ok(()) } else { Err(format!("the parent process {parent} is gone")) }
}

/// Have SIGTERM sent to this process once its parent ends: the kernel's
/// death signal, which follows the thread that started this process. The
/// caller checks after this that PARENT is still its parent, and decides
/// what a failure means.
///
/// # Errors
/// The `prctl` error.
#[cfg(target_os = "linux")]
pub(super) fn watch_parent(_parent: i32) -> io::Result<()> {
    super::platform::parent_death_signal(rustix::process::Signal::TERM).map_err(os)
}

/// Linux's twin, where macOS has no death signal: a thread waits for PARENT,
/// the process itself, to end.
///
/// # Errors
/// PARENT cannot be watched, or the thread cannot start.
#[cfg(target_os = "macos")]
pub(super) fn watch_parent(parent: i32) -> io::Result<()> {
    when_ended(pidfd_open(parent), || { let _ = kill(pid().cast_signed(), libc::SIGTERM); })
}

/// Run THEN on a thread of its own once the process PIDFD names has ended;
/// an error when there is none, its registration having failed.
#[cfg(any(target_os = "macos", test))]
fn when_ended(pidfd: Option<OwnedFd>, then: impl FnOnce() + Send + 'static) -> io::Result<()> {
    use rustix::event::{PollFd, PollFlags, poll};
    let pidfd = pidfd.ok_or_else(|| io::Error::other("no descriptor for its end"))?;
    std::thread::Builder::new().name("romacs-parent".into()).spawn(move || {
        while poll(&mut [PollFd::new(&pidfd, PollFlags::IN)], None) == Err(rustix::io::Errno::INTR) {}
        then();
    }).map(drop)
}

/// Whether PID runs, neither a zombie nor dead, and is the process that
/// started at STARTED, when that was recorded (`romacs_keeper::process`).
// HOST(pure): a query of the kernel's process table
#[must_use]
pub fn process_alive(pid: u32, started: Option<u64>) -> bool {
    romacs_keeper::process::alive(pid, started)
}

/// Raise the soft descriptor limit a Mac session starts with: launchd gives
/// 256, which open files, their watches, shells and workers use up. 10240
/// is `OPEN_MAX`, what macOS lets a process ask for; children inherit it, as
/// a loop over every possible descriptor stays short at that. Linux's 1024
/// stays, for the children that still use select.
// HOST(escape): raises this process's descriptor limit, which its children inherit
pub fn raise_descriptor_limit() {
    if cfg!(target_os = "macos") {
        romacs_keeper::process::raise_descriptor_limit(Some(10_240));
    }
}

/// How many descriptors this process may open; `None` is no limit.
// HOST(pure): a query of this process's own limit
#[cfg(target_os = "macos")]
pub(crate) fn descriptor_limit() -> Option<u64> {
    rustix::process::getrlimit(rustix::process::Resource::Nofile).current
}

/// How far a background process steps back from the session.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Priority {
    /// Work nobody waits for, such as a background compile: the weakest
    /// CPU niceness and the idle I/O class.
    Idle,
    /// A worker isolate: work the session waits for, never ahead of it:
    /// niceness 10 and the lowest best-effort I/O level, so the session's
    /// evaluator and render threads always run first.
    Worker,
}

/// Lower this process to PRIORITY: called at the start of main, whose
/// threads and children inherit it. Best effort.
// HOST(escape): lowers this process's niceness and I/O class, which its children inherit: no inverse
pub fn lower_priority(priority: Priority) {
    let _ = rustix::process::setpriority_process(None, niceness(priority));
    sys::step_back(priority);
}

/// Lower the calling thread alone to PRIORITY. Best effort. Niceness is a
/// thread's on Linux and the whole process's on macOS, where a thread has a
/// quality of service instead.
// HOST(escape): lowers this thread's priority, which what it starts inherits: no inverse
pub fn lower_thread_priority(priority: Priority) {
    #[cfg(target_os = "linux")]
    lower_priority(priority);
    #[cfg(target_os = "macos")]
    sys::step_thread_back(priority);
}

fn niceness(priority: Priority) -> i32 {
    match priority {
        Priority::Idle => 19,
        Priority::Worker => 10,
    }
}

/// Name the calling thread NAME (the kernel keeps 15 bytes). On a
/// process's main thread that is the process's own name, the one `ps` and
/// `pgrep` show.
///
/// # Errors
/// A world build returns `EPERM`. An embedded NUL gives `InvalidInput`.
/// Otherwise propagates the thread name change error.
// HOST(escape): a name `ps` shows: others observe it
pub fn set_thread_name(name: &str) -> io::Result<()> {
    gate(|| "thread-name".into())?;
    let name = std::ffi::CString::new(name).map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e))?;
    sys::set_thread_name(&name)
}

// HOST(pure): a process, user or system query
#[must_use]
pub fn euid() -> u32 {
    let euid = rustix::process::geteuid().as_raw();
    if building() {
        host_fact("euid", json!(euid));
    }
    euid
}

// HOST(pure): a process, user or system query
#[must_use]
pub fn gid() -> u32 {
    let gid = rustix::process::getgid().as_raw();
    if building() {
        host_fact("gid", json!(gid));
    }
    gid
}

// HOST(pure): a process, user or system query
#[must_use]
pub fn egid() -> u32 {
    let egid = rustix::process::getegid().as_raw();
    if building() {
        host_fact("egid", json!(egid));
    }
    egid
}

// User database.

/// Look up UID using BUFFER bytes of scratch space for `getpwuid_r`.
///
/// # Errors
/// Returns `Err(0)` if no entry exists or the nonzero lookup status, including
/// `ERANGE` for a short buffer.
// HOST(block): an NSS lookup, which can wait on sssd or LDAP
pub fn user_by_uid(uid: u32, buffer: usize) -> Result<Passwd, i32> {
    let result = blocking("getpwuid", "block", || sys::passwd(Ok(uid), buffer));
    if building() {
        user_db(json!({"uid": uid}), &result);
    }
    result
}

/// Look up NAME using BUFFER bytes of scratch space for `getpwnam_r`.
///
/// # Errors
/// Returns `Err(0)` if no entry exists or the nonzero lookup status, including
/// `ERANGE` for a short buffer.
// HOST(block): an NSS lookup, which can wait on sssd or LDAP
pub fn user_by_name(name: &CStr, buffer: usize) -> Result<Passwd, i32> {
    let result = blocking("getpwnam", "block", || sys::passwd(Err(name), buffer));
    if building() {
        user_db(json!({"name": encoded(name.to_bytes())}), &result);
    }
    result
}

/// A user-database answer, recorded as a digest of the fields read.
fn user_db(key: Json, result: &Result<Passwd, i32>) {
    let result = match result {
        Ok(p) => Json::String(passwd_digest(p)),
        Err(status) => json!({"status": status}),
    };
    record("user-db", Json::from_iter([("key", key), ("result", result)]));
}

/// The recorded format ends each present field with NUL. An absent
/// field contributes a single 0xff, distinct from an empty field.
fn passwd_digest(entry: &Passwd) -> String {
    let uid = entry.uid.to_string();
    let mut bytes = Vec::new();
    for field in [Some(uid.as_bytes()), entry.name.as_deref(), Some(entry.gecos.as_slice()), entry.dir.as_deref()] {
        if let Some(field) = field {
            bytes.extend_from_slice(field);
            bytes.push(0);
        } else {
            bytes.push(0xff);
        }
    }
    crate::digest::sha256_hex(&bytes)
}

/// Look up the group name for GID with BUFFER bytes for `getgrgid_r`.
///
/// # Errors
/// Returns `Err(0)` for a missing group or name, or the nonzero lookup status,
/// including `ERANGE` for a short buffer.
// HOST(block): an NSS lookup, which can wait on sssd or LDAP
pub fn group_by_gid(gid: u32, buffer: usize) -> Result<Vec<u8>, i32> {
    let result = blocking("getgrgid", "block", || sys::group(Ok(gid), buffer)).and_then(|(name, _)| name.ok_or(0));
    if building() {
        let observed = match &result { Ok(name) => encoded(name), Err(status) => json!({"status": status}) };
        record("user-db", json!({"key": {"gid": gid}, "result": observed}));
    }
    result
}

/// Look up the group ID for NAME with BUFFER bytes for `getgrnam_r`.
///
/// # Errors
/// Returns `Err(0)` if no group exists or the nonzero lookup status, including
/// `ERANGE` for a short buffer.
// HOST(block): an NSS lookup, which can wait on sssd or LDAP
pub fn group_by_name(name: &CStr, buffer: usize) -> Result<u32, i32> {
    let result = blocking("getgrnam", "block", || sys::group(Err(name), buffer)).map(|(_, gid)| gid);
    if building() {
        let observed = match &result { Ok(gid) => json!(gid), Err(status) => json!({"status": status}) };
        record("user-db", json!({"key": {"group": encoded(name.to_bytes())}, "result": observed}));
    }
    result
}

/// The names getpwent (users) or getgrent (groups) walks the whole database
/// for, in its order, then endpwent or endgrent, as dired.c `Fsystem_users` and
/// `Fsystem_groups` do (so NSS sources count). The walk's cursor is the C
/// library's, shared by the process, so one walk runs at a time.
// HOST(block): walks the account database through NSS, which can wait on sssd or LDAP
pub fn account_names(groups: bool) -> Vec<Vec<u8>> {
    static WALK: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _walk = WALK.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let names = blocking("account-names", "block", || sys::account_names(groups));
    if building() {
        record("user-db", json!({"key": if groups { "groups" } else { "users" }, "result": crate::digest::sha256_hex(&names.join(&0))}));
    }
    names
}

// Machine.

/// The kernel nodename, which GNU's gethostname returns, read without an
/// unsafe syscall. HOSTNAME and DNS are not consulted.
///
/// # Errors
/// Returns the read or UTF-8 error from `/proc/sys/kernel/hostname`.
// HOST(pure): a process, user or system query
pub fn system_name() -> io::Result<String> {
    let result = super::platform::hostname();
    if building() {
        if is_baked_system_name() && capturing() {
            p_read(Fact::SystemName, "system-name");
        } else {
            host_fact("system-name", match &result { Ok(name) => json!(name), Err(e) => errno(e) });
        }
    }
    result
}

/// gnulib nproc's processor sets.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Processors {
    /// `NPROC_CURRENT`: those this process may run on.
    Current,
    /// The online processors.
    Online,
    /// `NPROC_ALL`: the configured processors.
    All,
}

/// A per-process fact (`Fact::Processors`): no world is keyed on it.
// HOST(pure): a process, user or system query
#[must_use]
pub fn processors(set: Processors) -> u64 {
    p_read(Fact::Processors, "processors");
    crate::host_calls::counted("processors", || count_processors(set))
}

fn count_processors(set: Processors) -> u64 {
    let name = match set {
        Processors::Current => {
            let count = super::platform::affinity_count().unwrap_or(0);
            if count > 0 { return u64::from(count); }
            libc::_SC_NPROCESSORS_ONLN
        }
        Processors::Online => libc::_SC_NPROCESSORS_ONLN,
        Processors::All => libc::_SC_NPROCESSORS_CONF,
    };
    u64::try_from(sys::sysconf(name)).ok().filter(|&n| n > 0).unwrap_or(1)
}

/// Close this process's standard stream FD (0, 1 or 2).
///
/// # Errors
/// A world build returns `EPERM`. Otherwise propagates the `close` error.
// HOST(escape): closes stdin, stdout or stderr: the reader sees its end
pub fn close_standard_stream(fd: i32) -> io::Result<()> {
    gate(|| format!("close standard stream {fd}"))?;
    sys::close(fd)
}

/// F with every signal blocked on this thread, so threads it starts leave
/// signals to the threads that handle them.
// HOST(pure): this thread's own signal mask, which no other party observes (rule 5), restored
// before it returns
pub fn with_signals_blocked<T>(f: impl FnOnce() -> T) -> T {
    sys::with_signals_blocked(f)
}

// Processes. A child, and every descriptor this process holds besides its
// standard streams, comes from a function here: the descriptor and child
// calls elsewhere (read, write, poll, fcntl, ioctl, the termios calls, fsync,
// close, waitpid, shutdown, accept) act only on what these returned.

/// Every child process the VM starts comes from a Command made here: a
/// world build refuses it, as an effect it cannot capture (`child`).
///
/// # Errors
/// Returns `EPERM` in a world build. The caller starts the command and receives
/// any spawn error.
// HOST(acquisition): the world build's guard on a child: the caller's `.spawn(`, `.output(` or
// `.status(` is classed too
pub fn command(program: impl AsRef<OsStr>) -> io::Result<Command> {
    gate(|| format!("run {}", String::from_utf8_lossy(program.as_ref().as_bytes())))?;
    Ok(child(program))
}

/// A Command for PROGRAM that inherits none of this process's launch
/// markers (`LAUNCH_MARKERS`): every child of this program starts from one,
/// through `command` when the VM starts it. A child that is to have a marker
/// sets it.
// HOST(pure): builds a Command in memory; the `.spawn(`, `.output(` or `.status(` at the caller
// starts the child
pub fn child(program: impl AsRef<OsStr>) -> Command {
    let mut command = Command::new(program);
    for marker in LAUNCH_MARKERS {
        command.env_remove(marker);
    }
    command
}

/// A child process, as GNU's `emacs_spawn` starts one (callproc.c): ARGV[0],
/// a file name with a slash, run with ARGV and ENV (each `NAME=VALUE`) in
/// DIR, FDS as its standard input, output and error, in a session of its
/// own, with SIGINT, SIGQUIT, SIGPROF and SIGPIPE at their defaults and no
/// signal blocked. `posix_spawn`: the child shares this process's memory
/// until it execs, where a fork would copy page tables whose size grows
/// with the heap. Each of FDS must be above 2, so no descriptor is
/// replaced before it is copied.
///
/// # Errors
/// A world build returns `EPERM`. An empty ARGV or embedded NUL gives `EINVAL`.
/// Otherwise returns the status from preparing or spawning the child.
// HOST(acquisition): starts a child process (a spawn)
pub fn spawn_child(argv: &[Vec<u8>], env: &[Vec<u8>], dir: &[u8], fds: [std::os::fd::RawFd; 3]) -> io::Result<i32> {
    use std::ffi::CString;
    gate(|| format!("run {}", String::from_utf8_lossy(argv.first().map_or(&[][..], Vec::as_slice))))?;
    let invalid = || io::Error::from_raw_os_error(libc::EINVAL);
    let strings = |list: &[Vec<u8>]| list.iter().map(|b| CString::new(b.as_slice())).collect::<Result<Vec<_>, _>>().map_err(|_| invalid());
    let (argv, env, dir) = (strings(argv)?, strings(env)?, CString::new(dir).map_err(|_| invalid())?);
    // It returns once the child has entered DIR and read its program: both may wait for a disk.
    blocking("spawn", "acquisition", || sys::spawn(&argv, &env, &dir, fds))
}

/// kill(2): SIGNAL to PID, a process group when negative. Signal 0 asks
/// only whether PID exists and may be signalled.
///
/// # Errors
/// A world build returns `EPERM`. Otherwise propagates `kill` errors, including
/// a missing target or denied permission.
// HOST(escape): a signal to a process
pub fn kill(pid: i32, signal: i32) -> io::Result<()> {
    gate(|| format!("signal {signal} to {pid}"))?;
    romacs_keeper::process::kill(pid, signal)
}

/// A pidfd for PID, readable once it exits: on macOS a kqueue watching
/// its exit (`romacs_keeper::spawn::Pidfd`).
// HOST(acquisition): a pidfd: a descriptor made
#[must_use]
pub fn pidfd_open(pid: i32) -> Option<OwnedFd> {
    gate(|| format!("pidfd {pid}")).ok()?;
    romacs_keeper::spawn::Pidfd::open(pid).ok().map(OwnedFd::from)
}

/// The process umask, from /proc/self/status (GNU reads it once at
/// startup, fileio.c realmask).
///
/// # Errors
/// Returns a read error or an error if `/proc/self/status` lacks a valid octal
/// mask.
#[cfg(target_os = "linux")]
// HOST(pure): a process, user or system query
pub fn umask() -> io::Result<u32> {
    let status = read_to_string("/proc/self/status")?;
    let mask = status.lines().find_map(|line| line.strip_prefix("Umask:")).and_then(|mask| u32::from_str_radix(mask.trim(), 8).ok())
        .ok_or_else(|| io::Error::other("no Umask in /proc/self/status"));
    crate::host_calls::counted("umask", || mask)
}

/// The process umask (GNU reads it once at startup, fileio.c realmask).
///
/// # Errors
/// Reading the cached mask on macOS cannot fail.
#[cfg(target_os = "macos")]
// HOST(pure): a process, user or system query
pub fn umask() -> io::Result<u32> {
    let mask = super::platform::umask();
    crate::host_calls::counted("umask", || mask)
}

/// umask(2): replace the process's file mode creation mask with MASK.
// HOST(escape): the umask (`set-default-file-modes`)
pub fn set_umask(mask: u32) {
    super::platform::set_umask(mask);
}

/// Name this process NAME (the kernel keeps 15 bytes): its thread-group
/// leader's name, the one `ps` and `pgrep` show, from any of its threads.
/// macOS names a process only by its executable, so there the name goes to
/// the calling thread, as samples and crash reports show it, at best.
///
/// # Errors
/// A world build returns `EPERM`. On Linux, propagates errors writing
/// `/proc/self/comm`.
// HOST(escape): a name `ps` shows: others observe it
pub fn set_process_name(name: &str) -> io::Result<()> {
    gate(|| "process-name".into())?;
    if cfg!(target_os = "linux") {
        std::fs::write("/proc/self/comm", name)
    } else {
        let _ = std::ffi::CString::new(name).map(|name| sys::set_thread_name(&name));
        Ok(())
    }
}

/// `emacs_pipe`: a close-on-exec pipe (read end, write end).
///
/// # Errors
/// A world build returns `EPERM`. Otherwise propagates the pipe creation error.
// HOST(acquisition): a pipe, socket pair, eventfd or pty: a descriptor made
pub fn pipe() -> io::Result<(OwnedFd, OwnedFd)> {
    gate(|| "pipe".into())?;
    super::platform::pipe(false).map_err(os)
}

/// The SIGTERM or SIGHUP noted and not yet taken, else 0.
static TERMINATION: std::sync::atomic::AtomicI32 = std::sync::atomic::AtomicI32::new(0);
/// The write end of the pipe the termination and user-signal handlers wake
/// `catch_termination_signals`'s thread with.
static TERMINATION_PIPE: std::sync::atomic::AtomicI32 = std::sync::atomic::AtomicI32::new(-1);

/// Async-signal-safe wake of the termination/user-signal reader thread.
pub(super) fn wake_termination_pipe() {
    let fd = TERMINATION_PIPE.load(std::sync::atomic::Ordering::SeqCst);
    if fd >= 0 { sys::wake(fd); }
}

/// Clear any inherited pending termination signal after a fork.
pub(super) fn clear_termination() {
    TERMINATION.store(0, std::sync::atomic::Ordering::SeqCst);
}

extern "C" fn note_termination(signal: libc::c_int) {
    use std::sync::atomic::Ordering;
    TERMINATION.store(signal, Ordering::SeqCst);
    // Only async-signal-safe calls here: the store and write(2).
    wake_termination_pipe();
}

/// sysdep.c `init_signals`'s SIGTERM and SIGHUP, for an embedder that ends
/// its session as emacs.c `terminate_due_to_signal` does, with `kill-emacs`:
/// the handler notes the signal and a thread of its own calls WAKE, which
/// a handler may not. `termination_signal` takes it.
///
/// # Errors
/// A world build returns `EPERM`. Otherwise propagates errors setting up the
/// wake pipe, reader thread or signal handlers. Earlier handlers remain
/// installed.
// HOST(acquisition): a wake pipe, its reader thread and the SIGTERM and SIGHUP handlers
pub fn catch_termination_signals(wake: std::sync::Arc<dyn Fn() + Send + Sync>) -> io::Result<()> {
    use std::os::fd::IntoRawFd;
    let (reader, writer) = pipe()?;
    // The handlers never block: a full pipe already holds a wake. A new
    // pipe's end has no other status flag to keep.
    rustix::fs::fcntl_setfl(&writer, rustix::fs::OFlags::NONBLOCK).map_err(os)?;
    TERMINATION_PIPE.store(writer.into_raw_fd(), std::sync::atomic::Ordering::SeqCst);
    std::thread::Builder::new().name("romacs-signals".into()).spawn(move || {
        let mut byte = [0u8];
        while rustix::io::read(&reader, &mut byte) == Ok(1) {
            wake();
        }
    })?;
    for signal in [libc::SIGTERM, libc::SIGHUP] {
        gate(|| format!("handle signal {signal}"))?;
        sys::catch_signal(signal, note_termination, libc::SA_RESTART)?;
    }
    Ok(())
}

/// The termination signal `catch_termination_signals' noted since the
/// last call, taken; `pending' only looks.
// HOST(take): takes a signal the host delivered: consumed, nonblocking
pub fn termination_signal(pending: bool) -> Option<i32> {
    use std::sync::atomic::Ordering;
    let signal = if pending { TERMINATION.load(Ordering::SeqCst) } else { TERMINATION.swap(0, Ordering::SeqCst) };
    (signal != 0).then_some(signal)
}

static GUI_MESSAGES: std::sync::OnceLock<Option<DiagnosticWriter>> = std::sync::OnceLock::new();

/// An interactive session logs echo-area messages only under diagnostics.
/// Bare VMs and batch keep writing directly to stderr.
// HOST(pure): process-local callback, no host access
pub fn set_gui_messages(writer: Option<DiagnosticWriter>) {
    let _ = GUI_MESSAGES.set(writer);
}

// HOST(pure): a process, user or system query
pub fn messages_to_stderr() -> bool {
    !matches!(GUI_MESSAGES.get(), Some(None))
}

// HOST(pure): process-local callback, no host access
pub(crate) fn message_writer() -> Option<DiagnosticWriter> {
    emergency_writer().or_else(|| GUI_MESSAGES.get().copied().flatten())
}

/// uname's release (editfns.c `init_editfns`).
// HOST(pure): a process, user or system query
#[must_use]
pub fn os_release() -> String {
    rustix::system::uname().release().to_string_lossy().into_owned()
}

/// sysconf (`_SC_ARG_MAX`) / 4, GNU's crude bytes to characters (callproc.c:2249).
// HOST(pure): a process, user or system query
#[must_use]
pub fn command_line_max() -> i64 {
    match sys::sysconf(libc::_SC_ARG_MAX) { n if n > 0 => n / 4, _ => 4096 }
}

/// The server this process is, as GNU's `--fg-daemon=NAME` is a daemon
/// (emacs.c `daemon_type`, `IS_DAEMON`): set once, at the command line,
/// for the whole process.
static DAEMON: std::sync::OnceLock<String> = std::sync::OnceLock::new();

// HOST(pure): a process-wide flag of this process: no host access
pub fn set_daemon(name: &str) {
    let _ = DAEMON.set(name.to_owned());
}

/// The name `daemonp` answers, while this process is a server.
// HOST(pure): a process, user or system query
pub fn daemon() -> Option<&'static str> {
    DAEMON.get().map(String::as_str)
}

/// A close-on-exec, nonblocking wakeup descriptor. Linux uses an eventfd
/// and macOS uses an unlinked FIFO.
///
/// # Errors
/// A world build returns `EPERM`. Otherwise propagates descriptor creation errors.
// HOST(acquisition): a pipe, socket pair, eventfd or pty: a descriptor made
pub fn eventfd() -> io::Result<OwnedFd> {
    gate(|| "eventfd".into())?;
    super::platform::wake_fd()
}

/// `allocate_pty` with `posix_openpt`: the master and the slave's name.
///
/// # Errors
/// A world build returns `EPERM`. Otherwise returns errors opening the master
/// or granting access to, unlocking or naming its slave.
// HOST(acquisition): a pipe, socket pair, eventfd or pty: a descriptor made
pub fn allocate_pty() -> io::Result<(OwnedFd, Vec<u8>)> {
    gate(|| "pty".into())?;
    let master = super::platform::openpt().map_err(os)?;
    rustix::pty::grantpt(&master).and_then(|()| rustix::pty::unlockpt(&master)).map_err(os)?;
    let name = rustix::pty::ptsname(&master, Vec::with_capacity(64)).map_err(os)?;
    Ok((master, name.into_bytes()))
}

/// The pty slave NAME, opened without becoming the controlling terminal.
///
/// # Errors
/// A world build returns `EPERM`. An embedded NUL gives `InvalidInput`.
/// Otherwise propagates the terminal open error.
// HOST(acquisition): a pipe, socket pair, eventfd or pty: a descriptor made
pub fn open_tty(name: &[u8]) -> io::Result<OwnedFd> {
    use rustix::fs::OFlags;
    gate(|| format!("terminal {}", String::from_utf8_lossy(name)))?;
    let path = std::ffi::CString::new(name).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
    let flags = OFlags::RDWR | OFlags::NOCTTY | OFlags::CLOEXEC;
    blocking("open-tty", "acquisition", || rustix::fs::open(&*path, flags, rustix::fs::Mode::empty())).map_err(os)
}

/// The C library's text for the error ERRNO (`emacs_strerror`).
// HOST(pure): a process, user or system query
#[must_use]
pub fn error_text(errno: i32) -> String {
    sys::error_text(errno)
}

/// The C library's text for the signal SIGNAL, None if it has none.
// HOST(pure): a process, user or system query
#[must_use]
pub fn signal_text(signal: i32) -> Option<String> {
    sys::signal_text(signal)
}

/// `sqlite-open` of NAME is about to open it: the connection is a live
/// resource of this process, which no image holds, and `SQLite` reads and
/// writes the file itself, past this boundary. In a build the open is an
/// effect, so it is not made: a definition form that opens one is deferred
/// to restore, and any other form leaves its entry to load in the session.
///
/// # Errors
/// Returns `EPERM` in a world build. The caller performs the database open.
// HOST(acquisition): the world build's guard on `sqlite-open`; its `Connection::open` is classed
// where it runs
pub fn sqlite_open(name: &[u8]) -> io::Result<()> {
    gate(|| format!("open sqlite database {}", String::from_utf8_lossy(name)))
}

/// A foreign call of WHAT is about to run: what it does is past this
/// boundary. In a build it is not made, as `sqlite_open` is not: the form
/// that calls is deferred to restore.
///
/// # Errors
/// Returns an error if the current host policy forbids foreign calls.
// HOST(acquisition): the world build's guard on foreign calls; the call is classed where it runs
pub fn foreign(what: impl FnOnce() -> String) -> io::Result<()> {
    gate(|| format!("foreign {}", what()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn this_process_runs_and_an_unused_pid_does_not() {
        assert!(process_alive(std::process::id(), None));
        assert!(!process_alive(999_999_999, None));
    }

    #[test]
    fn a_watched_process_is_told_of_once_it_ends_and_not_before() {
        let mut child = Command::new("sleep").arg("30").spawn().unwrap();
        let (told, heard) = std::sync::mpsc::channel();
        when_ended(pidfd_open(child.id().cast_signed()), move || told.send(()).unwrap()).unwrap();
        assert!(heard.recv_timeout(std::time::Duration::from_millis(200)).is_err(), "it runs");
        child.kill().unwrap();
        heard.recv_timeout(std::time::Duration::from_secs(10)).unwrap();
        child.wait().unwrap();
    }

    #[test]
    fn a_process_that_cannot_watch_its_parent_or_lost_it_does_not_go_on() {
        let unregistered = when_ended(None, || unreachable!());
        assert!(bound_to(7, unregistered, 7).unwrap_err().starts_with("cannot watch the parent process 7: "));
        assert_eq!(bound_to(7, Ok(()), 1), Err("the parent process 7 is gone".to_owned()));
        assert_eq!(bound_to(7, Ok(()), 7), Ok(()));
    }

    #[test]
    fn passwd_facts_keep_the_field_boundaries_and_absent_fields() {
        let entry = Passwd { uid: 42, name: Some(b"me".to_vec()), gecos: Vec::new(), dir: None };
        assert_eq!(passwd_digest(&entry), crate::digest::sha256_hex(b"42\0me\0\0\xff"));
        let entry = Passwd { name: None, gecos: vec![0xfe], dir: Some(Vec::new()), ..entry };
        assert_eq!(passwd_digest(&entry), crate::digest::sha256_hex(b"42\0\xff\xfe\0\0"));
    }

    /// macOS names the calling thread, at best, and never refuses: a
    /// forked child that names itself goes on.
    #[cfg(target_os = "macos")]
    #[test]
    fn naming_the_process_never_refuses() {
        std::thread::spawn(|| {
            assert!(super::set_process_name("romacs-worker").is_ok());
            assert!(super::set_process_name("no\0name").is_ok());
        }).join().unwrap();
    }
}
