//! `top-level` from Lisp a host runs outside a command (keyboard.c
//! `command_loop_2`'s catch, which holds whatever `read_char` runs while it
//! waits): a timer, a process filter, the idle round, a redisplay's hook, a
//! special event, a turn that parked first, a debug event found while idle.
//! Each enters a recursive edit, as the debugger does, and reads `top-level`
//! there.
use romacs_core::{Step, TurnId, Wait, Woke};
use romacs_vm::Vm;
include!("support/eval_ok.rs");
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
#[path = "support/own_test.rs"]
mod own_test;

/// `t-dig` notes how far it got. Its second key, `exit-recursive-edit`, is
/// read only when `top-level` left it where it was.
const SETUP: &str = "(progn
  (defvar t-log nil)
  (defun t-dig (&rest _)
    (push 'in t-log)
    (recursive-edit)
    (push 'resumed t-log))
  (defun t-arm () (setq t-log nil unread-command-events (list 'f9 'f12)))
  (global-set-key [f9] 'top-level)
  (global-set-key [f12] 'exit-recursive-edit)
  (setq timer-list nil timer-idle-list nil
        command-error-function (lambda (data &rest _) (push (car data) t-log))
        top-level '(push 'top t-log)))";

/// A host's VM, and RUN's way into `t-dig` tried twice in a row: each time
/// `top-level` leaves it, once, for the loop's outer level.
fn leaves(setup: &str, mut run: impl FnMut(&mut Vm)) {
    let mut vm = gnu_lisp::gnu_lisp(&[]);
    vm.set_host_parking(true);
    eval(&mut vm, SETUP);
    for round in 1..=2 {
        eval(&mut vm, "(t-arm)");
        eval(&mut vm, setup);
        run(&mut vm);
        assert_eq!(eval(&mut vm, "(list (reverse t-log) (recursion-depth) unread-command-events)"), "((in top) 0 (f12))", "round {round}");
    }
}

#[test]
fn a_timer_turn_is_left_for_the_top_level() {
    leaves("(run-with-timer 0 nil #'t-dig)", |vm| {
        assert_eq!(vm.run_timer_turn(TurnId(1)).unwrap(), Some(Step::Done), "it ran: the host redisplays");
    });
}

#[test]
fn a_process_turn_is_left_for_the_top_level() {
    leaves("(make-process :name \"p\" :command '(\"echo\" \"hi\") :connection-type 'pipe :noquery t
                          :sentinel #'ignore :filter #'t-dig)", |vm| {
        let end = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while eval(vm, "t-log") == "nil" {
            assert!(std::time::Instant::now() < end, "the filter never ran");
            vm.run_process_turn(TurnId(1)).unwrap();
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
    });
}

/// A host that parks no turns: the idle round runs the timer itself.
#[test]
fn an_idle_round_is_left_for_the_top_level() {
    leaves("(run-with-timer 0 nil #'t-dig)", |vm| {
        vm.set_host_parking(false);
        assert_eq!(vm.idle_round(false).unwrap(), None, "it ran, and the host looks again");
    });
}

#[test]
fn a_redisplay_turn_is_left_for_the_top_level() {
    leaves("(progn (add-hook 'window-state-change-functions #'t-dig) (split-window))", |vm| {
        assert_eq!(vm.run_redisplay_turn(TurnId(1)).unwrap(), None);
    });
}

#[test]
fn a_special_event_is_left_for_the_top_level() {
    leaves("(define-key special-event-map [focus-in] (lambda () (interactive) (t-dig)))", |vm| {
        vm.focus_root(vm.selected_root_id(), true).unwrap();
    });
}

/// The catch waits with the turn: it is there when the turn goes on.
#[test]
fn a_turn_that_parked_is_left_for_the_top_level() {
    leaves("(run-with-timer 0 nil (lambda () (sleep-for 0.01) (t-dig)))", |vm| {
        let mut step = vm.run_timer_turn(TurnId(1)).unwrap().expect("a ripe timer");
        assert!(matches!(step, Step::Waiting(_)), "it parks at its sleep");
        while let Step::Waiting(Wait::Poll { fds, deadline }) = &step {
            if let Some(at) = deadline { std::thread::sleep(at.saturating_duration_since(std::time::Instant::now())); }
            step = vm.resume_turn(TurnId(1), Woke::Polled(vec![0; fds.len()])).unwrap();
        }
    });
}

/// SIGUSR2 sent to this process, and counted: `debug-on-event` waits.
fn debug_signal(vm: &Vm) {
    assert!(!vm.debug_event_waiting());
    rustix::process::kill_process(rustix::process::getpid(), rustix::process::Signal::USR2).unwrap();
    let end = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while !vm.debug_event_waiting() {
        assert!(std::time::Instant::now() < end, "the signal arrived");
        std::thread::yield_now();
    }
}

/// The loop's own look at the signal, busy as a host's is.
fn run_debug_event(vm: &mut Vm) {
    vm.enter_non_command_busy();
    vm.run_debug_event().unwrap();
    vm.leave_busy();
    assert!(!vm.debug_event_waiting(), "taken once");
}

const DEBUGS: &str = "(setq debug-on-event 'sigusr2 debugger #'t-dig)";

/// SIGUSR2 while the host's loop waits: the debugger it enters is left as
/// one a callback entered.
#[test]
fn a_debug_event_while_idle_is_left_for_the_top_level() {
    if !own_test::alone(module_path!(), "a_debug_event_while_idle_is_left_for_the_top_level") { return; }
    romacs_vm::host::catch_user_signals().unwrap();
    leaves(DEBUGS, |vm| {
        debug_signal(vm);
        run_debug_event(vm);
    });
}

/// The signal came after the loop looked for it: the turn entered next does
/// not take it before its catch stands.
#[test]
fn a_debug_event_as_a_turn_begins_waits_for_its_catch() {
    if !own_test::alone(module_path!(), "a_debug_event_as_a_turn_begins_waits_for_its_catch") { return; }
    romacs_vm::host::catch_user_signals().unwrap();
    leaves(&format!("(progn {DEBUGS} (run-with-timer 0 nil (lambda () (dotimes (_ 1000000)) (push 'ran t-log))))"), |vm| {
        debug_signal(vm);
        vm.enter_non_command_busy();
        assert_eq!(vm.run_timer_turn(TurnId(1)).unwrap(), Some(Step::Done));
        vm.leave_busy();
        assert!(!vm.debug_event_waiting(), "the timer's loop was broken by it");
    });
    leaves(DEBUGS, |vm| {
        debug_signal(vm);
        vm.enter_non_command_busy();
        vm.idle_round(false).unwrap();
        vm.leave_busy();
        if vm.debug_event_waiting() { run_debug_event(vm); }
    });
}

/// In the display's own Lisp the signal waits: a debugger entered in the
/// middle of a redisplay could not show itself.
#[test]
fn a_debug_event_waits_for_the_display_s_own_lisp_to_end() {
    if !own_test::alone(module_path!(), "a_debug_event_waits_for_the_display_s_own_lisp_to_end") { return; }
    romacs_vm::host::catch_user_signals().unwrap();
    let mut vm = gnu_lisp::gnu_lisp(&[]);
    vm.set_host_parking(true);
    eval(&mut vm, SETUP);
    eval(&mut vm, "(progn (setq debug-on-event 'sigusr2 debugger (lambda (&rest _) (push 'debugger t-log)))
        (add-hook 'window-state-change-functions (lambda (_) (dotimes (_ 1000000)) (push 'ran t-log)))
        (split-window))");
    // A new VM starts busy, as in a command; the GUI clears that before its loop.
    vm.leave_busy();
    debug_signal(&vm);
    assert_eq!(vm.run_redisplay_turn(TurnId(1)).unwrap(), None);
    assert_eq!(eval(&mut vm, "t-log"), "(ran)");
    assert!(vm.debug_event_waiting(), "it is the loop's");
}

/// SIGUSR2 to this process once a call it is to break has begun.
fn signal_soon() -> std::thread::JoinHandle<()> {
    std::thread::spawn(|| {
        std::thread::sleep(std::time::Duration::from_millis(100));
        rustix::process::kill_process(rustix::process::getpid(), rustix::process::Signal::USR2).unwrap();
    })
}

/// Lisp the host calls with no catch, as redisplay's, is broken all the same.
#[test]
fn a_debug_event_breaks_a_call_without_a_catch() {
    if !own_test::alone(module_path!(), "a_debug_event_breaks_a_call_without_a_catch") { return; }
    romacs_vm::host::catch_user_signals().unwrap();
    let mut vm = gnu_lisp::gnu_lisp(&[]);
    vm.set_host_parking(true);
    eval(&mut vm, "(progn (setq debug-on-event 'sigusr2 debugger #'ignore)
        (defun t-stuck () (let ((end (+ (float-time) 10))) (while (< (float-time) end)) 'ran-on)))");
    let sender = signal_soon();
    vm.enter_non_command_busy();
    let got = eval(&mut vm, "(condition-case nil (t-stuck) (quit 'broken))");
    vm.leave_busy();
    sender.join().unwrap();
    assert_eq!(got, "broken");
}

/// A C-g already pending ends no more than itself: the signal's debugger is
/// entered, and the one quit was both.
#[test]
fn a_pending_quit_does_not_lose_a_debug_event() {
    if !own_test::alone(module_path!(), "a_pending_quit_does_not_lose_a_debug_event") { return; }
    romacs_vm::host::catch_user_signals().unwrap();
    leaves(DEBUGS, |vm| {
        eval(vm, "(let ((inhibit-quit t)) (setq quit-flag t) nil)");
        debug_signal(vm);
        run_debug_event(vm);
        assert!(!vm.take_quit_key(), "no second quit is left");
    });
}
