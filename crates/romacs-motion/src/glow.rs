//! Light that rises and falls: a level along a few keys, and when it next
//! looks otherwise. It knows no box and no colour.

use std::sync::Arc;
use std::time::Duration;

use crate::{Change, Grid};

/// The most keys a glow has.
pub const MAX_KEYS: usize = 64;
/// How long a glow takes, at least and at most.
const LENGTH: std::ops::RangeInclusive<Duration> = Duration::from_millis(30)..=Duration::from_mins(1);
/// Ticks of the grid between two looks of a loop: light in place needs no more.
const STEP: u64 = 2;

/// How light it is WHEN a share of the length has passed, both of `ONE`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
struct Key { when: u16, level: u16 }

const ONE: f32 = 65535.0;

#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum BadGlow {
    #[error("a glow takes {} to {} ms, not {}", LENGTH.start().as_millis(), LENGTH.end().as_millis(), .0.as_millis())]
    Length(Duration),
    #[error("a glow has 1 to {MAX_KEYS} keys, not {0}")]
    Keys(usize),
    #[error("key {0} is not in order, or not a share and a level from 0 to 1")]
    Key(usize),
}

/// A light's levels over its length, straight between two keys.
#[derive(Clone, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub struct Glow { keys: Vec<Key>, length: Duration }

impl Glow {
    /// The glow of KEYS, each when, as a share of LENGTH, and how light.
    ///
    /// # Errors
    /// The first limit it does not keep.
    pub fn new(length: Duration, keys: &[(f64, f64)]) -> Result<Self, BadGlow> {
        if !LENGTH.contains(&length) { return Err(BadGlow::Length(length)); }
        if keys.is_empty() || keys.len() > MAX_KEYS { return Err(BadGlow::Keys(keys.len())); }
        let share = |v: f64| (0.0..=1.0).contains(&v);
        let good = |at: usize| share(keys[at].0) && share(keys[at].1) && (at == 0 || keys[at - 1].0 <= keys[at].0);
        if let Some(bad) = (0..keys.len()).find(|&at| !good(at)) { return Err(BadGlow::Key(bad)); }
        Ok(Self { keys: keys.iter().map(|&(when, level)| Key { when: of_one(when), level: of_one(level) }).collect(), length })
    }

    #[must_use]
    pub fn length(&self) -> Duration { self.length }

    /// How light it is at SHARE of its length.
    fn level(&self, share: f32) -> f32 {
        let after = self.keys.partition_point(|key| f32::from(key.when) <= share * ONE);
        let (Some(a), Some(b)) = (after.checked_sub(1).map(|at| self.keys[at]), self.keys.get(after)) else {
            return f32::from(self.keys[after.min(self.keys.len() - 1)].level) / ONE;
        };
        let part = (share * ONE - f32::from(a.when)) / f32::from(b.when - a.when);
        (f32::from(a.level) + (f32::from(b.level) - f32::from(a.level)) * part) / ONE
    }

    /// A loop's level at T on GRID, and when it next looks otherwise: none if
    /// never. Every copy is at the same place of its loop.
    fn looped(&self, grid: Grid, t: Duration) -> (f32, Option<Change<Duration>>) {
        let steps = grid.ticks(self.length).div_ceil(STEP);
        let now = grid.tick(t) / STEP;
        let level = |step: u64| self.level(ratio(step % steps, steps));
        let current = level(now);
        let shown = seen(current);
        let change = (now + 1..=now + steps).find(|&step| seen(level(step)) != shown).map(|step| {
            let next = grid.start(step * STEP);
            let slow = if seen(level(step + 1)) == shown { next } else { grid.start((step + 1) * STEP) };
            Change { next, slow }
        });
        (current, change)
    }
}

/// SHARE, from 0 to 1, of `ONE`.
#[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "0 to 65535")]
fn of_one(share: f64) -> u16 { (share * f64::from(ONE)).round() as u16 }

#[expect(clippy::cast_precision_loss, reason = "a loop has a few thousand steps at most")]
fn ratio(at: u64, of: u64) -> f32 { at as f32 / of as f32 }

/// LEVEL as a screen of 256 shades shows it.
#[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "0 to 255")]
fn seen(level: f32) -> u8 { (level * 255.0).round() as u8 }

/// A glow under way: over and over on its window's grid, or once.
#[derive(Clone, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub struct Lit { pub glow: Arc<Glow>, pub once: Option<Once> }

/// From START, on the clock of what draws it, for LENGTH.
#[derive(Clone, Copy, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub struct Once { pub start: Duration, pub length: Duration }

/// The time a light is drawn at: AT on its window's GRID, CLOCK on the one
/// that `Once` counts on, and whether anything moves.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LightTime { pub grid: Grid, pub at: Duration, pub clock: Duration, pub moving: bool }

/// The frames lights ask for: every one, or one at a change.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Ask { pub every: bool, pub change: Option<Change<Duration>> }

impl Ask {
    #[must_use]
    pub fn and(self, other: Self) -> Self {
        Self { every: self.every || other.every, change: self.change.into_iter().chain(other.change).reduce(Change::first) }
    }

    fn at(next: Duration) -> Self { Self { every: false, change: Some(Change { next, slow: next }) } }
}

impl Lit {
    /// How light it is at TIME, and the frames it asks for. Where nothing
    /// moves a loop rests on its first key, one that ends shows nothing, and
    /// each still says what it would ask for.
    #[must_use]
    pub fn at(&self, time: LightTime) -> (f32, Ask) {
        let LightTime { grid, at, clock, moving } = time;
        let Some(Once { start, length }) = self.once else {
            let (level, change) = self.glow.looped(grid, at);
            return if moving { (level, Ask { every: false, change }) } else { (self.still(), change.map_or_else(Ask::default, |_| Ask::at(at))) };
        };
        // Not begun: a frame can be older than what it shows.
        let Some(age) = clock.checked_sub(start) else { return (0.0, Ask::at(at + start.saturating_sub(clock))) };
        if age >= length { return (0.0, Ask::default()); }
        let level = if moving { self.glow.level(age.as_secs_f32() / length.as_secs_f32()) } else { 0.0 };
        (level, Ask { every: true, change: None })
    }

    /// How light it is where there is no time.
    #[must_use]
    pub fn still(&self) -> f32 { if self.once.is_none() { self.glow.level(0.0) } else { 0.0 } }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::film::tests::grid;

    const MS: Duration = Duration::from_millis(1);

    fn glow(ms: u32, keys: &[(f64, f64)]) -> Arc<Glow> { Arc::new(Glow::new(MS * ms, keys).unwrap()) }

    fn time(grid: Grid, at: Duration) -> LightTime { LightTime { grid, at, clock: at, moving: true } }

    /// A loop that rests asks for its next beat, not for a frame a tick, and
    /// one that never changes for none.
    #[test]
    fn a_loop_asks_for_the_first_tick_it_looks_otherwise() {
        let beat = Lit { glow: glow(1400, &[(0.0, 0.0), (0.08, 0.3), (0.2, 0.05), (0.3, 0.22), (0.55, 0.0)]), once: None };
        for grid in [grid(60, 33), grid(165, 33), grid(75, 33)] {
            let looks = |tick| seen(beat.at(time(grid, grid.start(tick))).0);
            for tick in 0..200 {
                let next = (tick + 1..tick + 100).find(|&later| looks(later) != looks(tick)).map(|tick| grid.start(tick));
                assert_eq!(beat.at(time(grid, grid.start(tick))).1.change.map(|change| change.next), next, "tick {tick} of {grid:?}");
            }
        }
        let steady = Lit { glow: glow(900, &[(0.0, 0.2), (1.0, 0.2)]), once: None };
        assert_eq!(steady.at(time(grid(60, 33), MS * 5000)), (steady.still(), Ask::default()));
    }

    #[test]
    fn a_two_step_loop_cannot_skip_a_step_at_slow_pace() {
        let grid = grid(60, 33);
        let light = Lit { glow: glow(133, &[(0.0, 0.0), (0.5, 1.0)]), once: None };
        for tick in 0..4 {
            let (level, ask) = light.at(time(grid, grid.start(tick)));
            let change = ask.change.unwrap();
            assert_ne!(seen(light.at(time(grid, change.slow)).0), seen(level), "tick {tick}");
            assert_eq!(change.slow, change.next, "tick {tick}");
        }
    }

    #[test]
    fn slow_pacing_wakes_one_step_after_the_change_even_on_a_plateau() {
        let grid = grid(60, 33);
        let light = Lit { glow: glow(1000, &[(0.0, 0.0), (0.5, 1.0)]), once: None };
        for tick in 0..30 {
            let (level, ask) = light.at(time(grid, grid.start(tick)));
            let change = ask.change.unwrap();
            assert_ne!(seen(light.at(time(grid, change.slow)).0), seen(level), "tick {tick}");
            assert_eq!(change.slow, grid.start(grid.tick(change.next) + STEP), "tick {tick}");
        }
    }

    /// One that ends asks for every refresh while it is lit and for none
    /// after; one not begun, as in a frame older than it, for one frame when
    /// it does.
    #[test]
    fn a_light_that_ends_asks_only_while_it_lasts() {
        let flash = Lit { glow: glow(240, &[(0.0, 0.5), (1.0, 0.0)]), once: Some(Once { start: MS * 1000, length: MS * 100 }) };
        let at = |ms| flash.at(time(grid(120, 33), MS * ms));
        assert_eq!(at(990), (0.0, Ask::at(MS * 1000)));
        assert!(at(1000).0 > 0.49 && (0.24..0.26).contains(&at(1050).0), "its own length, not the glow's");
        assert!(at(1099).1.every);
        assert_eq!(at(1100), (0.0, Ask::default()));
        assert_eq!(flash.at(LightTime { moving: false, ..time(grid(60, 33), MS * 1050) }).0.to_bits(), 0, "nothing moves");
    }
}
