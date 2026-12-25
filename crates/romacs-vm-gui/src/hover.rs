//! When Lisp looks at what the pointer is over (`romacs--pointer-look`,
//! lisp/ui/romacs-hover.el), for the help its text carries. The display
//! keeps only the pointer's latest place (`PaintSender::pointer_over`), so
//! any number of motions, also while Lisp was busy, ask for one look, and a
//! place already looked at asks for none.
use romacs_core::{Step, TurnId};
use romacs_display_runtime::input_bridge::FramePlace;
use romacs_vm::Vm;
use romacs_vm_gui::turn_waits::TurnWaits;
use std::time::{Duration, Instant};

/// The least time between two looks.
const BETWEEN: Duration = Duration::from_millis(50);

#[derive(Default)]
pub struct Hover {
    /// The place last looked at: None is over no frame.
    seen: Option<FramePlace>,
    last: Option<Instant>,
    /// The last look's turn, which a function it called may have parked.
    turn: Option<TurnId>,
    /// The pointer moved and no look answered it yet: the last one is
    /// parked, or was less than `BETWEEN` ago.
    waiting: bool,
}

impl Hover {
    /// How long from NOW until PLACE is looked at: None when it was. A
    /// place reached sooner than `BETWEEN` after the last look waits its
    /// turn, so the one the pointer stops at is looked at too.
    fn due(&self, place: Option<FramePlace>, now: Instant) -> Option<Duration> {
        if place == self.seen { return None; }
        Some(self.last.map_or(Duration::ZERO, |last| BETWEEN.saturating_sub(now.saturating_duration_since(last))))
    }

    /// Whether there may be a place to look at: the pointer MOVED since
    /// this was last asked, or a move waits. An idle pass asks nothing else
    /// while the pointer rests.
    pub fn moved(&mut self, moved: impl FnOnce() -> bool) -> bool {
        self.waiting = self.waiting || moved();
        self.waiting
    }

    /// Look at PLACE if it is due at NOW: whether the look showed, changed
    /// or hid a help, and how long to wait for the next. No look starts
    /// while the last is parked in WAITS; its end wakes the loop.
    pub fn turn(&mut self, vm: &mut Vm, waits: &mut TurnWaits, place: Option<FramePlace>, now: Instant) -> Result<(bool, Option<Duration>), String> {
        if self.turn.is_some_and(|id| waits.holds(id)) { return Ok((false, None)); }
        let due = self.due(place, now);
        self.waiting = due.is_some_and(|wait| !wait.is_zero());
        if self.waiting || due.is_none() { return Ok((false, due)); }
        let id = waits.next_id();
        (self.seen, self.last, self.turn) = (place, Some(now), Some(id));
        romacs_display_protocol::call_count::count("hover.look");
        let step = vm.run_pointer_turn(id, place)?;
        let changed = step.is_some();
        if let Some(Step::Waiting(wait)) = step { waits.park_lisp(id, wait); }
        Ok((changed, None))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A burst of motion is one look at once and one at its end, and a
    /// resting pointer none.
    #[test]
    fn a_burst_of_motion_ends_in_a_look_at_its_last_place() {
        let start = Instant::now();
        let at = |ms| start + Duration::from_millis(ms);
        let place = |x| Some((1, (x, 0)));
        let mut hover = Hover::default();
        assert_eq!(hover.due(None, start), None, "over nothing from the start");
        assert_eq!(hover.due(place(1), start), Some(Duration::ZERO));
        (hover.seen, hover.last) = (place(1), Some(start));
        assert_eq!(hover.due(place(2), at(10)), Some(Duration::from_millis(40)));
        assert_eq!(hover.due(place(3), at(20)), Some(Duration::from_millis(30)));
        assert_eq!(hover.due(place(3), at(50)), Some(Duration::ZERO), "the place it stopped at");
        (hover.seen, hover.last) = (place(3), Some(at(50)));
        assert_eq!(hover.due(place(3), at(5000)), None, "a resting pointer");
        assert_eq!(hover.due(None, at(5000)), Some(Duration::ZERO), "leaving the frame");
    }

    /// Lisp looks at the place the host's look was due for, not at where the
    /// pointer went meanwhile: that place gets a look of its own.
    #[test]
    fn lisp_looks_at_the_place_the_host_found() {
        let (mut vm, mut waits, mut hover) = (Vm::new(), TurnWaits::default(), Hover::default());
        vm.eval_source("(defun romacs--pointer-look (over) (setq looked (list over (eq (car over) (selected-frame)))))").unwrap();
        let frame = vm.eval_source("(frame-id)").unwrap().display().unwrap().parse().unwrap();
        for (place, seen) in [(Some((frame, (3, 4))), "(3 . 4)"), (Some((frame, (30, 40))), "(30 . 40)"), (None, "nil")] {
            hover.last = None;
            assert!(hover.moved(|| true));
            assert_eq!(hover.turn(&mut vm, &mut waits, place, Instant::now()), Ok((true, None)));
            assert!(!hover.moved(|| false), "a resting pointer");
            assert_eq!(vm.eval_source("(cdr (car looked))").unwrap().display().unwrap(), seen);
            assert_eq!(vm.eval_source("(car (cdr looked))").unwrap().is_t(), place.is_some());
        }
        // A move too soon after a look keeps asking until its own look.
        assert!(hover.moved(|| true));
        let now = hover.last.unwrap();
        assert_eq!(hover.turn(&mut vm, &mut waits, Some((frame, (5, 6))), now), Ok((false, Some(BETWEEN))));
        assert!(hover.moved(|| false), "the place it stopped at");
        assert_eq!(hover.turn(&mut vm, &mut waits, Some((frame, (5, 6))), now + BETWEEN), Ok((true, None)));
        assert!(!hover.moved(|| false));
    }
}
