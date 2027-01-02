//! What runs while a command's turn waits, and what is left once it does
//! not: the send it quit, the keyboard macro it plays, and the timers its
//! wait runs.
use super::{events_turn, handed, host_in_a, polled_until, step_of, text, typed, wait_in_a, waiting_in_a};
use romacs_core::{Step, TurnId, Wait, Woke};
use romacs_vm::{CommandEvent, CommandStep};
use std::time::{Duration, Instant};

/// The end of input drops what a send that quit left, so the reader sees
/// less than was sent, never a text that looks complete.
#[test]
fn the_end_of_input_drops_the_rest_of_a_send_that_quit() {
    let (mut vm, keys, _) = host_in_a("nil");
    text(&mut vm, "(progn (setq t-count nil)
        (setq t-peer (make-process :name \"peer\" :connection-type 'pipe :noquery t :coding 'no-conversion
                       :command '(\"sh\" \"-c\" \"sleep 0.2; wc -c\")
                       :filter (lambda (_ s) (setq t-count (string-to-number s)))))
        (global-set-key [f8] (lambda () (interactive)
                               (process-send-string t-peer (make-string 1048576 ?z)))))");
    keys.press(CommandEvent::Named("f8".into()));
    let step = vm.run_command_turn(TurnId(2)).unwrap();
    assert!(matches!(step, CommandStep::Waiting(_)), "the send parks: {step:?}");
    let CommandStep::Ended(outcome) = vm.resume_command_turn(TurnId(2), Woke::Quit).unwrap() else { panic!("a quit ends the send") };
    assert_eq!(outcome.signal.map(|signal| signal.condition).as_deref(), Some("quit"));
    text(&mut vm, "(process-send-eof t-peer)");
    text(&mut vm, "(with-timeout (20) (while (not t-count) (accept-process-output t-peer 1)))");
    assert_eq!(text(&mut vm, "(< 0 t-count 1048576)"), "t", "the reader counted {}", text(&mut vm, "t-count"));
}

/// A key typed while a macro's command waits is the user's own: the turn it
/// runs sees no macro, and the macro goes on with its next event after.
#[test]
fn a_key_typed_while_a_macro_waits_takes_none_of_its_events() {
    let (mut vm, keys, _) = host_in_a("(execute-kbd-macro [f8 ?x ?y])");
    text(&mut vm, "(progn (setq t-index nil)
        (global-set-key [f8] (lambda () (interactive)
          (push executing-kbd-macro-index t-index) (sleep-for 0.05) (push executing-kbd-macro-index t-index)))
        (global-set-key [f11] (lambda () (interactive) (setq t-other (list 'typed executing-kbd-macro)))))");
    wait_in_a(&mut vm, &keys);
    keys.press(CommandEvent::Named("f11".into()));
    assert_eq!(step_of(vm.run_command_turn(TurnId(2)).unwrap()), Err(None), "the typed key runs");
    assert_eq!(text(&mut vm, "(list t-other (buffer-string) executing-kbd-macro)"), r#"((typed nil) "xyz" nil)"#);
    let step = vm.resume_command_turn(TurnId(1), Woke::Polled(Vec::new())).unwrap();
    assert_eq!(step_of(polled_until(&mut vm, 1, step, |_| false)), Err(None), "the macro ends");
    assert_eq!(text(&mut vm, "(list t-index (buffer-string) executing-kbd-macro)"), r#"((1 1) "xy!xyz" nil)"#);
}

/// What wakes a turn at STEP now, as the host samples it.
fn woken(step: &CommandStep) -> Option<Woke> {
    let CommandStep::Waiting(Wait::Poll { fds, deadline }) = step else { return None };
    let events = romacs_vm::poll_now(fds).unwrap();
    (events.iter().any(|&event| event != 0) || deadline.is_some_and(|at| at <= Instant::now())).then_some(Woke::Polled(events))
}

/// An older command's wait reads every process, but not the one a request
/// waits for: it ran the answer in its own turn, where the request's throw
/// has no catch and its log is claimed, and the request waited for ever.
#[test]
fn an_older_wait_leaves_a_request_its_answer() {
    let (mut vm, keys, _) = host_in_a("(while (not t-answer) (accept-process-output nil 5))");
    let body = r#"{"jsonrpc":"2.0","id":1,"result":"pong"}"#;
    let server = format!("read line; sleep 0.1; printf 'Content-Length: {}\\r\\n\\r\\n%s' '{body}'; exec sleep 30", body.len());
    text(&mut vm, &format!("(progn (require 'jsonrpc) (setq t-answer nil)
        (setq t-server (make-process :name \"server\" :connection-type 'pipe :noquery t :command (list \"sh\" \"-c\" {})))
        (setq t-conn (make-instance 'jsonrpc-process-connection :name \"server\" :process t-server))
        (global-set-key [f8] (lambda () (interactive) (setq t-answer (jsonrpc-request t-conn 'ping nil)))))",
        serde_json::to_string(&server).unwrap()));
    keys.press(CommandEvent::Named("f12".into()));
    let older = vm.run_command_turn(TurnId(1)).unwrap();
    keys.press(CommandEvent::Named("f8".into()));
    let mut turns = [(TurnId(1), older), (TurnId(2), vm.run_command_turn(TurnId(2)).unwrap())];
    let limit = Instant::now() + Duration::from_secs(5);
    while text(&mut vm, "t-answer") == "nil" && Instant::now() < limit {
        let sample = [woken(&turns[0].1), woken(&turns[1].1)];
        for ((id, step), woke) in turns.iter_mut().zip(sample) {
            if let Some(woke) = woke { *step = vm.resume_command_turn(*id, woke).unwrap(); }
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_eq!(text(&mut vm, "t-answer"), "\"pong\"", "{turns:?}");
    text(&mut vm, "(delete-process t-server)");
}

/// A timer that ran in a command's wait claimed the buffer it wrote for that
/// command (D3), so a key typed there waited for the command's end.
#[test]
fn a_buffer_a_timer_in_a_wait_wrote_stays_free() {
    let (mut vm, keys, _) = waiting_in_a("(sleep-for 30)");
    text(&mut vm, "(run-at-time 0 nil (lambda () (with-current-buffer (get-buffer-create \"t-C\") (insert \"T\"))))");
    let step = vm.resume_command_turn(TurnId(1), Woke::Polled(Vec::new())).unwrap();
    assert!(matches!(step, CommandStep::Waiting(Wait::Poll { .. })), "the command waits on: {step:?}");
    assert_eq!(text(&mut vm, "(with-current-buffer \"t-C\" (buffer-string))"), "\"T\"", "its wait ran the timer");
    text(&mut vm, "(switch-to-buffer \"t-C\")");
    assert!(events_turn(&mut vm, &keys, 11, typed("z")), "the key in t-C does not wait");
    assert!(text(&mut vm, "(buffer-string)").contains('z'), "the key landed");
    // Held by a peer, the buffer is waited for in line, and let go after.
    text(&mut vm, "(progn (erase-buffer)
        (global-set-key [f8] (lambda () (interactive) (insert \"P\") (sleep-for 0.01))))");
    keys.press(CommandEvent::Named("f8".into()));
    let peer = vm.run_command_turn(TurnId(12)).unwrap();
    assert!(matches!(peer, CommandStep::Waiting(Wait::Poll { .. })), "the peer holds t-C: {peer:?}");
    text(&mut vm, "(run-at-time 0 nil (lambda () (with-current-buffer \"t-C\" (goto-char (point-max)) (insert \"T\"))))");
    let step = vm.resume_command_turn(TurnId(1), Woke::Polled(Vec::new())).unwrap();
    assert!(matches!(step, CommandStep::Waiting(Wait::Claim(_))), "the timer waits for the peer: {step:?}");
    assert_eq!(step_of(polled_until(&mut vm, 12, peer, |_| false)), Err(None), "the peer ends");
    assert!(matches!(handed(&mut vm, 1), Ok(Wait::Poll { .. })), "the timer wrote, the command waits on");
    assert!(events_turn(&mut vm, &keys, 13, typed("z")), "nor does the key after it");
    assert_eq!(text(&mut vm, "(with-current-buffer \"t-C\" (and (= (buffer-size) 3) (string-match-p \"P.*T\" (buffer-string)) t))"), "t");
}

/// What a timer in a command's wait writes is its own through a wait of its
/// own: it held nothing there, so a key typed meanwhile ran and was lost.
#[test]
fn a_timer_in_a_wait_keeps_what_it_writes_until_it_ends() {
    let (mut vm, keys, _) = waiting_in_a("(sleep-for 30)");
    let written = |vm: &mut romacs_vm::Vm| text(vm, "(with-current-buffer \"t-C\" (buffer-string))");
    text(&mut vm, "(progn (switch-to-buffer (get-buffer-create \"t-C\"))
        (run-at-time 0 nil (lambda () (with-current-buffer \"t-C\"
          (insert \"draft\") (sleep-for 0.01) (erase-buffer) (insert \"done\")))))");
    let step = vm.resume_command_turn(TurnId(1), Woke::Polled(Vec::new())).unwrap();
    assert_eq!(written(&mut vm), "\"draft\"", "the timer waits: {step:?}");
    assert!(!events_turn(&mut vm, &keys, 2, typed("z")), "the key in t-C waits for the timer");
    let step = polled_until(&mut vm, 1, step, |vm| written(vm) == "\"done\"");
    assert!(matches!(step, CommandStep::Waiting(Wait::Poll { .. })), "the command waits on: {step:?}");
    assert_eq!(handed(&mut vm, 2), Err(None), "the timer's end let the key go in");
    let text = written(&mut vm);
    assert!(text.len() == 7 && text.contains("done") && text.contains('z'), "both are there: {text}");
}

/// An idle timer due while a command waits is the host's to run, in the
/// user's window: the command's wait ran it in its own.
#[test]
fn a_command_s_wait_leaves_the_idle_timers_to_the_host() {
    let (mut vm, _keys, _) = waiting_in_a("(sleep-for 30)");
    text(&mut vm, "(progn (setq t-idle nil t-b-window (split-window))
        (select-window t-b-window)
        (run-with-idle-timer 0 nil (lambda () (push (eq (selected-window) t-b-window) t-idle)))
        (romacs--timer-start-idle))");
    let step = vm.resume_command_turn(TurnId(1), Woke::Polled(Vec::new())).unwrap();
    assert!(matches!(step, CommandStep::Waiting(Wait::Poll { .. })), "the command waits on: {step:?}");
    assert_eq!(text(&mut vm, "t-idle"), "nil", "the wait ran no idle timer");
    assert_eq!(vm.run_timer_turn(TurnId(2)).unwrap(), Some(romacs_core::Step::Done), "the host runs it");
    assert_eq!(text(&mut vm, "t-idle"), "(t)");
}

/// The same when the write the timer waited for signals: the peer left the
/// buffer read-only.
#[test]
fn a_timer_s_failed_write_leaves_the_buffer_it_waited_for() {
    let (mut vm, keys, _) = waiting_in_a("(sleep-for 30)");
    text(&mut vm, "(progn (switch-to-buffer (get-buffer-create \"t-C\"))
        (global-set-key [f8] (lambda () (interactive) (insert \"P\") (sleep-for 0.01) (setq buffer-read-only t))))");
    keys.press(CommandEvent::Named("f8".into()));
    let peer = vm.run_command_turn(TurnId(2)).unwrap();
    text(&mut vm, "(run-at-time 0 nil (lambda () (with-current-buffer \"t-C\" (insert \"T\"))))");
    let step = vm.resume_command_turn(TurnId(1), Woke::Polled(Vec::new())).unwrap();
    assert!(matches!(step, CommandStep::Waiting(Wait::Claim(_))), "the timer waits for the peer: {step:?}");
    assert_eq!(step_of(polled_until(&mut vm, 2, peer, |_| false)), Err(None), "the peer ends");
    assert!(matches!(handed(&mut vm, 1), Ok(Wait::Poll { .. })), "the write failed, the command waits on");
    text(&mut vm, "(with-current-buffer \"t-C\" (setq buffer-read-only nil))");
    assert!(events_turn(&mut vm, &keys, 3, typed("z")), "the key in t-C does not wait");
    assert_eq!(text(&mut vm, "(with-current-buffer \"t-C\" (and (string-search \"z\" (buffer-string)) (buffer-size)))"), "2");
}

/// The board waits in its first batch, while another turn closes or refreshes it.
fn listing_board() -> romacs_vm::Vm {
    let mut vm = super::bootstrap(true, false, 0);
    text(&mut vm, r#"(progn
        (require 'romacs-agent-board)
        (setq t-board (get-buffer-create "board") t-kills 0 romacs-agent-history--listing '(old))
        (with-current-buffer t-board
          (romacs-agent-board-mode)
          (setq romacs-agent-board--settled t)
          (add-hook 'kill-buffer-hook (lambda () (setq t-kills (1+ t-kills))) nil t))
        (fset 'romacs-agent-history--scan (lambda (_) (sleep-for 0.001) '(new))))"#);
    vm
}

fn start_listing(vm: &mut romacs_vm::Vm, turn: u64) -> Step {
    let step = vm.run_turn(TurnId(turn), "(with-current-buffer t-board
        (setq romacs-agent-board--history-stale t)
        (setq t-redraw (romacs-agent-board--list-history)))").unwrap();
    assert!(matches!(step, Step::Waiting(Wait::Poll { .. })), "{step:?}");
    step
}

#[test]
fn board_close_during_a_listing() {
    let mut vm = listing_board();
    let first = start_listing(&mut vm, 1);
    vm.run_turn(TurnId(2), "(setq t-killed (kill-buffer t-board))").unwrap();
    assert_eq!(text(&mut vm, "(list t-killed t-kills (buffer-live-p t-board))"), "(t 1 nil)");
    super::finish(&mut vm, TurnId(1), first);
    assert_eq!(text(&mut vm, "(list t-redraw romacs-agent-history--listing)"), "(nil (old))");
}

#[test]
fn board_refresh_supersedes_a_listing() {
    let mut vm = listing_board();
    let first = start_listing(&mut vm, 1);
    let second = start_listing(&mut vm, 2);
    let status = "(with-current-buffer t-board (list t-redraw (romacs-agent-board--reading-p)
        romacs-agent-board--history-listed romacs-agent-board--history-stale romacs-agent-history--listing))";
    super::finish(&mut vm, TurnId(1), first);
    assert_eq!(text(&mut vm, status), "(nil t nil nil (old))");
    super::finish(&mut vm, TurnId(2), second);
    assert_eq!(text(&mut vm, status), "(t nil t nil (new))");
}
