//! Fatal loss of the GUI session's display. Only the evaluator can save
//! buffers. The native thread gives it a bounded chance even when Xlib
//! would otherwise terminate the process inside event dispatch.
use std::sync::{Arc, Once, OnceLock};
use std::time::Duration;

struct Evaluator {
    thread: std::thread::ThreadId,
    quit: Arc<romacs_vm::QuitSignal>,
    wake: Arc<dyn Fn() + Send + Sync>,
}

type End = crossbeam_channel::Receiver<crate::Ended>;
static EVALUATOR: OnceLock<Evaluator> = OnceLock::new();
static LOST: Once = Once::new();

pub fn install(quit: Arc<romacs_vm::QuitSignal>, wake: Arc<dyn Fn() + Send + Sync>) {
    let _ = EVALUATOR.set(Evaluator { thread: std::thread::current().id(), quit, wake });
}

pub fn pending() -> bool { LOST.is_completed() }

/// Wake a prompt, an idle loop or a busy turn. Never interrupt the save
/// itself if the evaluator saw a broken channel first.
pub fn wait(end: &End) {
    let Some(evaluator) = EVALUATOR.get() else { return };
    // The host keeps Xlib off the evaluator. A foreign X client on
    // that thread could neither wait for nor safely reenter its VM.
    if std::thread::current().id() == evaluator.thread {
        let _ = rustix::io::write(std::io::stderr(), b"romacs: cannot save from inside evaluator X11 call\n");
        return;
    }
    LOST.call_once(|| evaluator.quit.close_terminal());
    (evaluator.wake)();
    if let Err(crossbeam_channel::RecvTimeoutError::Timeout) = end.recv_timeout(Duration::from_secs(10)) {
        let _ = rustix::io::write(std::io::stderr(), b"romacs: timed out waiting for display loss cleanup\n");
    }
}

/// No prompt can be answered or redisplayed. Use kill-emacs's safe
/// hook runner so even an error in a hook leaves auto-save and unlocking
/// to the ordinary shutdown path. Success unwinds to the session host.
pub fn save(vm: &mut romacs_vm::Vm) -> Result<(), String> {
    LOST.call_once(|| {});
    vm.acknowledge_terminal_close();
    vm.set_host_input(None);
    vm.set_display_host(None);
    vm.set_host_parking(false);
    vm.eval_source("(let ((noninteractive t)) (kill-emacs 1))").map(|_| ())
}

static X11: OnceLock<(End, String)> = OnceLock::new();

pub fn watch_x11(end: End) -> Result<(), String> {
    let xlib = x11_dl::xlib::Xlib::open().map_err(|error| error.to_string())?;
    let mut report = crate::exit::Exit::new("display-lost", "X11 connection lost", 1).line();
    report.push('\n');
    X11.set((end, report)).map_err(|_| "X11 exit handler already installed")?;
    // SAFETY: Xlib was initialized by winit. The process owns one session,
    // the callback and its state live until exit and never dereference the
    // display. UNSAFE(XSetIOErrorHandler): winit exposes protocol errors
    // only, not the fatal I/O callback that precedes Xlib's exit.
    unsafe { (xlib.XSetIOErrorHandler)(Some(x11_lost)); }
    Ok(())
}

extern "C" fn x11_lost(_: *mut x11_dl::xlib::Display) -> libc::c_int {
    // Xlib may hold its locks on any calling thread. Never touch X or
    // join a thread here. The waker only tries a channel send. Even if
    // the evaluator needs X, the wait ends at its deadline.
    static HANDLER: Once = Once::new();
    let _ = std::panic::catch_unwind(|| HANDLER.call_once(|| {
        if let Some((end, report)) = X11.get() {
            wait(end);
            let _ = rustix::io::write(std::io::stderr(), report.as_bytes());
        }
    }));
    // SAFETY: Xlib requires this callback to terminate the process. The
    // evaluator has had its chance to save and the report is on stderr.
    // UNSAFE(_exit): std::process::exit runs native exit handlers that
    // can tear down EGL under a render thread still using the display.
    unsafe { libc::_exit(1) }
}
