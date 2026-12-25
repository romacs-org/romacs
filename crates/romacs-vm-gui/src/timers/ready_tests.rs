//! Work ready at idle runs before the idle collection, with a parking host
//! (`Vm::set_host_parking`), whose idle pass leaves ripe timers and process
//! output to their own turns (`idle_turns`): each sees `gcs-done` as it was,
//! and the next quiet pass collects.
use super::*;

/// A session whose idle collection is due on its first quiet pass: enough
/// allocated (a tenth of a 16 MB trigger), no delay, no message waiting.
/// Its value is `gcs-done` then.
fn due_collection(name: &str, setup: &str) -> (Vm, i64) {
    let (mut vm, loadup) = crate::test_world::chain(crate::test_world::Boot { echo_area: true, ..crate::test_world::Boot::LOADUP });
    crate::test_home::private_home(&mut vm, name);
    crate::startup::resume_loadup(&mut vm, loadup).unwrap();
    vm.set_gc_stress(0);
    vm.set_host_parking(true);
    // The command loop's Lisp half, as a session's first key installs it.
    vm.eval_source("(read-event nil nil 0)").unwrap();
    vm.eval_source("(setq timer-list nil timer-idle-list nil seen nil gc-cons-threshold 16000000 gc-cons-percentage nil
                          romacs-gc-idle-delay 0 romacs-gc-idle-factor 10)").unwrap();
    vm.collect_garbage();
    vm.eval_source(setup).unwrap();
    let done = vm.eval_source("(progn (dotimes (_ 20000) (make-list 10 nil)) (message nil) gcs-done)").unwrap();
    let done = done.display().unwrap().parse().unwrap();
    vm.timer_stop_idle();
    (vm, done)
}

/// Idle passes until a quiet one, the collection's, at most a few:
/// `gcs-done` then, and what the ready work saw.
fn until_quiet(vm: &mut Vm) -> (i64, String) {
    let mut waits = romacs_vm_gui::turn_waits::TurnWaits::default();
    for _ in 0..8 {
        if !idle_turns(vm, &mut waits, false).unwrap().ran { break; }
    }
    assert!(waits.is_empty(), "nothing parked");
    let mut printed = |source: &str| vm.eval_source(source).unwrap().display().unwrap();
    (printed("gcs-done").parse().unwrap(), printed("seen"))
}

#[test]
fn a_ripe_timer_runs_before_the_idle_collection() {
    std::thread::Builder::new().stack_size(64 << 20).spawn(|| {
        let (mut vm, done) = due_collection("timers-ready-timer", "(run-with-timer 0 nil (lambda () (setq seen gcs-done)))");
        let (after, seen) = until_quiet(&mut vm);
        assert_eq!(seen, done.to_string(), "the timer ran before the collection");
        assert_eq!(after, done + 1, "the quiet pass after it collected once");
    }).unwrap().join().unwrap();
}

#[test]
fn ready_process_output_runs_before_the_idle_collection() {
    std::thread::Builder::new().stack_size(64 << 20).spawn(|| {
        let (mut vm, done) = due_collection("timers-ready-process",
            "(make-process :name \"ready\" :command '(\"sh\" \"-c\" \"printf hi; exec sleep 30\") :noquery t
                           :sentinel #'ignore :filter (lambda (_process _output) (setq seen gcs-done)))");
        output_ready(&mut vm);
        let (after, seen) = until_quiet(&mut vm);
        vm.eval_source("(delete-process \"ready\")").unwrap();
        assert_eq!(seen, done.to_string(), "the filter ran before the collection");
        assert_eq!(after, done + 1, "the quiet pass after it collected once");
    }).unwrap().join().unwrap();
}

#[test]
fn a_runnable_turn_precedes_the_idle_collection_but_a_sleeping_one_does_not() {
    use romacs_core::{Wait, Woke};
    use std::time::Instant;

    std::thread::Builder::new().stack_size(64 << 20).spawn(|| {
        let (mut vm, done) = due_collection("timers-ready-command", "nil");
        let mut waits = romacs_vm_gui::turn_waits::TurnWaits::default();
        let id = waits.next_id();
        let now = Instant::now();
        waits.park(id, Wait::Poll { fds: vec![], deadline: Some(now) });
        let count = |vm: &mut Vm| vm.eval_source("gcs-done").unwrap().display().unwrap();
        idle_turns(&mut vm, &mut waits, false).unwrap();
        assert_eq!(count(&mut vm), done.to_string());
        assert_eq!(waits.take_ready(now, &[], &[]), vec![(id, Woke::Polled(vec![]))]);
        waits.park(id, Wait::Poll { fds: vec![], deadline: Some(now + Duration::from_mins(1)) });
        idle_turns(&mut vm, &mut waits, false).unwrap();
        assert_eq!(count(&mut vm), (done + 1).to_string());
        assert!(waits.take_ready(now, &[], &[]).is_empty());
    }).unwrap().join().unwrap();
}

/// The first timer checks for input just as a key becomes available.
/// Looking for a key between turns only reports its arrival.
struct Arrival(bool);

impl romacs_vm::HostInput for Arrival {
    fn input_pending(&mut self) -> bool { self.0 = true; true }
    fn key_pending(&mut self) -> bool { self.0 }
    fn redisplay(&mut self, _: romacs_vm::HostFrame) -> Result<Vec<romacs_vm::WindowEnd>, String> { Ok(vec![]) }
    fn next_event(&mut self, _: Option<Duration>) -> Result<romacs_vm::HostEvent, String> {
        panic!("timer servicing must not consume the key")
    }
}

#[test]
fn a_key_arriving_during_a_timer_defers_the_other_ripe_timers() {
    std::thread::Builder::new().stack_size(64 << 20).spawn(|| {
        let (mut vm, _) = due_collection("timers-arriving-key",
            "(dotimes (_ 3) (run-with-timer 0 nil (lambda () (push (input-pending-p) seen))))");
        let mut waits = romacs_vm_gui::turn_waits::TurnWaits::default();
        vm.set_host_input(Some(Box::new(Arrival(false))));
        assert!(timer_turns(&mut vm, &mut waits).unwrap());
        vm.set_host_input(None);
        assert_eq!(vm.eval_source("seen").unwrap().display().unwrap(), "(t)");
        assert!(timer_turns(&mut vm, &mut waits).unwrap());
        assert_eq!(vm.eval_source("seen").unwrap().display().unwrap(), "(nil nil t)");
        assert!(!timer_turns(&mut vm, &mut waits).unwrap());
    }).unwrap().join().unwrap();
}

fn output_ready(vm: &mut Vm) {
    // Its output is ready before the pass: the wait wakes for it.
    let (_keys, input) = crossbeam_channel::bounded::<InputEvent>(1);
    let (_native, native) = crossbeam_channel::bounded::<()>(1);
    let fds = vm.process_wait_fds();
    assert!(matches!(crate::host_wait::wait(&input, &native, Some(Duration::from_secs(5)), &fds), crate::host_wait::Wake::Process));
}

#[test]
fn continuous_filter_and_keyboard_input_still_give_a_timer_a_turn() {
    std::thread::Builder::new().stack_size(64 << 20).spawn(|| {
        let (mut vm, _) = due_collection("timers-stream-key", r#"
          (make-process :name "ready" :command '("sh" "-c" "printf hi; exec sleep 30") :noquery t
                        :sentinel #'ignore :filter (lambda (_process _output) (push (input-pending-p) seen)))
          (dotimes (_ 3) (run-with-timer 0 nil (lambda () (push 'timer seen))))"#);
        output_ready(&mut vm);
        let mut waits = romacs_vm_gui::turn_waits::TurnWaits::default();
        vm.set_host_input(Some(Box::new(Arrival(false))));
        assert!(ready_turns(&mut vm, &mut waits).unwrap());
        vm.set_host_input(None);
        vm.eval_source("(delete-process \"ready\")").unwrap();
        assert_eq!(vm.eval_source("seen").unwrap().display().unwrap(), "(timer t)");
        assert!(timer_turns(&mut vm, &mut waits).unwrap());
        assert_eq!(vm.eval_source("seen").unwrap().display().unwrap(), "(timer timer timer t)");
    }).unwrap().join().unwrap();
}

/// Input that waits: the host answers its events in turn.
struct Waiting(std::collections::VecDeque<romacs_vm::HostEvent>);
impl romacs_vm::HostInput for Waiting {
    fn input_pending(&mut self) -> bool { !self.0.is_empty() }
    fn redisplay(&mut self, _: romacs_vm::HostFrame) -> Result<Vec<romacs_vm::WindowEnd>, String> { Ok(vec![]) }
    fn next_event(&mut self, _: Option<Duration>) -> Result<romacs_vm::HostEvent, String> {
        self.0.pop_front().ok_or_else(|| "no input waits".into())
    }
}

/// What the keys EVENTS and a ripe timer did, last first: x's command is BODY,
/// and y's translation to x reads a key of its own.
fn order(events: Vec<romacs_vm::HostEvent>, body: &'static str) -> String {
    std::thread::Builder::new().stack_size(64 << 20).spawn(move || order_here(events, body)).unwrap().join().unwrap()
}
fn order_here(events: Vec<romacs_vm::HostEvent>, body: &str) -> String {
    let (mut vm, _) = due_collection("timers-waiting-key", &format!(
        "(defun tick () (run-with-timer 0 nil (lambda () (push 'timer seen))))
         (global-set-key \"x\" (lambda () (interactive) {body} (push 'key seen)))
         (define-key key-translation-map \"y\" (lambda (_) (tick) (read-event) (push 'read seen) [?x]))
         {}", if body.is_empty() { "(tick)" } else { "" }));
    vm.set_host_parking(true);
    let mut waits = romacs_vm_gui::turn_waits::TurnWaits::default();
    vm.set_host_input(Some(Box::new(Waiting(events.into()))));
    vm.run_command_turn(waits.next_id()).unwrap();
    timer_turns(&mut vm, &mut waits).unwrap();
    vm.set_host_input(None);
    vm.eval_source("seen").unwrap().display().unwrap()
}

const X: romacs_vm::HostEvent = romacs_vm::HostEvent::Key(romacs_vm::CommandEvent::Character(120));

/// A timer the key's own command ran could not park: a slow file call in it
/// held the key up.
#[test]
fn a_commands_waiting_key_is_read_before_a_ripe_timer_runs() {
    assert_eq!(order(vec![X], ""), "(timer key)");
}

/// An event that is no input keeps the key first.
#[test]
fn a_key_behind_a_focus_event_is_read_before_a_ripe_timer_runs() {
    assert_eq!(order(vec![romacs_vm::HostEvent::Focus(true), X], ""), "(timer key)");
}

/// Input that yields nothing holds no timer up, and neither does a command's
/// own read or recursive edit, which no host loop serves while keys keep
/// coming.
#[test]
fn input_that_yields_nothing_holds_no_timer_up() {
    assert_eq!(order(vec![romacs_vm::HostEvent::Timeout, X], ""), "(key timer)");
}
#[test]
fn a_commands_own_read_holds_no_timer_up() {
    assert_eq!(order(vec![X, X], "(tick) (read-event)"), "(key timer)");
}
#[test]
fn a_recursive_edit_holds_no_timer_up() {
    assert_eq!(order(vec![X, X], "(if (= (recursion-depth) 0) (progn (tick) (recursive-edit))
        (push 'inner seen) (exit-recursive-edit))"), "(key inner timer)");
}
#[test]
fn a_key_translations_read_holds_no_timer_up() {
    let y = romacs_vm::HostEvent::Key(romacs_vm::CommandEvent::Character(121));
    assert_eq!(order(vec![y, X], "(ignore)"), "(key read timer)");
}
