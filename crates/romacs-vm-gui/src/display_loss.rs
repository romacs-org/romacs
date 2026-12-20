//! Fatal loss of the GUI session's display. Only the evaluator can save
//! buffers. The native thread gives it a bounded chance even when Xlib
//! would otherwise terminate the process inside event dispatch.
use std::sync::{Arc, OnceLock};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

struct Evaluator {
    thread: std::thread::ThreadId,
    quit: Arc<romacs_vm::QuitSignal>,
    wake: Arc<dyn Fn() + Send + Sync>,
}

type End = crossbeam_channel::Receiver<crate::Ended>;
static EVALUATOR: OnceLock<Evaluator> = OnceLock::new();
enum Shutdown { Display, Signal { display_lost: AtomicBool } }
static SHUTDOWN: OnceLock<Shutdown> = OnceLock::new();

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
    if let Err(crossbeam_channel::RecvTimeoutError::Timeout) = end.recv_timeout(Duration::from_secs(10)) {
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

#[cfg(target_os = "linux")]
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

#[cfg(target_os = "linux")]
extern "C" fn x11_lost(_: *mut x11_dl::xlib::Display) -> libc::c_int {
    // Xlib may hold its locks on any calling thread. Never touch X or
    // join a thread here. The waker only tries a channel send. Even if
    // the evaluator needs X, the wait ends at its deadline.
    static HANDLER: std::sync::Once = std::sync::Once::new();
    let _ = std::panic::catch_unwind(|| HANDLER.call_once(|| {
        if let Some((end, report)) = X11.get() {
            wait(end);
            romacs_vm_gui::stderr::diagnostic(report.as_bytes());
        }
    }));
    // SAFETY: Xlib requires this callback to terminate the process. The
    // evaluator has had its chance to save and reporting was attempted.
    // UNSAFE(_exit): std::process::exit runs native exit handlers that
    // can tear down EGL under a render thread still using the display.
    unsafe { libc::_exit(1) }
}
