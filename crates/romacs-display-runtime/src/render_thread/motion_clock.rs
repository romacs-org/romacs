//! The one clock of a native window's motion: its text animations and face
//! transitions.
//!
//! Each says when it next changes what it shows ([`Motion`]). The earliest,
//! on the window's one time grid (`motion_grid`), is its next motion frame
//! (`FrameCoordinator::pace_motion`), so motions started at different times
//! share their frames. Every drawn frame, whatever it is for, carries all the
//! motion in its window.

use std::num::NonZeroU32;

use romacs_display_protocol::frame_time::EventTime;

use super::motion_grid::{divisor, next_change};

/// Most frames a second a loop asks for: 33 at 165 Hz, 30 at 60 and 120,
/// 25 at 75.
pub(super) const LOOP_RATE: u32 = 33;
/// Most a motion that ends asks for.
const ONE_SHOT_RATE: u32 = 60;

/// What some motion asks of its window's clock: nothing by default.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Motion {
    /// Frames a second, for what moves all the time.
    rate: Option<NonZeroU32>,
    /// What holds still and then moves on.
    hold: Option<Hold>,
}

/// Still UNTIL then, at RATE frames a second after.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Hold {
    until: EventTime,
    rate: NonZeroU32,
}

impl Motion {
    /// A loop registered at FPS, 0 for none.
    pub(super) fn looping(fps: u32) -> Self {
        Self { rate: NonZeroU32::new(fps.min(LOOP_RATE)), hold: None }
    }

    pub(super) fn one_shot() -> Self {
        Self { rate: NonZeroU32::new(ONE_SHOT_RATE), hold: None }
    }

    /// The same, holding still UNTIL then.
    pub(super) fn holding(self, until: EventTime) -> Self {
        Self { rate: None, hold: self.rate.map(|rate| Hold { until, rate }) }
    }

    /// Both motions, drawn by the same frames.
    pub(super) fn and(self, other: Self) -> Self {
        let hold = match (self.hold, other.hold) {
            (Some(a), Some(b)) => Some(Hold { until: a.until.min(b.until), rate: a.rate.max(b.rate) }),
            (a, b) => a.or(b),
        };
        Self { rate: self.rate.max(other.rate), hold }
    }
}

/// Where a window's grid starts, its first frame, and the last one it drew.
#[derive(Debug, Default)]
pub(super) struct MotionClock {
    start: Option<EventTime>,
    last: Option<EventTime>,
}

impl MotionClock {
    pub(super) fn drew(&mut self, at: EventTime) {
        self.start.get_or_insert(at);
        self.last = Some(at);
    }

    /// A draw failed. Its recovery has a pace of its own, so motion asks for
    /// nothing until a frame is drawn, which carries it.
    pub(super) fn failed(&mut self) { self.last = None; }

    /// When MOTION next needs a frame on an HZ display: the tick after the
    /// last frame's, or the one after a hold ends. It stays the same until
    /// another frame is drawn.
    pub(super) fn due(&self, motion: Motion, hz: NonZeroU32) -> Option<EventTime> {
        let (start, last) = self.start.zip(self.last)?;
        let next = |after: EventTime, cap| start.plus(next_change(after.saturating_since(start), hz, divisor(hz, cap)));
        let ticks = motion.rate.map(|rate| next(last, rate));
        let hold = motion.hold.map(|hold| next(hold.until.max(last), hold.rate));
        ticks.into_iter().chain(hold).min()
    }
}
