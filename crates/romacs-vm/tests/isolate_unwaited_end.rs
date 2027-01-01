//! The pool ends its own workers without waiting for them: one that
//! ignores its signals (stopped here) holds neither the pump that finds it
//! overdue nor the submission that replaces it, and is killed at a later
//! wait point. Jobs sent back meanwhile wait in the order they were
//! submitted, and a new one waits behind them.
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

/// A callback that spawns as its job's slot frees does not take it from the
/// jobs waiting already, and a full queue takes its job once one of them has
/// the slot, whether the job answered, died, was killed or overran an interrupt.
#[test]
fn a_job_spawned_by_a_callback_runs_after_those_already_waiting() {
    // It reports once no quit can end it: an interrupt before that could
    // find the worker at its preparation.
    let endless = "'(lambda () (let ((inhibit-quit t)) (isolate-send 'parent 'ready) (while t)))";
    let crash = "'(lambda () (signal-process (emacs-pid) 9) (while t))";
    let ends = [("'list", "nil", "done"), (crash, "nil", "isolate-died"),
                (endless, "(isolate-kill (isolate-future-isolate a))", "isolate-killed"),
                (endless, "(isolate-interrupt (isolate-future-isolate a))", "isolate-killed")];
    for (zygotes, (job, end, state)) in ["nil", "t"].into_iter().flat_map(|z| ends.map(|e| (z, e))) {
        let mut vm = vm(zygotes);
        let out = eval(&mut vm, &format!("(progn
            (setq isolate-pool-size 1 isolate-interrupt-timeout 0 order nil refused nil ready nil
                  isolate-message-functions (list (lambda (_ message) (setq ready message)))
                  note (lambda (future) (push (car (isolate-await future 0)) order))
                  a (isolate-spawn {job}))
            (when (quote {end}) (pump-until (lambda () ready)))
            (isolate-on-done a (lambda (_)
                                 (push 'a order)
                                 (condition-case err (isolate-on-done (isolate-spawn 'list 'resubmitted) note)
                                   (error (setq refused err)))))
            (isolate-on-done (isolate-spawn 'list 'b) note)
            (isolate-on-done (isolate-spawn 'list 'c) note)
            (setq isolate-queue-limit 2)
            {end}
            (pump-until (lambda () (or refused (= (length order) 4))))
            (list refused (aref a 3) (reverse order)))"));
        assert_eq!(out, format!("(nil {state} (a b c resubmitted))"), "isolate-zygotes {zygotes}, {end}");
        eval(&mut vm, "(isolate-kill-all)");
    }
}

/// A prepared worker that fits a new job is no way past a job that waits
/// for its room.
#[test]
fn a_job_a_prepared_worker_fits_waits_behind_one_it_does_not() {
    let mut vm = vm("nil");
    let out = eval(&mut vm, "(progn
        (setq isolate-pool-size 1 order nil
              note (lambda (future) (push (car (isolate-await future 0)) order)))
        (isolate-warm '(isolate))
        (isolate-on-done (isolate-spawn 'list 'other) note)
        (isolate-on-done (isolate-spawn 'list 'fits :require '(isolate)) note)
        (pump-until (lambda () (= (length order) 2)))
        (reverse order))");
    assert_eq!(out, "(other fits)");
    eval(&mut vm, "(isolate-kill-all)");
}

/// Jobs that cannot start, whose callbacks spawn again, end the pump that
/// tried them.
#[test]
fn waiting_jobs_that_cannot_start_and_respawn_do_not_hold_the_pump() {
    let mut vm = vm("nil");
    let out = eval(&mut vm, "(progn
        (setq isolate-pool-size 1 busy (isolate-spawn '(lambda () (while t))) heard 0)
        ;; The reply to its preparation would drain them by another way.
        (pump-until (lambda () (= 1 (isolate-pending (isolate-future-isolate busy)))))
        ;; A bound of its own, so a pump that goes on fails here, not hangs.
        (setq again (lambda (_)
                      (setq heard (1+ heard))
                      (when (< heard 50) (isolate-on-done (isolate-spawn 'list) again))))
        (isolate-on-done (isolate-spawn 'list) again)
        (isolate-on-done (isolate-spawn 'list) again)
        (setq isolate-pool-size 2 isolate-worker-program \"/nonexistent\")
        (condition-case nil (romacs--isolate-pump 0) (error nil))
        (list heard (length romacs--isolate-waiting)))");
    assert_eq!(out, "(2 0)");
    eval(&mut vm, "(isolate-kill-all)");
}

/// What the callback of an overdue job signals ends no other wait; what
/// that of a job dispatched in its place signals does.
#[test]
fn an_overdue_jobs_callback_errors_stay_its_own() {
    // With a queue limit of 1 a new worker's preparation leaves no place
    // for its job, which fails.
    for (limit, heard) in [("nil", "t"), ("1", "isolate-queue-full")] {
        let mut vm = vm("nil");
        let out = eval(&mut vm, &format!("(progn
            (setq isolate-pool-size 1 isolate-interrupt-timeout 0 ready nil
                  isolate-message-functions (list (lambda (_ message) (setq ready message)))
                  a (isolate-spawn '(lambda () (let ((inhibit-quit t)) (isolate-send 'parent 'ready) (while t))))
                  b (isolate-spawn 'list 'b))
            (isolate-on-done a (lambda (future) (isolate-await future 0)))
            (isolate-on-done b (lambda (future) (isolate-await future 0)))
            (pump-until (lambda () ready))
            (setq isolate-queue-limit {limit})
            (isolate-interrupt (isolate-future-isolate a))
            (list (condition-case err (pump-until (lambda () (isolate-future-done-p b))) (error (car err)))
                  (aref a 3)))"));
        assert_eq!(out, format!("({heard} isolate-killed)"), "isolate-queue-limit {limit}");
        eval(&mut vm, "(isolate-kill-all)");
    }
}

/// A quit that comes as a job changes hands loses neither it nor a worker:
/// each function named quits once, as its safepoints would, unless quits
/// are held there.
#[test]
fn a_quit_between_two_owners_loses_no_job_and_no_worker() {
    let cases = [
        ("romacs--isolate-acquire", "(isolate-await b 20)", "(done done)"),
        ("romacs--isolate-step-and-drain", "(isolate-await b 20)", "(done done)"),
        ("romacs--isolate-mark-resolved", "(isolate-future-cancel b)", "(done cancelled)"),
        ("romacs--isolate-mark-resolved", "(isolate-kill-all)", "(isolate-killed isolate-killed)"),
    ];
    for (function, act, states) in cases {
        let mut vm = vm("nil");
        let out = eval(&mut vm, &format!("(progn
            (setq isolate-pool-size 1 quits 1 real (symbol-function '{function})
                  a (isolate-spawn 'list 'a) b (isolate-spawn 'list 'b))
            (fset '{function} (lambda (&rest args)
                                (when (and (not inhibit-quit) (> quits 0)) (setq quits 0) (signal 'quit nil))
                                (apply real args)))
            (condition-case nil {act} (quit nil))
            (pump-until (lambda () (and (isolate-future-done-p a) (isolate-future-done-p b))))
            (list (aref a 3) (aref b 3)))"));
        assert_eq!(out, states, "{function}, {act}");
        eval(&mut vm, "(isolate-kill-all)");
    }
    let mut vm = vm("nil");
    let out = eval(&mut vm, "(progn
        (setq quits 1 real (symbol-function 'romacs--isolate-seeds))
        (fset 'romacs--isolate-seeds (lambda ()
                                       (when (and (not inhibit-quit) (> quits 0)) (setq quits 0) (signal 'quit nil))
                                       (funcall real)))
        (let ((made (condition-case nil (isolate-create) (quit nil))))
          (equal romacs--isolates (and made (list made)))))");
    assert_eq!(out, "t", "a worker no caller knows was left behind");
    eval(&mut vm, "(isolate-kill-all)");
}

/// Background work asks for a worker behind the jobs that wait for one.
#[test]
fn a_background_worker_is_busy_while_jobs_wait() {
    let mut vm = vm("nil");
    let out = eval(&mut vm, "(progn
        (setq isolate-pool-size 1)
        (isolate-spawn '(lambda () (while t)))
        (isolate-spawn 'list 'waiting)
        (setq isolate-pool-size 2)
        (isolate-pooled-worker nil 'busy))");
    assert_eq!(out, "busy");
    eval(&mut vm, "(isolate-kill-all)");
}

/// A quit that comes as a zygote gets ready, or ends, or as a fresh worker
/// waits for its job, strands no job and no worker.
#[test]
fn a_quit_around_a_zygote_or_a_fresh_worker_strands_nothing() {
    let cases = [
        ("romacs--isolate-zygote-ready", "(setq jobs (list (isolate-spawn 'list 'a) (isolate-spawn 'list 'b :require '(isolate))))",
         "(memq 'pending (mapcar (lambda (job) (aref job 3)) jobs))"),
        ("romacs--isolate-end", "(progn (isolate-zygote nil)
                                        (pump-until (lambda () (eq (nth 1 (isolate-zygote nil)) 'ready)))
                                        (romacs--isolate-zygote-retire (gethash nil romacs--isolate-zygotes)))",
         "romacs--isolates"),
        ("romacs--isolate-degradation", "(isolate-spawn 'list 'a :fresh t)", "romacs--isolates"),
    ];
    for (function, act, left) in cases {
        let mut vm = vm("t");
        let out = eval(&mut vm, &format!("(progn
            (setq isolate-pool-size 2 isolate-zygote-limit 1 quits 1 real (symbol-function '{function}))
            (fset '{function} (lambda (&rest args)
                                (when (and (not inhibit-quit) (> quits 0)) (setq quits 0) (signal 'quit nil))
                                (apply real args)))
            (condition-case nil {act} (quit nil))
            (pump-until (lambda () (condition-case nil (romacs--isolate-pump 0) (quit nil)) (null {left}))))"));
        assert_eq!(out, "t", "{function}");
        eval(&mut vm, "(isolate-kill-all)");
    }
}

/// Background work keeps to the pool's width and to the zygotes' limit,
/// whichever kind of worker it would get.
#[test]
fn a_background_worker_keeps_to_the_pools_limits() {
    for (width, limit, refused) in [(2, 1, "nil"), (1, 2, "t")] {
        let mut vm = vm("t");
        let out = eval(&mut vm, &format!("(let ((isolate-zygote-warm-functions
                       (and {refused} '((isolate . (lambda () (setq timer-list (cons 'zygote-test-timer timer-list))))))))
            (setq isolate-pool-size {width} isolate-zygote-limit {limit})
            (when {refused}
              (isolate-zygote '(isolate))
              (pump-until (lambda () (eq (nth 1 (isolate-zygote '(isolate))) 'refused))))
            (isolate-spawn '(lambda () (while t)))
            (list (isolate-pooled-worker '(isolate) 'busy) (romacs--isolate-pooled)))"));
        assert_eq!(out, "(busy nil)", "isolate-pool-size {width}, isolate-zygote-limit {limit}");
        eval(&mut vm, "(isolate-kill-all)");
    }
}

/// A command's idle worker is no way past the pool's width either.
#[test]
fn an_idle_worker_is_none_while_the_pool_is_at_its_width() {
    let mut vm = vm("t");
    let out = eval(&mut vm, "(let ((isolate-zygote-warm-functions
                   '((isolate . (lambda () (setq timer-list (cons 'zygote-test-timer timer-list)))))))
        (setq isolate-pool-size 1)
        (isolate-zygote '(isolate))
        (pump-until (lambda () (eq (nth 1 (isolate-zygote '(isolate))) 'refused)))
        (isolate-warm '(isolate))
        (let ((idle (pump-until (lambda () (isolate-idle-worker '(isolate))))))
          (isolate-spawn '(lambda () (while t)))
          (list idle (null (isolate-idle-worker '(isolate))))))");
    assert_eq!(out, "(t t)");
    eval(&mut vm, "(isolate-kill-all)");
}

/// A pool worker chosen before others filled the pool takes no job past
/// its width; a caller's own worker is not the pool's.
#[test]
fn a_worker_chosen_before_the_pool_filled_is_refused() {
    for zygotes in ["nil", "t"] {
        let mut vm = vm(zygotes);
        let out = eval(&mut vm, "(progn
            (setq isolate-pool-size 1 isolate-zygote-limit 2 own (isolate-create)
                  chosen (isolate-pooled-worker '(isolate) 'busy))
            (when isolate-zygotes (isolate-spawn '(lambda () (while t))))
            (unless isolate-zygotes (setq isolate-pool-size 2) (isolate-spawn '(lambda () (while t))) (setq isolate-pool-size 1))
            (list (condition-case err (progn (isolate-spawn 'list 'late :isolate chosen) 'ran) (error (car err)))
                  (isolate-await (isolate-spawn 'list 'own :isolate own) 20)))");
        assert_eq!(out, "(isolate-queue-full (own))", "isolate-zygotes {zygotes}");
        eval(&mut vm, "(isolate-kill-all)");
    }
}

/// A quit on the way to a job's callbacks loses none of them, and each
/// still runs where a quit can end it.
#[test]
fn a_quit_before_the_callbacks_run_loses_none() {
    for function in ["romacs--isolate-each", "romacs--isolate-notify"] {
        let mut vm = vm("nil");
        let out = eval(&mut vm, &format!("(let ((job (isolate-spawn 'list 'a)))
            (setq quits 1 heard nil real (symbol-function '{function}))
            (isolate-on-done job (lambda (_) (push (list 'first inhibit-quit) heard) (signal 'quit nil)))
            (isolate-on-done job (lambda (_) (push (list 'second inhibit-quit) heard)))
            (fset '{function} (lambda (&rest args)
                                (when (and (not inhibit-quit) (> quits 0)) (setq quits 0) (signal 'quit nil))
                                (apply real args)))
            (list (condition-case nil (pump-until (lambda () (isolate-future-done-p job))) (quit 'quit))
                  (reverse heard)))"));
        assert_eq!(out, "(quit ((first nil) (second nil)))", "{function}");
        eval(&mut vm, "(isolate-kill-all)");
    }
}

/// A job waiting behind one that is cancelled runs at once if it has room.
#[test]
fn cancelling_a_waiting_job_lets_the_next_one_run() {
    let mut vm = vm("t");
    let out = eval(&mut vm, "(progn
        (setq isolate-pool-size 2 isolate-zygote-limit 1)
        (isolate-spawn '(lambda () (while t)))
        (setq head (isolate-spawn 'list 'head :require '(isolate)) next (isolate-spawn 'list 'next))
        (let ((held (null (isolate-future-isolate next))))
          (isolate-future-cancel head)
          (list held (aref head 3) (null (isolate-future-isolate next)))))");
    assert_eq!(out, "(t cancelled nil)");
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
