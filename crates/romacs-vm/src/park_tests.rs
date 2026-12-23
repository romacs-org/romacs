//! A parked turn's waits as the host sees them (`park.rs`): a synchronous
//! child's, and the process's signals left with the state that runs.
use super::*;
use crate::quit::QuitSignal;
use romacs_core::{Step, TurnId, Wait, Woke};
use std::sync::Arc;

fn show(vm: &mut Vm, src: &str) -> String {
    match vm.eval_source_raw(src) {
        Ok(v) => vm.display(v).unwrap_or_else(|e| format!("DISPLAY-ERROR {e}")),
        Err(e) => format!("ERROR {e}"),
    }
}

/// The host's side of STEP's wait: its descriptors polled until its deadline.
fn host_wait(step: &Step) -> Woke {
    let Step::Waiting(Wait::Poll { fds, deadline }) = step else { panic!("a turn waits on a poll: {step:?}") };
    let left = deadline.map(|end| end.saturating_duration_since(std::time::Instant::now()));
    Woke::Polled(crate::subprocess::poll(fds, left).expect("the host's poll"))
}

#[test]
fn call_process_parks_its_turn_until_the_child_ends() {
    let mut vm = Vm::new();
    let id = TurnId(1);
    let mut step = vm.run_turn(id, r#"(setq t-c (romacs--call-process-run '("sh" "-c" "sleep 0.1; printf hi") nil "/" "/dev/null" t nil t (cons nil nil)))"#).unwrap();
    let mut parks = 0;
    while step != Step::Done {
        parks += 1;
        assert!(!vm.subprocesses.is_empty(), "a world save refuses while the child is waited for");
        show(&mut vm, "(garbage-collect)");
        step = vm.resume_turn(id, host_wait(&step)).unwrap();
    }
    assert!(parks >= 2, "the output and the child's end each woke the turn: {parks}");
    assert_eq!(show(&mut vm, "t-c"), "(0 . \"hi\")");
    assert!(vm.subprocesses.is_empty(), "the child was reaped and its wait taken");
}

#[test]
fn the_state_beside_a_parked_turn_takes_the_process_signals() {
    let mut vm = Vm::new();
    let id = TurnId(2);
    let step = vm.run_turn(id, "(accept-process-output nil 0.02)").unwrap();
    assert!(matches!(step, Step::Waiting(_)), "{step:?}");
    assert!(vm.mutator.process_signals, "the main state takes SIGINT, the call deadline and debug events");
    let mut step = step;
    while step != Step::Done { step = vm.resume_turn(id, host_wait(&step)).unwrap(); }
    assert!(vm.mutator.process_signals);
}

/// A turn runs in the busy state it parked in, whatever the host's own
/// was between, which it gets back as each run settles.
#[test]
fn a_parked_turn_resumes_in_its_own_busy_state() {
    use crate::quit::BusyState;
    let mut vm = Vm::new();
    vm.share_quit_signal(Arc::new(QuitSignal::new()));
    vm.enter_busy();
    let id = TurnId(4);
    let step = vm.run_turn(id, "(condition-case nil (accept-process-output nil 5) (quit nil))").unwrap();
    let Step::Waiting(Wait::Poll { fds, .. }) = step else { panic!("{step:?}") };
    assert_eq!(vm.owner_turns.waiting[&id].busy, Some(BusyState::Command));
    vm.leave_busy();
    // Woken early, it parks again from its continuation, which ran busy.
    let step = vm.resume_turn(id, Woke::Polled(vec![0; fds.len()])).unwrap();
    assert!(matches!(step, Step::Waiting(_)), "{step:?}");
    assert_eq!(vm.owner_turns.waiting[&id].busy, Some(BusyState::Command), "the turn ran in its own state");
    assert_eq!(vm.mutator.quit.busy_state(), BusyState::Idle, "the host's state is back");
    assert_eq!(vm.resume_turn(id, Woke::Quit).unwrap(), Step::Done);
    assert_eq!(vm.mutator.quit.busy_state(), BusyState::Idle);
}

#[test]
fn refused_quittable_call_keeps_the_timer_quit_state_in_its_handler() {
    use crate::quit::BusyState;
    let mut vm = Vm::new();
    vm.share_quit_signal(Arc::new(QuitSignal::new()));
    // Lower the limit at depth so admission fails on the protected call itself.
    vm.eval_source_raw("(defun descend (n)
        (if (> n 0) (descend (1- n))
          (let ((max-lisp-eval-depth 100))
            (romacs--call-quittable #'identity 42))))").unwrap();
    vm.enter_non_command_busy();
    let id = TurnId(6);
    let step = vm.run_turn(id, "(condition-case nil (descend 110)
        (excessive-lisp-nesting
         (condition-case nil (accept-process-output nil 60) (quit nil))))").unwrap();
    assert!(matches!(step, Step::Waiting(_)), "{step:?}");
    assert_eq!(vm.owner_turns.waiting[&id].busy, Some(BusyState::NonCommand { defer_first: true }));
    assert_eq!(vm.resume_turn(id, Woke::Quit).unwrap(), Step::Done);
}

#[test]
fn a_quittable_call_in_a_timer_restores_the_timer_on_return_and_quit() {
    use crate::quit::BusyState;
    let mut vm = Vm::new();
    vm.share_quit_signal(Arc::new(QuitSignal::new()));
    vm.enter_non_command_busy();
    assert_eq!(show(&mut vm, "(romacs--call-quittable #'list 1 2)"), "(1 2)");
    assert!(!vm.quit_signal().interrupt(), "the timer still defers its first C-g");
    let timer = BusyState::NonCommand { defer_first: false };
    let id = TurnId(5);
    let step = vm.run_turn(id, "(condition-case nil
        (romacs--call-quittable #'accept-process-output nil 60)
      (quit (condition-case nil (accept-process-output nil 60) (quit nil))))").unwrap();
    assert!(matches!(step, Step::Waiting(_)), "{step:?}");
    assert_eq!(vm.owner_turns.waiting[&id].busy, Some(BusyState::Command));
    assert_eq!(vm.mutator.quit.busy_state(), timer);
    let step = vm.resume_turn(id, Woke::Quit).unwrap();
    assert!(matches!(step, Step::Waiting(_)), "{step:?}");
    assert_eq!(vm.owner_turns.waiting[&id].busy, Some(timer), "the handler runs in the original timer scope");
    assert_eq!(vm.resume_turn(id, Woke::Quit).unwrap(), Step::Done);
}

fn expired_claim_wait(holder: TurnId, waiter: TurnId, next: TurnId) -> (Vm, romacs_core::ClaimKey) {
    use crate::host::call_deadline;
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source_raw(r#"(make-indirect-buffer (set-buffer (get-buffer-create "trial")) "view")"#).unwrap();
    let held = vm.run_turn(holder, r#"(progn (insert "a") (condition-case nil (sleep-for 60) (quit nil)))"#).unwrap();
    assert!(matches!(held, Step::Waiting(Wait::Poll { .. })), "{held:?}");
    let waiting = vm.run_turn(waiter, r#"(condition-case nil
        (unwind-protect
            (progn
              (with-current-buffer (get-buffer-create "prior") (insert "p"))
              (romacs--call-deadline 17 60000)
              (with-current-buffer "view" (insert "b")))
          (romacs--call-deadline nil))
      (quit (setq result 'expired) (condition-case nil (sleep-for 60) (quit nil))))"#).unwrap();
    let Step::Waiting(Wait::ClaimUntil { key, deadline }) = waiting else {
        panic!("the claim must publish the call deadline: {waiting:?}");
    };
    assert_eq!(deadline, vm.owner_turns.waiting[&waiter].call_deadline.unwrap().at());
    assert_eq!(vm.run_turn(next, r#"(with-current-buffer "trial" (insert "c"))"#).unwrap(), Step::Waiting(Wait::Claim(key)));
    assert!(vm.resume_turn(next, Woke::ClaimDeadline).is_err());

    // Make the suspended budget due without racing the evaluator against a timer.
    let signal = vm.quit_signal();
    call_deadline::arm(signal.clone(), 17, std::time::Duration::ZERO).unwrap();
    vm.owner_turns.waiting.get_mut(&waiter).unwrap().call_deadline = call_deadline::suspend(&signal);
    (vm, key)
}

#[test]
fn a_claim_deadline_quits_the_waiter_and_withdraws_it_before_handoff() {
    if !crate::alone_tests::in_child() { return; }
    let (holder, waiter, next) = (TurnId(1), TurnId(2), TurnId(3));
    let (mut vm, key) = expired_claim_wait(holder, waiter, next);
    let caught = vm.resume_turn(waiter, Woke::ClaimDeadline).unwrap();
    assert!(matches!(caught, Step::Waiting(Wait::Poll { .. })), "{caught:?}");
    assert_eq!(show(&mut vm, "(list result (buffer-string))"), r#"(expired "a")"#);
    // The waiter is still alive, so end-of-turn cleanup cannot hide a stale entry.
    assert_eq!(vm.resume_turn(holder, Woke::Quit).unwrap(), Step::Done);
    assert_eq!(vm.take_handed_turns(), vec![(next, key)]);
    assert_eq!(vm.resume_turn(next, Woke::Claimed(key)).unwrap(), Step::Done);
    assert_eq!(show(&mut vm, "(buffer-string)"), r#""ac""#);
    assert_eq!(vm.resume_turn(waiter, Woke::Quit).unwrap(), Step::Done);
}

#[test]
fn a_claim_deadline_after_handoff_passes_only_the_abandoned_claim_on() {
    enum Wake { SamePass, Claimed, Quit }
    if !crate::alone_tests::in_child() { return; }
    for wake in [Wake::SamePass, Wake::Claimed, Wake::Quit] {
        let (holder, waiter, next) = (TurnId(1), TurnId(2), TurnId(3));
        let (mut vm, key) = expired_claim_wait(holder, waiter, next);
        assert_eq!(vm.resume_turn(holder, Woke::Quit).unwrap(), Step::Done);
        // In the same pass the host took both ready turns before the holder ended.
        if !matches!(wake, Wake::SamePass) {
            assert_eq!(vm.take_handed_turns(), [(waiter, key)]);
        }
        let woke = match wake {
            Wake::SamePass => Woke::ClaimDeadline,
            Wake::Claimed => Woke::Claimed(key),
            Wake::Quit => Woke::Quit,
        };
        let caught = vm.resume_turn(waiter, woke).unwrap();
        assert!(matches!(caught, Step::Waiting(Wait::Poll { .. })), "{caught:?}");
        assert_eq!(show(&mut vm, "result"), "expired");
        let mut handed = vm.take_handed_turns();
        // The host ignores a stale handoff to a turn now waiting on a poll.
        if matches!(wake, Wake::SamePass) { handed.retain(|&entry| entry != (waiter, key)); }
        assert_eq!(handed, [(next, key)]);
        let prior = vm.named_buffer("prior").unwrap().object_index_if().unwrap();
        assert_eq!(vm.claim_holder(prior), Some(waiter));
        assert_eq!(vm.resume_turn(next, Woke::Claimed(key)).unwrap(), Step::Done);
        assert_eq!(show(&mut vm, r#"(with-current-buffer "trial" (buffer-string))"#), r#""ac""#);
        assert_eq!(vm.resume_turn(waiter, Woke::Quit).unwrap(), Step::Done);
    }
}

#[test]
fn a_parked_turn_leaves_one_holder_of_the_quit_signal() {
    let mut vm = Vm::new();
    let signal = Arc::new(QuitSignal::new());
    vm.share_quit_signal(signal.clone());
    vm.enter_busy();
    let held = Arc::strong_count(&signal);
    let id = TurnId(3);
    let step = vm.run_turn(id, "(setq t-q (condition-case nil (accept-process-output nil 5) (quit 'quit)))").unwrap();
    assert!(matches!(step, Step::Waiting(_)), "{step:?}");
    assert_eq!(Arc::strong_count(&signal), held, "a parked turn holds no second reference, which `Vm::block` reads as a host sharing it");
    assert!(Arc::ptr_eq(&vm.mutator.quit, &signal), "the running state holds the host's signal");
    // A C-g while the turn waits reaches it at its resume, on the same signal.
    assert!(signal.interrupt());
    let started = std::time::Instant::now();
    let mut step = step;
    while step != Step::Done {
        let Step::Waiting(Wait::Poll { fds, .. }) = &step else { panic!("{step:?}") };
        step = vm.resume_turn(id, Woke::Polled(vec![0; fds.len()])).unwrap();
        assert!(started.elapsed() < std::time::Duration::from_secs(2), "the press never reached the resumed turn");
    }
    assert_eq!(show(&mut vm, "t-q"), "quit");
    assert_eq!(Arc::strong_count(&signal), held);
}


/// A command's wait parks the command loop's step: the step, the command's
/// turn and its owner hooks are continuations, so the turn resumes into the
/// command and closes once after it, however it ends: normally, by an error
/// after the resume, or by a quit at it. The step's typing ends with it and
/// the host's busy state is its own throughout.
#[test]
fn a_command_wait_parks_the_command_loop_step() {
    use crate::quit::BusyState;
    for (n, (tail, quit, value, end)) in [
        ("(setq t-ran 'ran)", false, "[f12]", "normal"),
        ("(error \"After the wait\")", false, "(err error)", "error"),
        ("(setq t-ran 'ran)", true, "quit", "quit"),
    ].into_iter().enumerate() {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.share_quit_signal(Arc::new(QuitSignal::new()));
        for form in [
            format!("(fset 't-wait (lambda () (interactive) (accept-process-output nil 0.05) {tail}))"),
            "(global-set-key [f12] 't-wait)".into(),
            "(fset 'owner--turn-start (lambda (kind _object) (setq t-log (cons (list 'start kind) t-log))))".into(),
            "(fset 'romacs-turn-end (lambda (kind outcome) (setq t-log (cons (list 'end kind (car outcome)) t-log))))".into(),
            "(setq t-log nil t-ran nil unread-command-events (list 'f12))".into(),
        ] {
            assert!(vm.eval_source_raw(&form).is_ok(), "{form}");
        }
        let id = TurnId(10 + n as u64);
        let mut step = vm.run_turn(id, "(setq t-k (condition-case err (romacs--command-loop-step) (error (list 'err (car err))) (quit 'quit)))").unwrap();
        assert!(matches!(step, Step::Waiting(_)), "the command's wait parked the step: {step:?}");
        assert_eq!(vm.owner_turns.waiting[&id].busy, Some(BusyState::Command), "the command parked busy");
        assert_eq!(vm.mutator.quit.busy_state(), BusyState::Idle, "the host is not");
        assert_eq!(show(&mut vm, "t-ran"), "nil");
        if quit { step = vm.resume_turn(id, Woke::Quit).unwrap(); }
        while step != Step::Done { step = vm.resume_turn(id, host_wait(&step)).unwrap(); }
        assert_eq!(show(&mut vm, "t-k"), value);
        assert_eq!(show(&mut vm, "(reverse t-log)"), format!("((start command) (end command {end}))"), "closed once");
        assert_eq!(vm.typing_steps(), 0, "the step's typing ended with its turn");
        assert_eq!(vm.mutator.quit.busy_state(), BusyState::Idle);
    }
}

#[test]
fn exit_stops_follow_the_parked_stack_across_another_turn() {
    for call in ["(t-leaf 41)", "(apply #'t-leaf '(41))"] {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.set_gc_moving(true);
        vm.set_gc_verify(true);
        vm.eval_source_raw(r"(progn
            (defvar t-events nil)
            (defun t-stop (&rest args)
              (setq t-events (cons args t-events))
              (list 'replaced (car (cdr args))))
            (defun t-leaf (v)
              (backtrace-debug 0 t 't-leaf)
              (sleep-for 0.02)
              (1+ v))
            (defun t-peer () (backtrace-debug 0 t 't-peer) 99))").unwrap();
        let id = TurnId(11);
        let source = format!("(setq t-result (let ((debugger #'t-stop)) {call}))");
        let mut step = vm.run_turn(id, &source).unwrap();
        assert!(matches!(step, Step::Waiting(_)), "{step:?}");
        assert!(!vm.call_hooks_active(), "a parked stack cannot arm its peer");
        let peer = "(progn (garbage-collect) (let ((debugger #'t-stop)) (t-peer)))";
        assert_eq!(vm.run_turn(TurnId(12), peer).unwrap(), Step::Done);
        while step != Step::Done {
            step = vm.resume_turn(id, host_wait(&step)).unwrap();
        }
        assert_eq!(show(&mut vm, "(list t-result t-events)"), "((replaced 42) ((exit 42) (exit 99)))");
        assert!(!vm.call_hooks_active());
    }
}

#[test]
fn startup_observation_follows_the_call_counter_across_turns() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source_raw("(progn (defun t-peer () 1) (defun t-resume () 2))").unwrap();
    vm.mutator.backtrace.observe();
    vm.sync_call_flags();
    let id = TurnId(11);
    let mut step = vm.run_turn(id, "(progn (sleep-for 0.02) (t-resume))").unwrap();
    assert!(matches!(step, Step::Waiting(_)), "{step:?}");
    let before = vm.mutator.backtrace.calls_entered();
    assert_eq!(vm.run_turn(TurnId(12), "(t-peer)").unwrap(), Step::Done);
    let after = vm.mutator.backtrace.calls_entered();
    assert!(after > before);
    while step != Step::Done {
        step = vm.resume_turn(id, host_wait(&step)).unwrap();
    }
    let calls = vm.mutator.backtrace.observed();
    vm.sync_call_flags();
    assert!(vm.mutator.backtrace.calls_entered() > after);
    let peer = vm.slot("t-peer");
    let resume = vm.slot("t-resume");
    assert_eq!(calls.into_iter().filter(|&s| s == peer || s == resume).collect::<Vec<_>>(), [peer, resume]);
}
