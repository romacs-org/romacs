//! The time grid a window's motion is drawn on: pure arithmetic over times
//! since the grid's start and whole rates a second.

use std::num::NonZeroU32;
use std::time::Duration;

const SECOND: u128 = Duration::from_secs(1).as_nanos();

/// A tick every DIVISOR-th refresh of an HZ display. Which tick a time falls
/// in follows from that time alone, so a late frame skips the ticks it missed
/// and moves none of those after it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Grid { hz: NonZeroU32, divisor: NonZeroU32 }

impl Grid {
    /// The grid of an HZ display with the most ticks a second up to CAP.
    #[must_use]
    pub fn new(hz: NonZeroU32, cap: NonZeroU32) -> Self { Self { hz, divisor: hz.div_ceil(cap) } }

    /// The tick T falls in, 0 the first.
    #[must_use]
    pub fn tick(self, t: Duration) -> u64 { self.periods(t, 0) }

    /// When TICK starts: the first time that falls in it.
    #[must_use]
    pub fn start(self, tick: u64) -> Duration {
        let refresh = u128::from(tick) * u128::from(self.divisor.get());
        Duration::from_nanos_u128((refresh * SECOND).div_ceil(u128::from(self.hz.get())))
    }

    /// HOLD in whole ticks, the nearest number and at least one.
    pub(crate) fn ticks(self, hold: Duration) -> u64 { self.periods(hold, 1).max(1) }

    /// The whole ticks in T and HALVES of one.
    fn periods(self, t: Duration, halves: u128) -> u64 {
        let period = u128::from(self.divisor.get()) * SECOND;
        let refreshes = t.as_nanos() * u128::from(self.hz.get());
        u64::try_from((2 * refreshes + halves * period) / (2 * period)).unwrap_or(u64::MAX)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::film::tests::grid;

    #[test]
    fn ticks_keep_to_the_cap_on_every_display() {
        for (hz, cap, divisor) in [(165, 33, 5), (144, 33, 5), (120, 33, 4), (75, 33, 3), (60, 33, 2), (30, 33, 1), (59, 60, 1)] {
            assert_eq!(grid(hz, cap).divisor.get(), divisor, "{hz} Hz, {cap} a second");
        }
    }

    /// Days in, at rates no whole number of nanoseconds divides: a tick
    /// starts at its first nanosecond, so a wake then is never too early.
    #[test]
    fn a_tick_starts_at_its_first_nanosecond() {
        for (hz, cap) in [(165, 33), (164, 33), (144, 33), (60, 60), (240, 33)] {
            let grid = grid(hz, cap);
            for from in [Duration::ZERO, Duration::from_hours(100)] {
                for tick in (1..=100).map(|step| grid.tick(from) + step) {
                    let start = grid.start(tick);
                    assert_eq!((grid.tick(start), grid.tick(start.checked_sub(Duration::from_nanos(1)).unwrap())), (tick, tick - 1));
                }
            }
        }
    }
}
