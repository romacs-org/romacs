//! A command that waits in a window it selected for a while, as
//! `with-selected-window` and a floater's menu do: it parks with the user in
//! the window it began in, and runs on in its own.
use super::{Keys, events_turn, host_in_a, key_turn, polled_until, step_of, text, typed, wait_in_a};
use romacs_core::{Step, TurnId, Wait, Woke};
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

/// Selecting the window claims nothing, though its point is not its buffer's:
/// the wait parks, the menu drawn again meanwhile, and point comes back.
#[test]
fn a_window_selected_for_a_while_holds_no_claim() {
    let (mut vm, keys) = beside("(with-selected-window t-b-window (sleep-for 0.05) (setq t-sel (point)))");
    text(&mut vm, r#"(progn (with-current-buffer "t-B" (insert "menu")) (set-window-point t-b-window 2)
        (global-set-key [f11] (lambda () (interactive) (with-current-buffer "t-B" (goto-char (point-max)) (insert "!")))))"#);
    wait_in_a(&mut vm, &keys);
    assert_eq!(key_turn(&mut vm, &keys, 2, CommandEvent::Named("f11".into())), None, "it writes at once");
    assert_eq!(text(&mut vm, "(with-current-buffer \"t-B\" (buffer-string))"), "\"menu!\"");
    assert_eq!(resumed(&mut vm), Err(None));
    assert_eq!(text(&mut vm, "t-sel"), "2");
}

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

/// A command in a temporary window writes a buffer another turn holds at
/// once, never queued: a menu's next key is for the menu. Selecting it queues
/// where that would move the holder's point, the user's window still selected.
#[test]
fn a_write_in_a_temporary_window_never_queues() {
    for (write, queues) in [(r#"(save-excursion (insert "1"))"#, false), (r#"(insert "1")"#, true)] {
        let (mut vm, keys) = beside(r#"(with-selected-window t-c-window (insert "2"))"#);
        let holder = vm.run_turn(TurnId(1), &format!(r#"(with-current-buffer "t-C" {write} (sleep-for 0.05))"#)).unwrap();
        assert!(matches!(holder, Step::Waiting(_)), "{holder:?}");
        assert_eq!(key_turn(&mut vm, &keys, 2, CommandEvent::Named("f12".into())).is_some(), queues, "{write}");
        assert_eq!(selected(&mut vm), "\"t-A\"");
        let written = if queues { "\"1\"" } else { "\"21\"" };
        assert_eq!(text(&mut vm, "(with-current-buffer \"t-C\" (buffer-string))"), written, "{write}");
    }
}

/// Another turn writes the window's buffer and waits, and the command resumes
/// meanwhile: the other writes on where it left off.
#[test]
fn a_command_resumed_in_a_temporary_window_leaves_a_writer_s_point() {
    let (mut vm, keys) = beside("(with-selected-window t-b-window (sleep-for 0.05) (setq t-sel (point)))");
    text(&mut vm, r#"(progn (with-current-buffer "t-B" (insert "menu")) (set-window-point t-b-window 1))"#);
    wait_in_a(&mut vm, &keys);
    let writer = r#"(with-current-buffer "t-B" (goto-char (point-max)) (insert "1") (sleep-for 0.05) (insert "2"))"#;
    assert!(matches!(vm.run_turn(TurnId(2), writer).unwrap(), Step::Waiting(_)));
    assert_eq!(resumed(&mut vm), Err(None));
    std::thread::sleep(std::time::Duration::from_millis(60));
    assert_eq!(vm.resume_turn(TurnId(2), Woke::Polled(Vec::new())).unwrap(), Step::Done);
    assert_eq!(text(&mut vm, "(list t-sel (with-current-buffer \"t-B\" (buffer-string)))"), "(6 \"menu12\")");
}

/// What a command holds in a temporary window, the menu it drew or a file it
/// loads, keeps its wait in place: opened again, the menu would queue for it.
#[test]
fn a_command_holding_a_claim_in_a_temporary_window_waits_in_place() {
    let file = std::env::temp_dir().join(format!("romacs-temporary-window-{}.el", std::process::id()));
    std::fs::write(&file, "(sleep-for 0.02)").unwrap();
    let load = format!("(with-selected-window t-c-window (load {} nil t t))", super::quoted(&file));
    for command in [r#"(with-selected-window t-c-window (insert "1") (sleep-for 0.02))"#,
        r#"(with-selected-window t-b-window (with-current-buffer "t-C" (insert "1")) (sleep-for 0.02))"#, &load] {
        let (mut vm, keys) = beside(command);
        keys.press(CommandEvent::Named("f12".into()));
        assert_eq!(step_of(vm.run_command_turn(TurnId(1)).unwrap()), Err(None), "{command}");
        assert_eq!(text(&mut vm, "(and (assoc '(process . held-claim) (romacs-turn-blocks)) t)"), "t", "{command}");
    }
    std::fs::remove_file(&file).unwrap();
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
