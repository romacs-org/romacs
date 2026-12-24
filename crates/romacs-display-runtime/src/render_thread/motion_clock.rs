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
    /// When what holds still moves on.
    moves_on: Option<EventTime>,
}

impl Motion {
    /// A loop registered at FPS, 0 for none.
    pub(super) fn looping(fps: u32) -> Self {
        Self { rate: NonZeroU32::new(fps.min(LOOP_RATE)), moves_on: None }
    }

    pub(super) fn one_shot() -> Self {
        Self { rate: NonZeroU32::new(ONE_SHOT_RATE), moves_on: None }
    }

    pub(super) fn holding_until(at: EventTime) -> Self {
        Self { rate: None, moves_on: Some(at) }
    }

    /// Both motions, drawn by the same frames.
    pub(super) fn and(self, other: Self) -> Self {
        Self {
            rate: self.rate.max(other.rate),
            moves_on: self.moves_on.into_iter().chain(other.moves_on).min(),
        }
    }
}

/// The first frame a window drew, where its grid starts, and the last.
#[derive(Debug, Default)]
pub(super) struct MotionClock(Option<(EventTime, EventTime)>);

impl MotionClock {
    pub(super) fn drew(&mut self, at: EventTime) {
        let first = self.0.map_or(at, |(first, _)| first);
        self.0 = Some((first, at));
    }

    /// When MOTION next needs a frame on an HZ display: the tick after the
    /// last frame's, or the refresh after a hold ends. It stays the same
    /// until another frame is drawn.
    pub(super) fn due(&self, motion: Motion, hz: NonZeroU32) -> Option<EventTime> {
        let (start, last) = self.0?;
        let next = |after: EventTime, every| start.plus(next_change(after.saturating_since(start), hz, every));
        let ticks = motion.rate.map(|cap| next(last, divisor(hz, cap)));
        let hold = motion.moves_on.map(|at| next(at.max(last), NonZeroU32::MIN));
        ticks.into_iter().chain(hold).min()
    }
}
