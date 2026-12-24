//! The time grid motion is drawn on: pure arithmetic over times since the
//! grid's start and whole rates a second.
//!
//! A tick is every DIVISOR-th refresh of an HZ display. Which tick a time
//! falls in follows from that time alone, so a late frame skips the ticks it
//! missed and moves none of those after it.

use std::num::NonZeroU32;
use std::time::Duration;

const SECOND: u128 = Duration::from_secs(1).as_nanos();

/// The fewest refreshes of an HZ display between ticks that keep them to
/// CAP a second.
pub(super) fn divisor(hz: NonZeroU32, cap: NonZeroU32) -> NonZeroU32 {
    hz.div_ceil(cap)
}

/// The tick T falls in, 0 the first.
pub(super) fn tick_at(t: Duration, hz: NonZeroU32, divisor: NonZeroU32) -> u128 {
    t.as_nanos() * u128::from(hz.get()) / (u128::from(divisor.get()) * SECOND)
}

/// When the tick after the one T falls in starts: always later than T.
pub(super) fn next_change(t: Duration, hz: NonZeroU32, divisor: NonZeroU32) -> Duration {
    let refresh = (tick_at(t, hz, divisor) + 1) * u128::from(divisor.get());
    Duration::from_nanos_u128((refresh * SECOND).div_ceil(u128::from(hz.get())))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn n(value: u32) -> NonZeroU32 { NonZeroU32::new(value).unwrap() }

    #[test]
    fn ticks_are_a_whole_divisor_of_the_refresh_at_or_under_the_cap() {
        for (hz, cap, expected) in [(165, 33, 5), (120, 33, 4), (60, 33, 2), (75, 33, 3), (240, 33, 8), (30, 33, 1),
                                    (165, 60, 3), (120, 60, 2), (60, 60, 1), (59, 60, 1), (165, 30, 6)] {
            assert_eq!(divisor(n(hz), n(cap)), n(expected), "{hz} Hz, {cap} a second");
        }
    }

    /// Each change starts exactly its own tick, days in, at rates no whole
    /// number of nanoseconds divides; a late frame lands on the same grid.
    #[test]
    fn late_frames_skip_ticks_and_never_shift_them() {
        let late = Duration::from_micros(2900);
        for (hz, every) in [(165, 5), (164, 5), (144, 3), (60, 1), (240, 4)] {
            let (hz, every) = (n(hz), n(every));
            for from in [Duration::ZERO, Duration::from_hours(100)] {
                let (mut on_time, mut delayed) = (from, from);
                for step in 1..=100 {
                    let tick = tick_at(from, hz, every) + step;
                    on_time = next_change(on_time, hz, every);
                    delayed = next_change(delayed + late, hz, every);
                    assert_eq!((tick_at(on_time, hz, every), delayed), (tick, on_time));
                    assert_eq!(tick_at(on_time.checked_sub(Duration::from_nanos(1)).unwrap(), hz, every), tick - 1);
                }
                let skipped = next_change(on_time + Duration::from_secs(1), hz, every);
                assert!(tick_at(skipped, hz, every) > tick_at(on_time, hz, every) + 5);
            }
        }
    }
}
