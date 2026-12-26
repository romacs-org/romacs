//! The pool ends its own workers without waiting for them: one that
//! ignores its signals (stopped here) holds neither the pump that finds it
//! overdue nor the submission that replaces it, and is killed at a later
//! wait point. Jobs sent back meanwhile wait in the order they were
//! submitted.
//!
//! Linux's: the zygote needs fork and pidfds, and the tests read /proc.
#![cfg(target_os = "linux")]

use romacs_vm::Vm;
include!("support/eval_or_error.rs");

/// `isolate-kill-timeout` here: a wait for a stopped worker lasts this
/// long, and `quick` in the Lisp below is half of it.
const PRELUDE: &str = "(setq isolate-kill-timeout 10.0)
  (defun pid-of (iso) (romacs--isolate-pid (romacs--isolate-id iso)))
  (defun pump-until (done)
    (let ((end (+ (float-time) 30)))
      (while (and (not (funcall done)) (< (float-time) end)) (romacs--isolate-pump 0.02))
      (and (funcall done) t)))
  (defun quick (function)
    (let ((start (float-time)))
      (funcall function)
      (if (< (- (float-time) start) 5.0) 'quick 'waited)))
  (defun gone (iso)
    (setq isolate-kill-timeout 0)
    (pump-until (lambda () (not (memq iso romacs--isolates)))))";

fn vm(zygotes: &str) -> Vm {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source(&format!("(progn (setq isolate-worker-program {:?} isolate-zygotes {zygotes}) {PRELUDE})",
                            env!("CARGO_BIN_EXE_romacs-vm-isolate"))).unwrap();
    vm
}

/// A stopped process, killed when this is dropped if it still is.
struct Stopped(i32);

impl Stopped {
    fn signal(&self, signal: rustix::process::Signal) -> rustix::io::Result<()> {
        rustix::process::kill_process(rustix::process::Pid::from_raw(self.0).unwrap(), signal)
    }
}

impl Drop for Stopped {
    fn drop(&mut self) {
        if state(self.0) == Some('T') { let _ = self.signal(rustix::process::Signal::KILL); }
    }
}

/// Stop the process FORM names: no signal but SIGKILL ends it now.
fn stop(vm: &mut Vm, form: &str) -> Stopped {
    let worker = Stopped(eval(vm, form).parse().unwrap());
    worker.signal(rustix::process::Signal::STOP).unwrap();
    worker
}

/// Process PID's state letter in /proc, None once it is gone.
fn state(pid: i32) -> Option<char> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    stat.rsplit_once(") ")?.1.chars().next()
}

fn exists(pid: i32) -> bool {
    std::path::Path::new(&format!("/proc/{pid}")).exists()
}

#[test]
fn a_job_past_its_interrupt_deadline_settles_while_its_worker_ignores_the_kill() {
    let mut vm = vm("nil");
    eval(&mut vm, "(setq isolate-interrupt-timeout 0
                         iso (isolate-create) ran (isolate-spawn 'list :isolate iso))");
    assert_eq!(eval(&mut vm, "(isolate-await ran 20)"), "nil");
    eval(&mut vm, "(setq job (isolate-spawn '(lambda () (while t)) :isolate iso) heard nil
                         isolate-error-functions (list (lambda (_ event _data) (push event heard))))");
    let worker = stop(&mut vm, "(pid-of iso)");
    let pid = worker.0;
    eval(&mut vm, "(isolate-interrupt iso)");
    assert_eq!(eval(&mut vm, "(list (quick (lambda () (romacs--isolate-pump 0.01) (romacs--isolate-pump 0)))
                                    (aref job 3) (isolate-live-p iso) heard)"),
               "(quick isolate-killed nil (isolate-killed))");
    assert!(exists(pid), "the stopped worker still runs");
    assert_eq!(eval(&mut vm, "(list (gone iso) heard)"), "(t (isolate-killed))", "its death is no second report");
    assert!(!exists(pid), "worker {pid} was never killed");
}

#[test]
fn a_full_pool_replaces_an_idle_worker_that_ignores_its_end() {
    let mut vm = vm("nil");
    assert_eq!(eval(&mut vm, "(progn (setq isolate-pool-size 1 idle (isolate-warm '(isolate)))
                                (pump-until (lambda () (and (aref idle 9) (null (aref idle 5))))))"), "t");
    let worker = stop(&mut vm, "(pid-of idle)");
    let pid = worker.0;
    assert_eq!(eval(&mut vm, "(list (quick (lambda () (setq job (isolate-spawn '+ 1 2)))) (isolate-await job 20))"), "(quick 3)");
    assert_eq!(eval(&mut vm, "(gone idle)"), "t");
    assert!(!exists(pid), "worker {pid} was never killed");
    // With no process to spare the job waits for the idle one's end.
    assert_eq!(eval(&mut vm, "(progn (setq isolate-kill-timeout 10.0)
                                (pump-until (lambda () (null romacs--isolates)))
                                (setq isolate-process-limit 1 idle (isolate-warm '(isolate)))
                                (pump-until (lambda () (and (aref idle 9) (null (aref idle 5)))))
                                (isolate-await (isolate-spawn '+ 1 2) 20))"), "3");
}

#[test]
fn a_stale_zygote_that_ignores_its_signals_holds_no_submission() {
    let mut vm = vm("t");
    // A job already waits for a child of the zygote, which is preparing.
    eval(&mut vm, "(setq isolate-pool-size 4 first (isolate-spawn '+ 1 2)
                         zygote (aref (gethash nil romacs--isolate-zygotes) 1))");
    let worker = stop(&mut vm, "(pid-of zygote)");
    let pid = worker.0;
    assert_eq!(eval(&mut vm, "(progn (setq exec-path (cons \"/changed\" exec-path))
                                (list (quick (lambda () (setq second (isolate-spawn '+ 3 4))))
                                      (isolate-await first 20) (isolate-await second 20)))"), "(quick 3 7)");
    assert_eq!(eval(&mut vm, "(gone zygote)"), "t");
    assert!(!exists(pid), "zygote {pid} was never killed");
    eval(&mut vm, "(isolate-kill-all)");
}

#[test]
fn jobs_a_retired_worker_sends_back_wait_in_the_order_they_were_submitted() {
    let mut vm = vm("nil");
    let out = eval(&mut vm, "(progn
        (setq isolate-pool-size 1 busy (isolate-spawn '(lambda () (while t))) iso (isolate-create)
              jobs (list (isolate-spawn '(lambda () (provide 'sent-back-feature)) :isolate iso)
                         (isolate-spawn 'list 'b :isolate iso) (isolate-spawn 'list 'c :isolate iso)
                         (isolate-spawn 'list 'd :isolate iso))
              later (isolate-spawn 'list 'later))
        (list (pump-until (lambda () (= (length romacs--isolate-waiting) 4)))
              (mapcar (lambda (future) (nth 0 (thaw (nth 1 (aref future 6))))) romacs--isolate-waiting)))");
    assert_eq!(out, "(t (b c d later))");
    eval(&mut vm, "(isolate-kill-all)");
}

/// The session's end is the host's, after the close was accepted: it kills
/// the worker with no evaluation, whose first safepoint would collect and
/// run what a collection does.
#[test]
fn the_sessions_end_kills_a_retired_worker_and_runs_no_lisp() {
    let mut vm = vm("nil");
    assert_eq!(eval(&mut vm, "(progn (setq hooked nil isolate-pool-size 1 idle (isolate-warm '(isolate)))
                                (pump-until (lambda () (and (aref idle 9) (null (aref idle 5))))))"), "t");
    let worker = stop(&mut vm, "(pid-of idle)");
    let pid = worker.0;
    assert_eq!(eval(&mut vm, "(progn (isolate-retire idle) (garbage-collect)
                                (setq post-gc-hook (list (lambda () (setq hooked t)))) (aref idle 3))"), "retired");
    vm.set_gc_stress(1);
    vm.shutdown_background_processes().unwrap();
    assert_eq!(vm.variable_non_nil("hooked"), Some(false), "the end evaluated Lisp");
    vm.set_gc_stress(0);
    let ended = (0..100).any(|_| {
        std::thread::sleep(std::time::Duration::from_millis(20));
        matches!(state(pid), None | Some('Z'))
    });
    assert!(ended, "worker {pid} outlived the session");
}
