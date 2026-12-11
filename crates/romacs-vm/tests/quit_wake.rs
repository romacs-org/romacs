//! A host's C-g wakes the main VM's quittable wait at once, through the
//! quit wake pipe `QuitSignal::interrupt` writes, not at the wait's next
//! 40 ms slice (romacs#344). Each press lands 10 ms into the wait, so a wait
//! that only looks at its slice ends about 30 ms after it. The pipe is the
//! process's, so the tests here take turns: a wait of one test's VM would
//! drain another's press.
use romacs_vm::{QuitSignal, Vm};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// How long after a press a woken wait may take to return: well under
/// the 30 ms a slice would leave.
const PROMPT: Duration = Duration::from_millis(20);

/// Held by each test while its VM waits.
static ONE_AT_A_TIME: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn busy_vm() -> (Vm, Arc<QuitSignal>) {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source("(setq default-directory \"/\")").unwrap();
    let signal = Arc::new(QuitSignal::new());
    vm.share_quit_signal(signal.clone());
    vm.enter_busy();
    (vm, signal)
}

fn eval(vm: &mut Vm, source: &str) -> String {
    vm.eval_source(source).and_then(romacs_vm::Local::display).unwrap_or_else(|e| format!("ERROR {e}"))
}

fn marker(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("romacs-quit-wake-{}-{name}", std::process::id()));
    let _ = std::fs::remove_file(&dir);
    dir
}

/// SOURCE's printed value, C-g pressed 10 ms after MARKER exists (SOURCE
/// writes it just before its wait); asserts the wait returned within
/// [`PROMPT`] of the press.
fn quit_wait(source: &str, marker: &Path) -> String {
    let _turn = ONE_AT_A_TIME.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let (mut vm, signal) = busy_vm();
    let marker_ = marker.to_path_buf();
    let presser = std::thread::spawn(move || {
        let start = Instant::now();
        while !marker_.exists() && start.elapsed() < Duration::from_secs(5) {
            std::thread::sleep(Duration::from_millis(1));
        }
        std::thread::sleep(Duration::from_millis(10));
        assert!(signal.interrupt(), "a busy evaluator takes the press");
        Instant::now()
    });
    let value = eval(&mut vm, source);
    assert!(marker.exists(), "{source}: the wait never began: {value}");
    let ended = Instant::now();
    let press = presser.join().unwrap();
    let _ = std::fs::remove_file(marker);
    let latency = ended.saturating_duration_since(press);
    assert!(latency < PROMPT, "{source}: returned {latency:?} after C-g");
    value
}

#[test]
fn a_press_wakes_sleep_for_at_once() {
    let m = marker("sleep");
    let source = format!("(condition-case nil (progn (write-region \"\" nil {:?}) (sleep-for 10)) (quit 'quit))", m.display().to_string());
    assert_eq!(quit_wait(&source, &m), "quit");
}

#[test]
fn a_press_wakes_accept_process_output_at_once() {
    let m = marker("accept");
    let source = format!(
        "(let ((p (make-pipe-process :name \"silent\" :noquery t)))
           (unwind-protect
               (condition-case nil (progn (write-region \"\" nil {:?}) (accept-process-output p 10)) (quit 'quit))
             (delete-process p)))",
        m.display().to_string());
    assert_eq!(quit_wait(&source, &m), "quit");
}

#[test]
fn a_press_wakes_call_process_and_its_stop_at_once() {
    // The latency covers the stop: the child interrupted, dead and reaped.
    let m = marker("call");
    let source = format!("(condition-case nil (progn (write-region \"\" nil {:?}) (romacs--call-process-run '(\"sleep\" \"30\") nil \"/\" \"/dev/null\" nil nil t (cons nil nil))) (quit 'quit))",
                         m.display().to_string());
    assert_eq!(quit_wait(&source, &m), "quit");
}

#[test]
fn a_press_taken_outside_a_wait_does_not_cut_the_next_wait_short() {
    let _turn = ONE_AT_A_TIME.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let (mut vm, signal) = busy_vm();
    // The first wait makes the pipe; the press then lands in a loop, which
    // takes it at a safepoint and leaves its byte in the pipe.
    eval(&mut vm, "(sleep-for 0.001)");
    // The host keeps its handle, as the GUI does: the wait then polls the pipe.
    let held = signal.clone();
    let presser = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(30));
        assert!(held.interrupt());
    });
    assert_eq!(eval(&mut vm, "(condition-case nil (while t) (quit 'quit))"), "quit");
    presser.join().unwrap();
    // One select, which a wake ending its wait early would end early too.
    let started = Instant::now();
    eval(&mut vm, "(romacs--proc-select nil nil 0.03)");
    assert!(started.elapsed() >= Duration::from_millis(30), "the stale wake ended the wait early: {:?}", started.elapsed());
    drop(signal);
}
