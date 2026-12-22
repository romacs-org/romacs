//! C-g ends a wait for a remote host, whatever the host is doing: each call
//! goes over the in-process transport to an agent that cannot answer.
use romacs_vm::{QuitSignal, Vm};
use std::sync::Arc;
use std::time::{Duration, Instant};
include!("support/eval_or_error.rs");

/// SOURCE's printed value and how long after a C-g, 200 ms into it, it came.
fn quit_into(source: &str) -> (String, Duration) {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let signal = Arc::new(QuitSignal::new());
    vm.share_quit_signal(signal.clone());
    vm.enter_busy();
    let presser = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(200));
        assert!(signal.interrupt(), "a busy evaluator takes the press");
        Instant::now()
    });
    let value = eval(&mut vm, source);
    (value, Instant::now().saturating_duration_since(presser.join().unwrap()))
}

/// CALL ends on C-g, whose data prints as DATA.
fn quits(call: &str, data: &str) {
    let (value, late) = quit_into(&format!("(condition-case quit (progn {call} 'done) (quit (cdr quit)))"));
    assert_eq!(value, data, "{call}");
    assert!(late < Duration::from_secs(1), "{call}: ended {late:?} after C-g");
}

#[test]
fn a_remote_command_quits() {
    quits(r#"(romacs--remote-exec "/mock:quit:/" "sleep" '("20") nil nil nil nil)"#, "nil");
}

/// Only the change says that it may have been done.
#[test]
fn a_remote_file_read_or_write_quits() {
    // Nobody opens the other end of either pipe, so the agent never gets them open.
    let dir = tempfile::tempdir().unwrap();
    let [read, write] = ["read", "write"].map(|name| {
        let fifo = dir.path().join(name);
        assert!(std::process::Command::new("mkfifo").arg(&fifo).status().unwrap().success());
        format!("/mock:quit:{}", fifo.display())
    });
    quits(&format!(r#"(romacs--remote-read-file "{read}" nil nil)"#), "nil");
    let data = format!(r#"("Writing file {write}: it may have been done all the same")"#);
    quits(&format!(r#"(romacs--remote-write-file "{write}" "text")"#), &data);
}
