use super::*;
use crate::prompt::{input_waits, take_arrivals};
use romacs_display_protocol::input_progress::InputDelivery;
use romacs_display_runtime::host_types::FrontendKey;

const MS: Duration = Duration::from_millis(1);

fn focus() -> InputEvent { InputEvent::WindowFocus { focused: true, emacs_frame_id: 1 } }

/// The characters pressed that wait to be read, in order.
fn queued(shared: &Shared) -> String {
    shared.pending.iter().filter_map(|event| match event {
        InputEvent::Tracked { event, .. } => match &**event {
            InputEvent::Key { key: FrontendKey::Character(c), pressed: true, .. } => Some(*c),
            _ => None,
        },
        _ => None,
    }).collect()
}

/// A planned restart begun at `start`, on a clock the tests set.
struct Restart { shared: Shared, start: EventTime }

impl Restart {
    fn new() -> Self {
        Self { shared: Shared { discard: Some(Discard::default()), ..Shared::default() }, start: observe_platform_now() }
    }
    fn at(&self, ms: u32) -> EventTime { self.start.plus(MS * ms) }
    /// TEXT typed in FRAME at MS, read however long after.
    fn typed_in(&mut self, frame: u64, ms: u32, text: &str) -> &mut Self {
        let (sender, input) = crossbeam_channel::unbounded();
        for c in text.chars() {
            let event = InputEvent::Key { key: FrontendKey::Character(c), modifiers: 0, pressed: true, emacs_frame_id: frame };
            sender.send(InputEvent::Tracked { event: Box::new(event), delivery: InputDelivery::with_ingress(Some(self.at(ms))) }).unwrap();
        }
        take_arrivals(&mut self.shared, &input, None);
        self
    }
    fn typed(&mut self, ms: u32, text: &str) -> &mut Self { self.typed_in(1, ms, text) }
    /// A pass of the command loop at MS that leaves its paint on screen:
    /// the keys dropped, once the discarding is over.
    fn pass(&mut self, awaited: bool, ms: u32) -> Option<usize> {
        let now = self.at(ms);
        self.shared.asks(None);
        self.shared.layout_awaited(awaited, now);
        self.shared.layout_shown((true, false), now)
    }
    fn quit(&mut self) { self.shared.enqueue(crate::quit::quit_key(1)); }
}

#[test]
fn a_key_typed_before_the_layout_shows_does_nothing_whenever_it_is_read() {
    let mut restart = Restart::new();
    restart.typed(10, "ab");
    assert!(restart.shared.screen_waits(), "the launch screen has the window");
    assert!(!restart.shared.can_paint());
    assert_eq!(restart.pass(true, 20), None);
    // Laid out, and its paint asked for but not drawn.
    assert!(restart.shared.layout_awaited(false, restart.at(100)));
    assert!(restart.shared.can_paint());
    assert_eq!(restart.shared.layout_shown((false, true), restart.at(100)), None);
    restart.typed(110, "c");
    assert_eq!(restart.pass(false, 120), None);
    restart.typed(119, "d");
    assert_eq!((queued(&restart.shared).as_str(), input_waits(&restart.shared)), ("", false));
    assert_eq!(restart.pass(false, 420), Some(4));
    assert!(!restart.shared.discards());
    restart.typed(425, "e");
    assert_eq!(queued(&restart.shared), "e");
}

#[test]
fn a_restore_that_ends_without_the_layout_gives_no_key_to_what_shows_instead() {
    for ends in [500, 15_000] {
        let mut restart = Restart::new();
        restart.typed(10, "ab");
        assert_eq!(restart.pass(true, 20), None);
        restart.typed(ends - 1, "c");
        assert_eq!(restart.pass(true, ends), None);
        assert_eq!(restart.pass(false, ends + 1), None);
        assert_eq!(restart.pass(false, ends + 301), Some(3));
        assert_eq!(queued(&restart.shared), "");
    }
}

#[test]
fn no_key_outlives_a_change_of_window_or_the_frame_it_was_typed_in() {
    let mut restart = Restart::new();
    restart.typed_in(1, 10, "a").typed_in(2, 11, "b").typed_in(0, 12, "c");
    restart.shared.enqueue(focus());
    assert_eq!((queued(&restart.shared).as_str(), restart.shared.pending.len()), ("", 1), "the window's own events go on");
    restart.pass(false, 100);
    restart.typed_in(2, 150, "d");
    assert_eq!(restart.pass(false, 500), Some(4));
    assert_eq!(queued(&restart.shared), "");
}

#[test]
fn a_prompt_takes_only_what_is_typed_once_it_shows() {
    // At init, before the command loop ever ran.
    let mut restart = Restart::new();
    restart.typed(1, "y");
    let shows = |restart: &mut Restart| {
        restart.shared.prompt_painted();
        restart.shared.prompt_drawn();
        restart.start = observe_platform_now();
    };
    restart.shared.asks(Some(1));
    restart.typed(2, "y");
    restart.shared.prompt_drawn();
    restart.typed(3, "y");
    assert_eq!(queued(&restart.shared), "", "nor by a read that shows nothing");
    shows(&mut restart);
    restart.typed(1, "no");
    assert_eq!(queued(&restart.shared), "no");
    // What is left does not answer the next prompt,
    restart.shared.asks(Some(2));
    assert_eq!(queued(&restart.shared), "");
    shows(&mut restart);
    restart.typed(1, "y");
    // a read that asks nothing, or the command loop.
    restart.shared.asks(None);
    restart.typed(2, "z");
    assert_eq!(queued(&restart.shared), "");
}

#[test]
fn a_prompt_gets_the_window() {
    let mut restart = Restart::new();
    restart.shared.yield_screen();
    assert!(restart.shared.can_paint());
}

#[test]
fn a_burst_that_goes_on_is_dropped_to_its_pause() {
    let mut restart = Restart::new();
    restart.typed(90, "a");
    assert_eq!(restart.pass(false, 100), None);
    restart.typed(350, "b").typed(600, "c");
    assert_eq!(restart.pass(false, 899), None);
    restart.typed(901, "d").typed(950, "e");
    assert_eq!(queued(&restart.shared), "de", "the pause ended it");
    assert_eq!(restart.pass(false, 951), Some(3));
}

#[test]
fn a_held_key_is_dropped_for_two_seconds_at_most() {
    let mut restart = Restart::new();
    restart.typed(90, "a");
    restart.pass(false, 100);
    for ms in (120..2100).step_by(30) { restart.typed(ms, "a"); }
    assert_eq!(queued(&restart.shared), "");
    restart.typed(2100, "b");
    assert_eq!(queued(&restart.shared), "b");
}

#[test]
fn typing_that_starts_at_the_layout_acts_at_once() {
    let mut restart = Restart::new();
    restart.pass(false, 100);
    // Then a prompt it opens takes typeahead, as ever.
    restart.typed(110, "x");
    restart.shared.asks(Some(1));
    restart.typed(111, "y");
    assert_eq!(queued(&restart.shared), "xy");
    assert_eq!(restart.pass(false, 112), Some(0));
}

#[test]
fn a_quit_always_passes_and_gives_up_on_a_restore_that_hangs() {
    let mut restart = Restart::new();
    restart.quit();
    assert_eq!(restart.shared.pending.len(), 1);
    assert!(!restart.shared.layout_awaited(true, restart.at(0)), "the launch screen stays");
    assert_eq!(restart.shared.discard.as_ref().unwrap().wait(restart.at(0)), Some(SCREEN));
    assert!(restart.shared.layout_awaited(true, restart.at(1000)));
    restart.typed(1100, "a");
    restart.quit();
    assert_eq!(restart.pass(true, 1200), None);
    assert_eq!(restart.pass(true, 1500), Some(1));
}

#[test]
fn a_paint_owed_does_not_hold_back_a_layout_on_screen() {
    let mut restart = Restart::new();
    restart.shared.layout_awaited(false, restart.at(10));
    let shown = |restart: &mut Restart| { let now = restart.at(20); restart.shared.layout_shown((true, true), now); restart.shared.discard.as_ref().unwrap().ends() };
    assert_eq!(shown(&mut restart), None);
    restart.shared.presentation += 1;
    assert_eq!(shown(&mut restart), Some(restart.at(320)));
}

#[test]
fn a_cold_start_keeps_what_is_typed() {
    let mut restart = Restart { shared: Shared::default(), start: observe_platform_now() };
    restart.typed(10, "ab");
    assert_eq!(restart.pass(false, 20), None);
    assert_eq!(queued(&restart.shared), "ab");
    assert!(restart.shared.can_paint() && restart.shared.discard_wait().is_none());
}
