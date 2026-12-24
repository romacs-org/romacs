//! The tail of a box that jumps: its front is at once where the box went,
//! and its trailing side catches up.

use std::time::Duration;

use crate::curve::decay;

/// What is left of the way shrinks by a third every 12 ms (`exp(-t / 30 ms)`),
/// however often another step adds to it: a tail has no duration to start
/// over.
const RATE: f32 = 1.0 / 0.030;
/// The most steps of the box's own size a tail is long, and the longest
/// jump that leaves one: a longer one would come from a place between that
/// the box never was at.
const STEPS: f32 = 2.0;

/// A tail along one axis: how far its end was behind the box's trailing
/// side at a time, positive when the box went down or right.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Trail {
    behind: f32,
    at: Duration,
}

impl Trail {
    /// The tail at NOW of a box SIZE long along the axis whose trailing side
    /// just went BY, after this one. What was left goes on the same way;
    /// turned round, the box leaves a tail from where it last was alone.
    #[must_use]
    pub fn moved(self, by: f32, size: f32, now: Duration) -> Self {
        let longest = STEPS * size;
        // Half a pixel for the sides' own rounding.
        if by.abs() > longest + 0.5 {
            return Self::default();
        }
        let left = self.behind_at(now);
        let left = if left * by > 0.0 { left } else { 0.0 };
        Self { behind: (left + by).clamp(-longest, longest), at: now }
    }

    /// How far behind its end still is at NOW.
    #[must_use]
    pub fn behind_at(self, now: Duration) -> f32 {
        self.behind * decay(RATE, now.saturating_sub(self.at).as_secs_f32())
    }
}
