use super::*;

#[test]
fn application_quit_survives_control_g_and_preempts_unread_input() {
    let mut vm = workspace();
    vm.eval_source("(setq unread-command-events (list ?a))").unwrap();
    let quit = InputEvent::Key {
        key: romacs_display_runtime::host_types::FrontendKey::Event("ns-power-off"),
        modifiers: 0, pressed: true, emacs_frame_id: 0,
    };
    let mut queue = std::collections::VecDeque::from([quit, crate::quit::quit_key(1)]);
    let mut budget = UNREAD_PER_PASS;
    let got = next_pass_input(&mut vm, true, &mut queue, &mut budget);
    assert!(matches!(got, PassInput::Host(ref ev) if crate::quit::is_quit_char(ev)));
    vm.eval_source("(setq unread-command-events (list ?b))").unwrap();
    let got = next_pass_input(&mut vm, true, &mut queue, &mut budget);
    assert!(matches!(got, PassInput::Host(ref ev) if application_quit(ev)));
    assert!(!vm.unread_pending());
}

struct Events(std::collections::VecDeque<romacs_vm::CommandEvent>);

impl romacs_vm::HostInput for Events {
    fn input_pending(&mut self) -> bool { !self.0.is_empty() }
    fn redisplay(&mut self, _: romacs_vm::HostFrame) -> Result<Vec<romacs_vm::WindowEnd>, String> { Ok(vec![]) }
    fn next_event(&mut self, _: Option<std::time::Duration>) -> Result<romacs_vm::HostEvent, String> {
        self.0.pop_front().map(romacs_vm::HostEvent::Key).ok_or_else(|| "unexpected read after quit".into())
    }
}

fn quit_session(keys: &[char]) -> romacs_vm::Vm {
    let mut vm = workspace();
    let mut events = std::collections::VecDeque::from([romacs_vm::CommandEvent::Named("ns-power-off".into())]);
    events.extend(keys.iter().copied().map(key));
    vm.set_host_input(Some(Box::new(Events(events))));
    vm.set_session_host(Some(Box::new(|code| std::panic::resume_unwind(Box::new(code)))));
    vm
}

#[test]
fn clean_application_quit_exits_without_another_key() {
    let result = std::thread::spawn(|| {
        let mut vm = quit_session(&[]);
        let mut waits = crate::turn_waits::TurnWaits::default();
        Presentation::default().host_command_turn(&mut vm, None, &mut waits).unwrap();
    }).join();
    assert_eq!(*result.expect_err("the session ended").downcast::<i32>().unwrap(), 0);
}

#[test]
fn typing_after_application_quit_cannot_leave_discard_consent() {
    let mut vm = quit_session(&['n', '\x07', 'a', 'y']);
    vm.eval_source(r#"(setq buffer-file-name (expand-file-name "application-quit" (getenv "HOME"))
                            use-short-answers t)
                      (insert "unsaved")"#).unwrap();
    let mut view = Presentation::default();
    let mut waits = crate::turn_waits::TurnWaits::default();
    for _ in 0..3 {
        view.host_command_turn(&mut vm, None, &mut waits).unwrap();
        assert_ne!(vm.variable_non_nil("romacs-gui-pending"), Some(true));
        assert_ne!(vm.variable_non_nil("romacs-gui-quit-requested"), Some(true));
    }
    assert_eq!(vm.eval_source("(buffer-string)").unwrap().display().unwrap(), "\"unsaveday\"");
}
