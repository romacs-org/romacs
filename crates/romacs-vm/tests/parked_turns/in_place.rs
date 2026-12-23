//! File primitives whose calls a worker makes while their turn parks: made
//! in place they are blocks, each by its name and what refused the park.
use super::*;
use romacs_vm::{CommandEvent, CommandStep};
use std::os::unix::fs::OpenOptionsExt as _;

/// The blocks a host command evaluating BODY counts, by name and reason.
fn blocks(body: &str) -> String {
    let (mut vm, keys, _) = host_in_a(body);
    keys.press(CommandEvent::Named("f12".into()));
    let step = vm.run_command_turn(TurnId(1)).unwrap();
    assert!(matches!(polled_until(&mut vm, 1, step, |_| false), CommandStep::Ended(_)));
    text(&mut vm, "(romacs-turn-blocks)")
}

#[test]
fn file_calls_refused_a_park_are_counted_by_primitive() {
    let dir = tempfile::tempdir().unwrap();
    let fifo = dir.path().join("fifo");
    rustix::fs::mknodat(rustix::fs::CWD, &fifo, rustix::fs::FileType::Fifo, rustix::fs::Mode::from_raw_mode(0o600), 0).unwrap();
    let _reader = std::fs::OpenOptions::new().read(true).custom_flags(libc::O_NONBLOCK).open(&fifo).unwrap();
    let root = dir.path().display();
    let calls = format!(r#"(file-attributes "{root}")
        (file-name-all-completions "f" "{root}/")
        (file-name-completion "f" "{root}/")
        (make-temp-file-internal "{root}/t" nil "" nil)
        (write-region "x" nil "{root}/fifo" nil 'quiet)"#);
    assert_eq!(blocks(&format!("(save-window-excursion {calls})")),
        "(((file-attributes . window-excursion) . 1) ((file-name-all-completions . window-excursion) . 1) \
         ((file-name-completion . window-excursion) . 1) ((make-temp-file . window-excursion) . 1) \
         ((write-region . window-excursion) . 1))");
    assert_eq!(blocks(&calls), "nil", "each parks, or needs to wait for nothing");
}

/// A regular file's write never parks, so none is refused; a completion the
/// buffer's case table folds never goes to a worker.
#[test]
fn only_a_refused_park_is_a_block() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().display();
    assert_eq!(blocks(&format!(r#"(save-window-excursion (write-region "x" nil "{root}/plain" nil 'quiet))
        (let ((completion-ignore-case t)) (file-name-all-completions "P" "{root}/"))"#)),
        "(((file-name-all-completions . case-table) . 1))");
}
