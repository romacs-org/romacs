//! The one clock of a native window's motion: everything that moves in it
//! (`frame_compositor::Mover`).
//!
//! Each says when it next changes what it shows ([`Motion`]). The earliest,
//! on the window's one time grid (`romacs_motion::Grid`), is its next motion frame
//! (`FrameCoordinator::pace_motion`), so motions started at different times
//! share their frames. Every drawn frame, whatever it is for, carries all the
//! motion in its window.
//!
//! Where frames come late, the machine has better things to do: loops then ask
//! for half as many ([`Pace`]). What they show is told by the time alone, so
//! they go as fast as before, in longer steps.

use std::num::NonZeroU32;
use std::time::Duration;

use romacs_display_protocol::frame_time::EventTime;
use romacs_motion::{Change, Grid};

/// Most frames a second a loop asks for: 33 at 165 Hz, 30 at 60 and 120,
/// 25 at 75.
pub(super) const LOOP_RATE: u32 = 33;
/// Most a motion that ends asks for.
const ONE_SHOT_RATE: u32 = 60;
/// A rate above every display's: a frame at each refresh.
const EVERY_REFRESH: NonZeroU32 = NonZeroU32::MAX;

/// What some motion asks of its window's clock: nothing by default.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Motion {
    /// Frames a second, for what moves all the time.
    rate: Option<NonZeroU32>,
    /// What holds still and then moves on.
    hold: Option<Hold>,
    /// When something changes that knows its own ticks of the grid.
    change: Option<Change<EventTime>>,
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
        Self { rate: NonZeroU32::new(fps.min(LOOP_RATE)), ..Self::default() }
    }

    pub(super) fn one_shot() -> Self {
        Self { rate: NonZeroU32::new(ONE_SHOT_RATE), ..Self::default() }
    }

    /// A frame at every refresh, whatever the display.
    pub(super) fn every_refresh() -> Self {
        Self { rate: Some(EVERY_REFRESH), ..Self::default() }
    }

    /// One CHANGE, at ticks of the window's grid at `LOOP_RATE`.
    pub(super) fn changing(change: Change<EventTime>) -> Self {
        Self { change: Some(change), ..Self::default() }
    }

    /// The same, holding still UNTIL then.
    pub(super) fn holding(self, until: EventTime) -> Self {
        Self { rate: None, hold: self.rate.map(|rate| Hold { until, rate }), ..self }
    }

    /// Whether a frame drawn AT moves it: what holds still past then does not.
    pub(super) fn moves_by(self, at: EventTime) -> bool {
        self.rate.is_some() || self.hold.is_some_and(|hold| hold.until <= at) || self.change.is_some_and(|change| change.next <= at)
    }

    /// Both motions, drawn by the same frames.
    pub(super) fn and(self, other: Self) -> Self {
        let hold = match (self.hold, other.hold) {
            (Some(a), Some(b)) => Some(Hold { until: a.until.min(b.until), rate: a.rate.max(b.rate) }),
            (a, b) => a.or(b),
        };
        let change = self.change.into_iter().chain(other.change).reduce(Change::first);
        Self { rate: self.rate.max(other.rate), hold, change }
    }
}

/// Motion frames late in a row after which loops ask for half as many, and
/// those in time after which they ask for all again.
const LATE_FRAMES: u32 = 4;
const TIMELY_FRAMES: u32 = 60;
/// Frames in a row within half a refresh of the one before, each asked for at
/// once, that tell that no display holds them. The clock's ticks pace the rest.
const UNHELD_FRAMES: u32 = 2;
/// The longest wait, in ticks at `LOOP_RATE`, there is for that reason: two
/// pictures of a film that holds each 99 ms.
const LONGEST_SLOW: u64 = 6;

/// How often loops draw: as asked, or half as often.
#[derive(Debug, Default)]
struct Pace {
    slow: bool,
    /// The motion frames in a row that spoke for the other.
    against: u32,
}

impl Pace {
    /// A motion frame was drawn, LATE by a tick or more or not.
    fn drew(&mut self, late: bool) {
        self.against = if late == self.slow { 0 } else { self.against + 1 };
        if self.against == if self.slow { TIMELY_FRAMES } else { LATE_FRAMES } {
            *self = Self { slow: !self.slow, against: 0 };
        }
    }

    /// The ticks to wait where WAIT are asked for.
    fn ticks(&self, wait: u64) -> u64 {
        if self.slow { (2 * wait).min(LONGEST_SLOW).max(wait) } else { wait }
    }

    /// Which of CHANGE's times to draw at, on GRID from its tick FROM.
    fn change(&self, change: Change<Duration>, grid: Grid, from: u64) -> Duration {
        if self.slow && grid.tick(change.slow) <= from + LONGEST_SLOW { change.slow } else { change.next }
    }
}

/// Where a window's grid starts, its first frame, and the last one it drew.
#[derive(Debug, Default)]
pub(super) struct MotionClock {
    start: Option<EventTime>,
    last: Option<EventTime>,
    /// When a frame was last asked for, and when it is late.
    asked: Option<(EventTime, EventTime)>,
    /// Before when the next frame is too soon for a display that holds a
    /// redraw to its refresh, while something moves at every refresh.
    soon: Option<EventTime>,
    /// The frames in a row that came too soon.
    unheld: u32,
    pace: Pace,
}

impl MotionClock {
    pub(super) fn drew(&mut self, at: EventTime) {
        self.start.get_or_insert(at);
        self.last = Some(at);
        self.unheld = match self.soon.take() {
            Some(soon) if at < soon || self.unheld == UNHELD_FRAMES => UNHELD_FRAMES.min(self.unheld + 1),
            _ => 0,
        };
        // A frame before then was drawn for something else, and tells nothing.
        if let Some((_, late)) = self.asked.take().filter(|&(due, _)| due <= at) { self.pace.drew(late <= at); }
    }

    /// A draw failed. Its recovery has a pace of its own, so motion asks for
    /// nothing until a frame is drawn, which carries it.
    pub(super) fn failed(&mut self) { (self.last, self.asked, self.soon) = (None, None, None); }

    /// The grid a window plays on, on an HZ display, and where on it a frame
    /// drawn AT then is: the first starts it.
    pub(super) fn grid_at(&self, at: EventTime, hz: NonZeroU32) -> (Grid, Duration) {
        let cap = NonZeroU32::new(LOOP_RATE).unwrap_or(NonZeroU32::MIN);
        (Grid::new(hz, cap), at.saturating_since(self.start.unwrap_or(at)))
    }

    /// When MOTION next needs a frame on an HZ display: the tick after the
    /// last frame's, the one after a hold ends, or a change's own, at once for
    /// what moves at every refresh where the display holds redraws, and later
    /// for loops where frames come late. It stays the same until another frame is drawn.
    pub(super) fn due(&mut self, motion: Motion, hz: NonZeroU32) -> Option<EventTime> {
        let (start, last) = self.start.zip(self.last)?;
        self.soon = (motion.rate == Some(EVERY_REFRESH)).then(|| last.plus(Duration::from_secs(1) / hz.get() / 2));
        // The display paces it: a timer that wakes late would lose a refresh.
        if self.soon.is_some() && self.unheld < UNHELD_FRAMES { return Some(last); }
        let next = |after: EventTime, cap| {
            let grid = Grid::new(hz, cap);
            start.plus(grid.start(grid.tick(after.saturating_since(start)) + 1))
        };
        let ticks = motion.rate.map(|rate| next(last, rate));
        let hold = motion.hold.map(|hold| next(hold.until.max(last), hold.rate));
        let ends = [motion.rate, motion.hold.map(|hold| hold.rate)].into_iter().flatten().any(|rate| rate.get() > LOOP_RATE);
        let (grid, since) = self.grid_at(last, hz);
        let tick = |at: EventTime| grid.tick(at.saturating_since(start));
        let from = grid.tick(since);
        let steady = ticks.into_iter().chain(hold).min().map(|due| {
            let wait = tick(due).saturating_sub(from);
            if ends { due } else { due.max(start.plus(grid.start(from + self.pace.ticks(wait)))) }
        });
        let change = motion.change.map(|change| start.plus(self.pace.change(change.map(|at| at.saturating_since(start)), grid, from)));
        let due = steady.into_iter().chain(change).min()?;
        self.asked = Some((due, start.plus(grid.start(tick(due) + 1))));
        Some(due)
    }
}
