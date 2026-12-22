//! A command that waits in a window it selected for a while, as
//! `with-selected-window` and a floater's menu do: it parks with the user in
//! the window it began in, and runs on in its own.
use super::{Keys, events_turn, host_in_a, key_turn, polled_until, step_of, text, typed, wait_in_a};
use romacs_core::{ClaimKey, Step, TurnId, Wait, Woke};
use romacs_vm::{CommandEvent, CommandStep, Vm};

/// F12 in window A runs COMMAND, `t-b-window` showing t-B beside it and
/// `t-c-window` t-C.
fn beside(command: &str) -> (Vm, Keys) {
    let (mut vm, keys, _signal) = host_in_a(command);
    text(&mut vm, r#"(progn (setq t-a-window (selected-window) t-sel nil)
        (setq t-b-window (split-window t-a-window)) (set-window-buffer t-b-window (get-buffer-create "t-B"))
        (setq t-c-window (split-window t-b-window)) (set-window-buffer t-c-window (get-buffer-create "t-C")))"#);
    (vm, keys)
}

/// COMMAND parked at its wait, the user in A as it does.
fn waiting_beside(command: &str) -> (Vm, Keys) {
    let (mut vm, keys) = beside(command);
    wait_in_a(&mut vm, &keys);
    assert_eq!(selected(&mut vm), "\"t-A\"", "the user waits where the command was typed");
    (vm, keys)
}

fn selected(vm: &mut Vm) -> String {
    text(vm, "(buffer-name (window-buffer (selected-window)))")
}

fn resumed(vm: &mut Vm) -> Result<Wait, Option<String>> {
    super::polled(vm, 1)
}

const TEMPORARY: &str = "(with-selected-window t-b-window (sleep-for 0.05) (setq t-sel (eq (selected-window) t-b-window)))";

/// A floater's menu command: the menu's window, then the user's again.
const MENU: &str = "(progn (select-window t-b-window 'norecord) (unwind-protect (progn (sleep-for 0.05) (setq t-sel (eq (selected-window) t-b-window)))
    (select-window t-a-window 'norecord)))";

/// The user edits elsewhere at once, and the command runs on in its window.
#[test]
fn a_wait_in_a_window_selected_for_a_while_parks() {
    for command in [TEMPORARY, MENU] {
        let (mut vm, keys) = waiting_beside(command);
        text(&mut vm, "(select-window t-c-window)");
        assert!(events_turn(&mut vm, &keys, 2, typed("k")));
        assert_eq!(text(&mut vm, "(with-current-buffer \"t-C\" (buffer-string))"), "\"k\"");
        text(&mut vm, "(select-window t-a-window)");
        assert_eq!(resumed(&mut vm), Err(None));
        assert_eq!(text(&mut vm, "(list t-sel (with-current-buffer \"t-A\" (buffer-string)))"), "(t \"!xyz\")", "{command}");
        assert_eq!(selected(&mut vm), "\"t-A\"");
    }
}

/// A user who went elsewhere meanwhile stays there, in the command's own
/// window too, though the command goes back to the one it began in.
#[test]
fn a_user_who_left_a_temporary_window_s_command_stays_put() {
    for command in [TEMPORARY, MENU] {
        for (window, buffer) in [("t-c-window", "\"t-C\""), ("t-b-window", "\"t-B\"")] {
            let (mut vm, _keys) = waiting_beside(command);
            text(&mut vm, &format!("(select-window {window})"));
            assert_eq!(resumed(&mut vm), Err(None));
            assert_eq!((text(&mut vm, "t-sel").as_str(), selected(&mut vm).as_str()), ("t", buffer), "{command}");
        }
    }
}

/// Each later wait parks as the first did, the user kept where they are.
#[test]
fn every_wait_in_a_temporary_window_parks() {
    let (mut vm, _keys) = waiting_beside("(with-selected-window t-b-window (sleep-for 0.05) (sleep-for 0.05) (sleep-for 0.05) (setq t-sel (buffer-name)))");
    assert!(resumed(&mut vm).is_ok());
    assert_eq!(selected(&mut vm), "\"t-A\"");
    text(&mut vm, "(select-window t-c-window)");
    assert!(resumed(&mut vm).is_ok());
    assert_eq!(selected(&mut vm), "\"t-C\"");
    assert_eq!(resumed(&mut vm), Err(None));
    assert_eq!((text(&mut vm, "t-sel").as_str(), selected(&mut vm).as_str()), ("\"t-B\"", "\"t-C\""));
}

/// A window chosen for the user after the wait is the command's result,
/// and so is a temporary one never left, where the user stayed with it.
#[test]
fn a_command_s_last_window_stands_after_a_temporary_wait() {
    let (mut vm, _keys) = waiting_beside(&format!("{TEMPORARY} (select-window t-c-window)"));
    assert_eq!(resumed(&mut vm), Err(None));
    assert_eq!(selected(&mut vm), "\"t-C\"");
    let left = "(select-window t-b-window 'norecord) (sleep-for 0.05)";
    let (mut vm, _keys) = waiting_beside(left);
    assert_eq!(resumed(&mut vm), Err(None));
    assert_eq!(selected(&mut vm), "\"t-B\"");
    let (mut vm, _keys) = waiting_beside(left);
    text(&mut vm, "(select-window t-c-window)");
    assert_eq!(resumed(&mut vm), Err(None));
    assert_eq!(selected(&mut vm), "\"t-C\"");
}

/// C-g where the command was typed quits its wait, and its cleanup runs.
#[test]
fn c_g_quits_a_wait_in_a_temporary_window() {
    let (mut vm, keys) = waiting_beside(MENU);
    assert_eq!(key_turn(&mut vm, &keys, 2, CommandEvent::Character(7)), None);
    assert_eq!(vm.take_turn_quits(), vec![TurnId(1)]);
    assert_eq!(step_of(vm.resume_command_turn(TurnId(1), Woke::Quit).unwrap()), Err(Some("quit".into())));
    assert_eq!(text(&mut vm, "(list t-sel (with-current-buffer \"t-A\" (buffer-string)) quit-flag)"), "(nil \"xyz\" nil)");
    assert_eq!(selected(&mut vm), "\"t-A\"");
}

/// The temporary window deleted meanwhile: the command signals, as one
/// whose own window went does, and the user stays put.
#[test]
fn a_temporary_window_deleted_meanwhile_signals() {
    for (window, buffer) in [("t-a-window", "\"t-A\""), ("t-c-window", "\"t-C\"")] {
        let (mut vm, _keys) = waiting_beside(TEMPORARY);
        text(&mut vm, &format!("(progn (delete-window t-b-window) (select-window {window}))"));
        assert_eq!(resumed(&mut vm), Err(Some("error".into())));
        assert_eq!((text(&mut vm, "t-sel").as_str(), selected(&mut vm).as_str()), ("nil", buffer));
    }
}

/// The window the command began in deleted meanwhile: it runs on in the
/// temporary one, and the user stays put.
#[test]
fn a_command_whose_first_window_went_runs_on_in_its_temporary_one() {
    let (mut vm, _keys) = waiting_beside(TEMPORARY);
    text(&mut vm, "(progn (select-window t-c-window) (delete-window t-a-window))");
    assert_eq!(resumed(&mut vm), Err(None));
    assert_eq!((text(&mut vm, "t-sel").as_str(), selected(&mut vm).as_str()), ("t", "\"t-C\""));
}

/// A prompt read in the temporary window, parked and resumed: the wait
/// after it leaves the user in a real window, never the prompt's (the
/// evaluator stopped with a parked turn's minibuffer selected).
#[test]
fn a_wait_after_a_prompt_in_a_temporary_window_parks_outside_the_minibuffer() {
    let (mut vm, keys) = beside(r#"(select-window t-b-window 'norecord)
        (unwind-protect (progn (setq t-sel (read-string "Keep: ")) (sleep-for 0.3) (setq t-sel (list t-sel (eq (selected-window) t-b-window))))
          (select-window t-a-window 'norecord))"#);
    text(&mut vm, "(add-hook 'minibuffer-setup-hook (lambda () (sleep-for 0.02)))");
    keys.press(CommandEvent::Named("f12".into()));
    for key in typed("q\r") { keys.press(key); }
    let step = vm.run_command_turn(TurnId(1)).unwrap();
    assert_eq!(text(&mut vm, "(minibuffer-depth)"), "1", "the prompt parked");
    let step = polled_until(&mut vm, 1, step, |vm| text(vm, "t-sel") == "\"q\"");
    assert!(matches!(step, CommandStep::Waiting(Wait::Poll { .. })), "the wait after the prompt parks: {step:?}");
    assert_eq!(text(&mut vm, "(list (minibuffer-depth) (window-minibuffer-p))"), "(0 nil)");
    assert_eq!(selected(&mut vm), "\"t-A\"");
    text(&mut vm, "(select-window t-c-window)");
    assert!(events_turn(&mut vm, &keys, 2, typed("k")), "another command runs");
    assert_eq!(step_of(polled_until(&mut vm, 1, step, |_| false)), Err(None));
    assert_eq!((text(&mut vm, "t-sel").as_str(), selected(&mut vm).as_str()), ("(\"q\" t)", "\"t-C\""));
}

/// A key typed during the wait of a command that chose t-B for the user, and
/// then waits in another window for a while, goes to t-B after the command.
#[test]
fn keys_go_to_the_window_chosen_before_a_temporary_one() {
    let after_a_park = format!("{TEMPORARY} (select-window t-b-window) (with-selected-window t-c-window (sleep-for 0.05))");
    for (command, parks) in [("(select-window t-b-window) (with-selected-window t-c-window (sleep-for 0.05))", 0), (&*after_a_park, 1)] {
        let (mut vm, keys) = beside(command);
        keys.press(CommandEvent::Named("f12".into()));
        let mut step = step_of(vm.run_command_turn(TurnId(1)).unwrap());
        for _ in 0..parks { step = resumed(&mut vm); }
        assert!(events_turn(&mut vm, &keys, 2, typed("k")), "{command}");
        while step.is_ok() { step = resumed(&mut vm); }
        assert_eq!(text(&mut vm, r#"(mapcar (lambda (b) (with-current-buffer b (buffer-string))) '("t-A" "t-B" "t-C"))"#),
            r#"("xyz" "!k" "")"#, "{command}");
        assert_eq!(selected(&mut vm), "\"t-B\"", "{command}");
    }
}

/// Window A's command writes t-C and waits, as WAIT says, and F11 typed in
/// t-B queues to write t-C after it.
fn queued_behind(wait: &str) -> (Vm, Keys) {
    let (mut vm, keys) = waiting_beside(wait);
    text(&mut vm, r#"(progn (select-window t-b-window)
        (global-set-key [f11] (lambda () (interactive) (with-current-buffer "t-C" (insert "2")))))"#);
    let queued = key_turn(&mut vm, &keys, 2, CommandEvent::Named("f11".into()));
    assert!(matches!(queued, Some(ClaimKey::Buffer(_))), "F11 waits for t-C: {queued:?}");
    (vm, keys)
}

const MENU_WRITES: &str = r#"(with-selected-window t-c-window (insert "1") (sleep-for 0.05))"#;

/// A command queued behind one that waits in a temporary window keeps the
/// keys typed after it until it has run: they may be for what it shows.
#[test]
fn a_command_queued_behind_a_temporary_window_s_holds_the_next_keys() {
    let (mut vm, _keys) = queued_behind(MENU_WRITES);
    let hold = Some((TurnId(2), vm.selected_root_id()));
    assert_eq!(vm.input_hold(), hold);
    assert_eq!(resumed(&mut vm), Err(None));
    assert_eq!(vm.input_hold(), hold, "handed the buffer, it has yet to run");
    assert_eq!(super::handed(&mut vm, 2), Err(None));
    assert_eq!(vm.input_hold(), None);
    assert_eq!(text(&mut vm, "(with-current-buffer \"t-C\" (buffer-string))"), "\"12\"");
}

/// C-g while keys are held quits the command that holds them.
#[test]
fn c_g_quits_the_command_that_holds_the_keys() {
    let (mut vm, _keys) = queued_behind(MENU_WRITES);
    let root = vm.selected_root_id();
    assert!(!vm.quit_input_hold(root + 1), "another frame's");
    assert!(vm.quit_input_hold(root));
    assert_eq!(vm.take_turn_quits(), vec![TurnId(2)]);
    assert_eq!(step_of(vm.resume_command_turn(TurnId(2), Woke::Quit).unwrap()), Err(Some("quit".into())));
    assert_eq!(vm.input_hold(), None);
    assert_eq!(resumed(&mut vm), Err(None));
    assert_eq!(text(&mut vm, "(with-current-buffer \"t-C\" (buffer-string))"), "\"1\"");
}

/// A timer's `sit-for` leaves the held keys alone; a question takes them.
#[test]
fn a_timed_read_takes_a_held_key_only_if_it_asks() {
    let (mut vm, keys) = queued_behind(MENU_WRITES);
    keys.press(CommandEvent::Character(i64::from(b'q')));
    assert_eq!(text(&mut vm, "(list (sit-for 0.01) (read-event nil nil 0.01) unread-command-events)"), "(t nil nil)");
    assert_eq!(text(&mut vm, "(read-event \"Which? \" nil 1)"), "113");
}

/// Keys stay live behind a command waiting in its own window, behind a
/// background turn, and behind a letter typed in the waiting command's
/// buffer.
#[test]
fn other_queued_commands_hold_no_keys() {
    let (vm, _keys) = queued_behind("(with-current-buffer \"t-C\" (insert \"1\") (sleep-for 0.05))");
    assert_eq!(vm.input_hold(), None);
    let (mut vm, keys) = beside("(ignore)");
    assert!(matches!(vm.run_turn(TurnId(1), MENU_WRITES).unwrap(), Step::Waiting(_)));
    text(&mut vm, r#"(progn (select-window t-b-window) (global-set-key [f11] (lambda () (interactive) (with-current-buffer "t-C" (insert "2")))))"#);
    assert!(key_turn(&mut vm, &keys, 2, CommandEvent::Named("f11".into())).is_some());
    assert_eq!(vm.input_hold(), None, "no background turn holds a key up");
    let (mut vm, keys) = waiting_beside(MENU_WRITES);
    assert!(key_turn(&mut vm, &keys, 2, CommandEvent::Character(i64::from(b'k'))).is_some(), "it waits for t-A");
    assert_eq!(vm.input_hold(), None);
}

/// A window chosen for the user, a saved configuration and a minibuffer
/// window keep their wait in place: the command ends without parking.
#[test]
fn a_chosen_window_or_a_saved_configuration_waits_in_place() {
    for (command, why) in [("(select-window t-b-window) (sleep-for 0.02)", "selected-window"),
        ("(select-window t-b-window) (with-selected-window t-c-window (ignore)) (sleep-for 0.02)", "selected-window"),
        ("(select-window (minibuffer-window) 'norecord) (sleep-for 0.02) (select-window t-a-window 'norecord)", "selected-window"),
        ("(save-window-excursion (sleep-for 0.02))", "window-excursion"),
        ("(save-window-excursion (with-selected-window t-b-window (sleep-for 0.02)))", "window-excursion")] {
        let (mut vm, keys) = beside(command);
        keys.press(CommandEvent::Named("f12".into()));
        assert_eq!(step_of(vm.run_command_turn(TurnId(1)).unwrap()), Err(None), "{command}");
        assert_eq!(text(&mut vm, &format!("(and (assoc '(process . {why}) (romacs-turn-blocks)) t)")), "t", "{command}");
    }
}
