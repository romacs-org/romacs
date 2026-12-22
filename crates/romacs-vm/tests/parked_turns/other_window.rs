//! A command that waits in a window other than the one it began in keeps its
//! wait in place; one that waits in its own finds it as it left it.
use super::{Keys, events_turn, host_in_a, host_wait, polled_until, step_of, text, typed};
use romacs_core::{Step, TurnId, Wait};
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

/// A window selected for the user or for a while, as a floater's menu selects
/// its own, a minibuffer window and a saved configuration: the command ends
/// without parking, and says why.
#[test]
fn a_wait_in_another_window_stays_in_place() {
    for (command, why) in [("(select-window t-b-window) (sleep-for 0.02)", "selected-window"),
        ("(with-selected-window t-b-window (sleep-for 0.02))", "selected-window"),
        ("(select-window t-b-window 'norecord) (unwind-protect (sleep-for 0.02) (select-window t-a-window 'norecord))", "selected-window"),
        ("(select-window (minibuffer-window) 'norecord) (sleep-for 0.02) (select-window t-a-window 'norecord)", "selected-window"),
        ("(save-window-excursion (sleep-for 0.02))", "window-excursion")] {
        let (mut vm, keys) = beside(command);
        keys.press(CommandEvent::Named("f12".into()));
        assert_eq!(step_of(vm.run_command_turn(TurnId(1)).unwrap()), Err(None), "{command}");
        assert_eq!(text(&mut vm, "(romacs-turn-blocks)"), format!("(((process . {why}) . 1))"), "{command}");
    }
}

/// A prompt read in another window parks, and the wait after it stays in
/// place there: resuming in the prompt does not make its window the turn's.
#[test]
fn a_wait_after_a_prompt_in_another_window_stays_in_place() {
    let (mut vm, keys) = beside(r#"(with-selected-window t-b-window
        (setq t-sel (read-string "Keep: ")) (sleep-for 0.02) (setq t-sel (list t-sel (eq (selected-window) t-b-window))))"#);
    text(&mut vm, "(add-hook 'minibuffer-setup-hook (lambda () (sleep-for 0.02)))");
    keys.press(CommandEvent::Named("f12".into()));
    for key in typed("q\r") { keys.press(key); }
    let step = vm.run_command_turn(TurnId(1)).unwrap();
    assert_eq!(text(&mut vm, "(minibuffer-depth)"), "1", "the prompt parked");
    assert!(matches!(step, CommandStep::Waiting(_)), "{step:?}");
    let step = polled_until(&mut vm, 1, step, |vm| text(vm, "(minibuffer-depth)") == "0");
    assert_eq!(step_of(step), Err(None));
    assert_eq!(text(&mut vm, "(list t-sel (eq (selected-window) t-a-window))"), r#"(("q" t) t)"#);
    assert_eq!(text(&mut vm, "(cdr (assoc '(process . selected-window) (romacs-turn-blocks)))"), "1");
}

/// A command shows t-C in its own window and waits, alone or after a prompt
/// that parked. The user leaves, and another turn writes t-C and waits. The
/// command resumes at the point and start its window had, and waits for the
/// writer to move point; the writer goes on where it left off.
#[test]
fn a_command_resumed_beside_a_writer_leaves_its_point() {
    for prompt in ["", r#"(read-string "Keep: ")"#] {
        let (mut vm, keys) = beside(&format!(r#"{prompt} (switch-to-buffer "t-C") (set-window-start nil 2) (sleep-for 0.3)
            (setq t-sel (list (point) (window-start))) (goto-char (point-min))"#));
        text(&mut vm, r#"(progn (add-hook 'minibuffer-setup-hook (lambda () (sleep-for 0.02)))
            (with-current-buffer "t-C" (insert "menu") (goto-char 3)))"#);
        keys.press(CommandEvent::Named("f12".into()));
        if !prompt.is_empty() { for key in typed("q\r") { keys.press(key); } }
        let step = vm.run_command_turn(TurnId(1)).unwrap();
        let step = polled_until(&mut vm, 1, step, |vm| text(vm, "(list (minibuffer-depth) (buffer-name (window-buffer t-a-window)))") == r#"(0 "t-C")"#);
        assert!(matches!(step, CommandStep::Waiting(Wait::Poll { .. })), "{step:?}");
        text(&mut vm, "(select-window t-b-window)");
        let writer = r#"(with-current-buffer "t-C" (goto-char (point-max)) (insert "1") (sleep-for 0.05) (insert "2"))"#;
        let writer_step = vm.run_turn(TurnId(2), writer).unwrap();
        assert!(matches!(writer_step, Step::Waiting(_)));
        assert!(matches!(step_of(polled_until(&mut vm, 1, step, |_| false)), Ok(Wait::Claim(_))), "it waits for the writer");
        assert_eq!(text(&mut vm, "(list t-sel (window-point t-a-window))"), "((3 2) 3)", "{prompt}");
        assert_eq!(vm.resume_turn(TurnId(2), host_wait(&writer_step)).unwrap(), Step::Done);
        assert_eq!(super::handed(&mut vm, 1), Err(None));
        assert_eq!(text(&mut vm, "(with-current-buffer \"t-C\" (buffer-string))"), r#""!menu12""#, "{prompt}");
    }
}

/// A key typed during the wait of a command that chose t-B for the user, and
/// then waits in another window for a while, goes to t-B after the command.
#[test]
fn keys_go_to_the_window_chosen_before_another() {
    let (mut vm, keys) = beside("(select-window t-b-window) (with-selected-window t-c-window (sleep-for 0.05))");
    keys.press(CommandEvent::Named("f12".into()));
    assert_eq!(step_of(vm.run_command_turn(TurnId(1)).unwrap()), Err(None));
    assert!(events_turn(&mut vm, &keys, 2, typed("k")));
    assert_eq!(text(&mut vm, r#"(mapcar (lambda (b) (with-current-buffer b (buffer-string))) '("t-A" "t-B" "t-C"))"#), r#"("xyz" "!k" "")"#);
}
