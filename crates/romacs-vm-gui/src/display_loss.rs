//! Fatal loss of the GUI session's display. Only the evaluator can save
//! buffers. The native thread gives it a bounded chance even when Xlib
//! would otherwise terminate the process inside event dispatch.
use std::sync::{Arc, OnceLock};
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::ThreadId;
use std::time::Duration;

struct Evaluator {
    thread: ThreadId,
    quit: Arc<romacs_vm::QuitSignal>,
    wake: Arc<dyn Fn() + Send + Sync>,
}

/// How long the evaluator may take to save once the display is lost.
const SAVE_LIMIT: Duration = Duration::from_secs(10);
type End = crossbeam_channel::Receiver<crate::Ended>;
static EVALUATOR: OnceLock<Evaluator> = OnceLock::new();
enum Shutdown { Display, Signal { display_lost: AtomicBool } }
static SHUTDOWN: OnceLock<Shutdown> = OnceLock::new();

/// Who ends the process. The evaluator sends its end once, so only the
/// claim's winner may read it.
#[derive(Clone, Copy, Debug, PartialEq)]
enum ExitClaim {
    /// The X11 connection was lost: save, then exit at once.
    #[cfg_attr(not(any(target_os = "linux", test)), expect(dead_code, reason = "only X11 is watched for its loss"))]
    Lost,
    /// The event loop ended, and the main thread ends the session.
    Ending,
}

/// The first claim and its thread. Never released: its winner exits.
struct ExitOwner(OnceLock<(ExitClaim, ThreadId)>);
static EXIT: ExitOwner = ExitOwner(OnceLock::new());

impl ExitOwner {
    /// Take the exit for CLAIM on this thread, or say who has it.
    fn claim(&self, claim: ExitClaim) -> Result<(), (ExitClaim, ThreadId)> {
        let mut won = false;
        let owner = *self.0.get_or_init(|| {
            won = true;
            (claim, std::thread::current().id())
        });
        if won { Ok(()) } else { Err(owner) }
    }
}

/// The event loop ended: take the exit before reading the evaluator's end.
/// A lost connection that has it saves and exits the process instead.
pub fn claim_ending() {
    if EXIT.claim(ExitClaim::Ending).is_err() { await_exit() }
}

/// Another thread is ending the process.
fn await_exit() -> ! {
    loop { std::thread::park(); }
}

pub fn install(quit: Arc<romacs_vm::QuitSignal>, wake: Arc<dyn Fn() + Send + Sync>) {
    let _ = EVALUATOR.set(Evaluator { thread: std::thread::current().id(), quit, wake });
}

pub fn pending() -> bool { matches!(SHUTDOWN.get(), Some(Shutdown::Display)) }

pub fn lost_during_termination() -> bool {
    matches!(SHUTDOWN.get(), Some(Shutdown::Signal { display_lost }) if display_lost.load(Ordering::Acquire))
}

/// The input channel can disconnect before the native event loop
/// returns. A signal's confirmation already has no display then.
pub fn input_closed_during_termination() -> bool {
    let Some(Shutdown::Signal { display_lost }) = SHUTDOWN.get() else { return false };
    display_lost.store(true, Ordering::Release);
    true
}

/// Once SIGTERM or SIGHUP starts kill-emacs, losing the display must
/// neither quit its hook halfway through nor start another one.
pub fn begin_termination() -> Result<(), String> {
    SHUTDOWN.set(Shutdown::Signal { display_lost: AtomicBool::new(false) }).map_err(|_| "display lost".into())
}

/// Wake a prompt, an idle loop or a busy turn. Never interrupt the save
/// itself if the evaluator saw a broken channel first.
pub fn wait(end: &End) {
    romacs_vm::host::set_emergency_writer(romacs_vm_gui::stderr::diagnostic);
    let Some(evaluator) = EVALUATOR.get() else { return };
    // The host keeps Xlib off the evaluator. A foreign X client on
    // that thread could neither wait for nor safely reenter its VM.
    if std::thread::current().id() == evaluator.thread {
        romacs_vm_gui::stderr::diagnostic(b"romacs: cannot save from inside evaluator X11 call\n");
        return;
    }
    if let Shutdown::Signal { display_lost } = SHUTDOWN.get_or_init(|| {
        evaluator.quit.close_terminal();
        Shutdown::Display
    }) {
        display_lost.store(true, Ordering::Release);
    }
    (evaluator.wake)();
    if let Err(crossbeam_channel::RecvTimeoutError::Timeout) = end.recv_timeout(SAVE_LIMIT) {
        romacs_vm_gui::stderr::diagnostic(b"romacs: timed out waiting for display loss cleanup\n");
    }
}

/// No prompt can be answered or redisplayed. Use kill-emacs's safe
/// hook runner so even an error in a hook leaves auto-save and unlocking
/// to the ordinary shutdown path. Success unwinds to the session host.
pub fn save(vm: &mut romacs_vm::Vm) -> Result<(), String> {
    let shutdown = SHUTDOWN.get_or_init(|| Shutdown::Display);
    romacs_vm::host::set_emergency_writer(romacs_vm_gui::stderr::diagnostic);
    vm.acknowledge_terminal_close();
    vm.set_host_input(None);
    vm.set_display_host(None);
    vm.set_host_parking(false);
    // A successful kill-emacs never returns. If the signal's interactive
    // shutdown unwound, finish saving without replaying its exit hooks.
    vm.eval_source(match shutdown {
        Shutdown::Display => "(let ((noninteractive t)) (kill-emacs 1))",
        Shutdown::Signal { .. } => "(let ((noninteractive t) (kill-emacs-hook nil)) (kill-emacs 1))",
    }).map(|_| ())
}

#[cfg(target_os = "linux")]
static X11: OnceLock<(End, String)> = OnceLock::new();

/// Save and exit when the X11 connection is lost. Xlib says so only to a
/// thread that uses the connection, and none may: when the server goes,
/// Mesa's software `swrastPutImage2` can spin on the display thread while
/// winit's reader thread is parked. So CONNECTION, the socket, is watched too.
#[cfg(target_os = "linux")]
pub fn watch_x11(end: End, connection: std::io::Result<Option<std::os::fd::OwnedFd>>) -> Result<(), String> {
    let xlib = x11_dl::xlib::Xlib::open().map_err(|error| error.to_string())?;
    let mut report = crate::exit::Exit::new("display-lost", "X11 connection lost", 1).line();
    report.push('\n');
    X11.set((end, report)).map_err(|_| "X11 exit handler already installed")?;
    // SAFETY: Xlib was initialized by winit. The process owns one session,
    // the callback and its state live until exit and never dereference the
    // display. UNSAFE(XSetIOErrorHandler): winit exposes protocol errors
    // only, not the fatal I/O callback that precedes Xlib's exit.
    unsafe { (xlib.XSetIOErrorHandler)(Some(x11_lost)); }
    // Xlib's callback still sees most losses without the watcher.
    if let Err(error) = connection.and_then(watch_connection) { unwatched(&error); }
    Ok(())
}

/// Handle CONNECTION's loss on a thread of its own, never joined: its poll
/// ends only with the connection or the process. Winit keeps its connection
/// for the process's life, so an ordinary end does not look like a loss.
#[cfg(target_os = "linux")]
fn watch_connection(connection: Option<std::os::fd::OwnedFd>) -> std::io::Result<()> {
    use std::os::fd::AsFd;
    let Some(connection) = connection else { return Ok(()) };
    std::thread::Builder::new().name("romacs-x11-loss".into()).spawn(move || {
        match wait_for_peer_close(connection.as_fd()) {
            Ok(true) => handle_x11_loss(),
            Ok(false) => unwatched(&"not open"),
            Err(error) => unwatched(&error),
        }
    })?;
    Ok(())
}

/// Say why the socket is not watched. The session goes on.
#[cfg(target_os = "linux")]
fn unwatched(why: &dyn std::fmt::Display) {
    romacs_vm_gui::stderr::diagnostic(format!("romacs: X11 socket not watched for display loss: {why}\n").as_bytes());
}

/// What a watch asks poll for: the peer's close, never its data. Poll adds
/// a hangup or an error unasked.
#[cfg(target_os = "linux")]
const PEER_CLOSE: rustix::event::PollFlags = rustix::event::PollFlags::RDHUP;

/// Wait until SOCKET's peer closes it, reading nothing and sleeping through
/// its traffic. False if SOCKET is no open descriptor.
#[cfg(target_os = "linux")]
fn wait_for_peer_close(socket: std::os::fd::BorrowedFd<'_>) -> std::io::Result<bool> {
    use rustix::event::{PollFd, PollFlags, poll};
    let mut fds = [PollFd::new(&socket, PEER_CLOSE)];
    loop {
        // HOST(block): waits for the X server on the watcher's own thread.
        match poll(&mut fds, None) {
            Ok(_) => return Ok(fds[0].revents().intersects(PEER_CLOSE | PollFlags::HUP | PollFlags::ERR)),
            Err(rustix::io::Errno::INTR) => {}
            Err(error) => return Err(error.into()),
        }
    }
}

/// End the process even if cleanup panics. Native exit handlers could
/// tear down EGL under a running render thread.
#[cfg(target_os = "linux")]
struct ExitOnDrop;
#[cfg(target_os = "linux")]
impl Drop for ExitOnDrop {
    fn drop(&mut self) { romacs_vm::host::exit_at_once(1) }
}

/// Save and exit, or wait for the thread that is doing so. Returns only
/// when the session's ordinary end has the exit.
#[cfg(target_os = "linux")]
fn handle_x11_loss() {
    match EXIT.claim(ExitClaim::Lost) {
        Ok(()) => {
            let _exit = ExitOnDrop;
            if let Some((end, report)) = X11.get() {
                wait(end);
                romacs_vm_gui::stderr::diagnostic(report.as_bytes());
            }
        }
        Err((ExitClaim::Lost, _)) => await_exit(),
        Err((ExitClaim::Ending, _)) => {}
    }
}

#[cfg(target_os = "linux")]
extern "C" fn x11_lost(_: *mut x11_dl::xlib::Display) -> libc::c_int {
    // Never return or unwind into Xlib, which would run the exit handlers.
    let _exit = ExitOnDrop;
    // Xlib may hold its locks on any calling thread. Never touch X or
    // join a thread here. The waker only tries a channel send. Even if
    // the evaluator needs X, the wait ends at its deadline.
    handle_x11_loss();
    // The ordinary end has the exit. Give it time to save and exit, but not
    // for ever: its exit handlers may need a lock held here. On its own
    // thread this is such a handler, with nothing left to wait for.
    let here = std::thread::current().id();
    if EXIT.0.get().is_some_and(|(_, owner)| *owner != here) { std::thread::sleep(SAVE_LIMIT * 2); }
    1
}

#[cfg(test)]
mod tests {
    use super::*;

    fn unclaimed() -> ExitOwner { ExitOwner(OnceLock::new()) }

    #[test]
    fn the_first_claim_keeps_the_exit() {
        let here = std::thread::current().id();
        for (first, second) in [(ExitClaim::Lost, ExitClaim::Ending), (ExitClaim::Ending, ExitClaim::Lost)] {
            let owner = unclaimed();
            assert_eq!(owner.claim(first), Ok(()));
            assert_eq!(owner.claim(second), Err((first, here)));
        }
    }

    /// Xlib's callback and the socket watcher see one loss together: one
    /// saves, and the other learns that it must wait.
    #[test]
    fn two_losses_have_one_winner() {
        let (owner, start) = (unclaimed(), std::sync::Barrier::new(2));
        let lose = || {
            start.wait();
            (std::thread::current().id(), owner.claim(ExitClaim::Lost))
        };
        let (a, b) = std::thread::scope(|scope| {
            let (a, b) = (scope.spawn(lose), scope.spawn(lose));
            (a.join().unwrap(), b.join().unwrap())
        });
        let (winner, loser) = if a.1.is_ok() { (a, b) } else { (b, a) };
        assert_eq!(winner.1, Ok(()));
        assert_eq!(loser.1, Err((ExitClaim::Lost, winner.0)));
    }

    /// Events the client has not read neither look like a loss nor hide
    /// one, and the watcher leaves them to Xlib.
    #[cfg(target_os = "linux")]
    fn only_a_close_ends_the_watch<S>(mut client: S, mut server: S)
    where S: std::io::Read + std::io::Write + std::os::fd::AsFd {
        use rustix::event::{PollFd, PollFlags, Timespec, poll};
        use std::os::fd::AsFd;
        let limit = Duration::from_secs(30);
        server.write_all(b"event").unwrap();
        let timeout = Timespec::try_from(limit).unwrap();
        assert_eq!(poll(&mut [PollFd::new(&client, PollFlags::IN)], Some(&timeout)), Ok(1));
        let now = Timespec { tv_sec: 0, tv_nsec: 0 };
        assert_eq!(poll(&mut [PollFd::new(&client, PEER_CLOSE)], Some(&now)), Ok(0), "unread events are no loss");
        let watched = client.as_fd().try_clone_to_owned().unwrap();
        let (closed_tx, closed) = crossbeam_channel::bounded(1);
        // Detached, so that a watch that never ends fails the test.
        std::thread::spawn(move || closed_tx.send(wait_for_peer_close(watched.as_fd()).unwrap()));
        assert!(closed.recv_timeout(Duration::from_millis(200)).is_err(), "the watch waits for the close");
        drop(server);
        assert_eq!(closed.recv_timeout(limit), Ok(true));
        let mut unread = Vec::new();
        client.read_to_end(&mut unread).unwrap();
        assert_eq!(unread, b"event");
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_unix_socket_is_watched_for_its_close() {
        let (client, server) = std::os::unix::net::UnixStream::pair().unwrap();
        only_a_close_ends_the_watch(client, server);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_tcp_socket_is_watched_for_its_close() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let client = std::net::TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let (server, _) = listener.accept().unwrap();
        only_a_close_ends_the_watch(client, server);
    }
}
