//! A primary selection's paste whose text comes while a command waits in the
//! buffer: it finds out where it goes once that command is done.
use super::{text, waiting_in_a};
use romacs_core::{ClaimKey, Step, TurnId, Wait, Woke};
use romacs_vm::CommandStep;

/// The command inserts "!" as it ends and leaves point there, so the paste
/// leaves point alone; one that quits left point at the place, which the
/// paste then moves. Either way the buffer is free after it.
#[test]
fn a_paste_goes_in_after_the_command_that_holds_its_buffer() {
    for (woke, pasted) in [(Woke::Polled(Vec::new()), r#"("T!xyz" 3)"#), (Woke::Quit, r#"("Txyz" 2)"#)] {
        let (mut vm, _keys, signal) = waiting_in_a("(sleep-for 0.05)");
        text(&mut vm, r#"(progn (require 'romacs-primary)
            (let ((place (with-current-buffer "t-A" (point-marker))))
              (run-at-time 0 nil (lambda () (romacs-primary--insert place "T")))))"#);
        let Some(Step::Waiting(Wait::Claim(a @ ClaimKey::Buffer(_)))) = vm.run_timer_turn(TurnId(2)).unwrap() else { panic!("the paste waits for A") };
        std::thread::sleep(std::time::Duration::from_millis(60));
        assert!(matches!(vm.resume_command_turn(TurnId(1), woke).unwrap(), CommandStep::Ended(_)));
        assert_eq!(vm.take_handed_turns(), vec![(TurnId(2), a)]);
        assert_eq!(vm.resume_turn(TurnId(2), Woke::Claimed(a)).unwrap(), Step::Done);
        assert_eq!(text(&mut vm, r#"(with-current-buffer "t-A" (list (buffer-string) (point)))"#), pasted);
        assert!(vm.take_handed_turns().is_empty() && signal.busy_owners().is_empty(), "A is free again");
    }
}
