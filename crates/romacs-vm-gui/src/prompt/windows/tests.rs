use super::*;
use crate::prompt::{discard_pending, input_waits, take_arrivals};
use romacs_display_runtime::host_types::FrontendKey;
use romacs_display_runtime::thread_comm::InputCutoff;

fn typed(c: char) -> InputEvent { InputEvent::Key { key: FrontendKey::Character(c), modifiers: 0, pressed: true, emacs_frame_id: 1 } }
fn released(c: char) -> InputEvent { InputEvent::Key { key: FrontendKey::Character(c), modifiers: 0, pressed: false, emacs_frame_id: 1 } }
fn focus() -> InputEvent { InputEvent::WindowFocus { focused: true, emacs_frame_id: 1 } }

/// The characters pressed that wait to be read, in order.
fn queued(shared: &Shared) -> String {
    shared.pending.iter().filter_map(|event| match event {
        InputEvent::Key { key: FrontendKey::Character(c), pressed: true, .. } => Some(*c),
        _ => None,
    }).collect()
}

/// A wait begun now, after `a` was typed at the launch screen; then `b`.
fn waiting() -> (Shared, Instant) {
    let (mut shared, now) = (Shared::default(), Instant::now());
    shared.pending.push_back(typed('a'));
    shared.await_windows(now);
    let (sender, input) = crossbeam_channel::unbounded();
    for event in [released('a'), focus(), typed('b')] { sender.send(event).unwrap(); }
    take_arrivals(&mut shared, &input, None);
    (shared, now)
}

#[test]
fn typing_waits_for_its_window_and_runs_there_in_order() {
    let (mut shared, now) = waiting();
    assert!(!shared.can_paint(), "the launch screen has the window");
    assert_eq!(queued(&shared), "");
    assert!(shared.pending.iter().any(|event| matches!(event, InputEvent::WindowFocus { .. })), "the window's own events go on");
    assert!(!input_waits(&shared), "no restore step yields to what waits");
    assert!(!shared.settle_windows(Windows::Awaited, now + SCREEN / 2));
    assert!(shared.settle_windows(Windows::Back, now + SCREEN / 2));
    assert!(shared.can_paint() && !shared.awaits_windows());
    shared.enqueue(typed('c'));
    assert_eq!((queued(&shared).as_str(), shared.take_typed_dropped()), ("abc", 0));
}

#[test]
fn a_slow_restore_shows_the_session_and_typing_still_waits() {
    let (mut shared, now) = waiting();
    assert_eq!(shared.windows_wait(now), Some(SCREEN));
    assert!(shared.settle_windows(Windows::Awaited, now + SCREEN));
    assert!(shared.can_paint());
    assert_eq!(shared.windows_wait(now + SCREEN), KEYS.checked_sub(SCREEN));
    shared.enqueue(typed('c'));
    assert_eq!(queued(&shared), "");
    assert!(!shared.settle_windows(Windows::Awaited, now + SCREEN * 2), "the screen gives way once");
    shared.settle_windows(Windows::Back, now + SCREEN * 3);
    assert_eq!(queued(&shared), "abc");
}

#[test]
fn typing_never_runs_in_another_window_and_the_drop_is_said() {
    let lost: [(Windows, Duration); 2] = [(Windows::Lost, SCREEN / 2), (Windows::Awaited, KEYS)];
    for (windows, after) in lost {
        let (mut shared, now) = waiting();
        assert!(shared.settle_windows(windows, now + after));
        assert!(!shared.awaits_windows() && shared.can_paint());
        assert_eq!((queued(&shared).as_str(), shared.take_typed_dropped(), shared.take_typed_dropped()), ("", 2, 0));
        shared.enqueue(typed('c'));
        assert_eq!(queued(&shared), "c", "what is typed after runs as ever");
    }
}

#[test]
fn a_quit_ends_the_wait_at_once() {
    let (mut shared, now) = waiting();
    shared.enqueue(crate::quit::quit_key(1));
    assert!(shared.settle_windows(Windows::Awaited, now));
    assert!(shared.can_paint() && !shared.awaits_windows());
    assert_eq!((queued(&shared).as_str(), shared.take_typed_dropped()), ("", 0));
}

#[test]
fn a_prompt_takes_the_window_and_no_earlier_key_answers_it() {
    let (mut shared, _) = waiting();
    shared.forgo_windows();
    assert!(shared.can_paint() && !shared.awaits_windows());
    shared.enqueue(typed('y'));
    assert_eq!((queued(&shared).as_str(), shared.take_typed_dropped()), ("y", 2));
}

#[test]
fn discarding_input_leaves_what_waits() {
    let (mut shared, now) = waiting();
    discard_pending(&mut shared, &crossbeam_channel::never(), &InputCutoff::default(), 0);
    shared.settle_windows(Windows::Back, now);
    assert_eq!(queued(&shared), "ab");
}
