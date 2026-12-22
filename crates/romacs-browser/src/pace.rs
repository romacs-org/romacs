//! How fast a framed page paints, and what each paint's end asks of CEF.
//!
//! Pure values: the binary folds every [`Outcome`] of a page's paints into
//! its [`Upkeep`] and does what [`Due`] says.

use crate::frames::Outcome;

/// The most paints a second a framed page makes: a display's rate, and
/// what the frame socket is measured at.
pub const FULL: i32 = 120;

/// The paints a second of a page no surface shows: enough that held input
/// and a picture wait a tenth of a second at most.
const UNWATCHED: i32 = 10;

/// The fewest a display that keeps up badly slows a page to.
const FLOOR: i32 = 30;

/// On-time acks in a row before a page paints faster again.
const RUN: u8 = 30;

/// A page's frame rate: halved by each paint that is late or skipped,
/// doubled by each run of on-time ones, from [`FLOOR`] to [`FULL`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Pace {
    rate: i32,
    /// On-time acks in a row since the rate last changed.
    on_time: u8,
}

impl Default for Pace {
    fn default() -> Self { Self { rate: FULL, on_time: 0 } }
}

impl Pace {
    /// The pace after a paint that ended as OUTCOME.
    #[must_use]
    pub fn step(self, outcome: &Outcome) -> Self {
        match outcome {
            Outcome::Acked if self.rate == FULL => self,
            Outcome::Acked if self.on_time + 1 >= RUN => Self { rate: (self.rate * 2).min(FULL), on_time: 0 },
            Outcome::Acked => Self { on_time: self.on_time + 1, ..self },
            Outcome::Late | Outcome::Skipped => Self { rate: (self.rate / 2).max(FLOOR), on_time: 0 },
            Outcome::Dropped | Outcome::Closed(_) => self,
        }
    }

    /// Paints a second.
    #[must_use]
    pub fn rate(self) -> i32 { self.rate }
}

/// What a page's paints keep between them. A page starts unwatched.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Upkeep {
    /// A surface shows the paints.
    pub watched: bool,
    /// How its display keeps up, kept while no surface shows it.
    pace: Pace,
    /// A repaint is posted and has not run.
    repaint_posted: bool,
}

/// What a paint's end asks of CEF.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Due {
    /// The page's pace changed: set its [`Upkeep::rate`].
    pub paced: bool,
    /// Post the page's repaint: what was skipped may be its last paint.
    pub repaint: bool,
}

impl Upkeep {
    /// The most paints a second CEF is to make of the page; `None` leaves
    /// CEF's own rate, in a helper not FRAMED.
    #[must_use]
    pub fn rate(self, framed: bool) -> Option<i32> {
        framed.then_some(if self.watched { self.pace.rate() } else { UNWATCHED })
    }

    /// The upkeep after a paint that ended as OUTCOME, and what is due.
    #[must_use]
    pub fn after(self, outcome: &Outcome) -> (Self, Due) {
        let pace = self.pace.step(outcome);
        let skipped = *outcome == Outcome::Skipped;
        let due = Due { paced: pace.rate() != self.pace.rate(), repaint: skipped && !self.repaint_posted };
        (Self { pace, repaint_posted: self.repaint_posted || skipped, ..self }, due)
    }

    /// The upkeep once the posted repaint runs: a later skip posts another.
    #[must_use]
    pub fn repainting(self) -> Self { Self { repaint_posted: false, ..self } }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn after(pace: Pace, outcome: &Outcome, times: u8) -> Pace { (0..times).fold(pace, |pace, _| pace.step(outcome)) }

    #[test]
    fn late_and_skipped_paints_slow_a_page_to_the_floor() {
        let rates = [Outcome::Late, Outcome::Skipped, Outcome::Late].iter().scan(Pace::default(), |pace, outcome| {
            *pace = pace.step(outcome);
            Some(pace.rate())
        });
        assert_eq!(rates.collect::<Vec<_>>(), [60, 30, 30]);
    }

    #[test]
    fn only_a_whole_run_of_on_time_acks_speeds_a_page_up() {
        let slow = after(Pace::default(), &Outcome::Late, 2);
        assert_eq!(after(slow, &Outcome::Acked, RUN - 1).rate(), 30);
        assert_eq!(after(slow, &Outcome::Acked, RUN).rate(), 60);
        assert_eq!(after(slow, &Outcome::Acked, 2 * RUN).rate(), 120);
        assert_eq!(after(slow, &Outcome::Acked, u8::MAX).rate(), 120);
        let broken = after(after(slow, &Outcome::Acked, RUN).step(&Outcome::Late), &Outcome::Acked, RUN - 1);
        assert_eq!(broken.rate(), 30, "a late paint starts the run again");
    }

    #[test]
    fn an_unwatched_page_stays_slow_and_keeps_its_pace_for_when_it_is_watched() {
        let page = Upkeep::default();
        let (slow, due) = page.after(&Outcome::Late);
        assert!(due.paced);
        assert_eq!([page, slow].map(|page| page.rate(true)), [Some(10); 2], "no pace raises it");
        let watched = |page| Upkeep { watched: true, ..page };
        assert_eq!([page, slow].map(|page| watched(page).rate(true)), [Some(120), Some(60)]);
        assert_eq!([slow, watched(slow)].map(|page| page.rate(false)), [None; 2], "a headless page keeps CEF's rate");
    }

    #[test]
    fn a_closed_socket_changes_no_pace() {
        let slow = Pace::default().step(&Outcome::Late);
        assert_eq!(slow.step(&Outcome::Closed("gone".into())).step(&Outcome::Dropped), slow);
    }

    #[test]
    fn a_page_has_one_repaint_posted_however_many_paints_it_skips() {
        let (first, due) = Upkeep::default().after(&Outcome::Skipped);
        assert_eq!(due, Due { paced: true, repaint: true });
        let (second, due) = first.after(&Outcome::Skipped);
        assert_eq!(due, Due { paced: true, repaint: false });
        let (acked, due) = second.after(&Outcome::Acked);
        assert_eq!(due, Due::default());
        assert!(acked.repainting().after(&Outcome::Skipped).1.repaint, "a skip after the repaint ran posts another");
    }

    #[test]
    fn a_late_paint_reached_the_display_and_needs_no_repaint() {
        assert!(!Upkeep::default().after(&Outcome::Late).1.repaint);
        assert_eq!(Upkeep::default().after(&Outcome::Dropped), (Upkeep::default(), Due::default()));
    }
}
