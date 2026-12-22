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

/// How long what a page is owed waits to paint again, in milliseconds: a
/// few frames of a display that is behind, and short to the eye once it
/// catches up. Each repaint with no paint acked since doubles it, thrice
/// at most, so a display slow for long is not asked ten times a second.
const REPAINT_MS: i64 = 100;
const DOUBLINGS: u8 = 3;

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

/// What CEF paints of a page, each apart from the other. A software
/// picture holds both, and is the view's.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Element {
    View,
    Popup,
}

/// The elements whose last paint was skipped or late, the longest owed
/// first: each repaint is of one, so a display that takes one paint at a
/// time gets each in its turn.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct Owed([Option<Element>; 2]);

impl Owed {
    fn first(self) -> Option<Element> { self.0[0] }

    fn without(self, element: Element) -> Self {
        let [first, second] = self.0;
        if first == Some(element) { Self([second, None]) } else { Self([first, second.filter(|second| *second != element)]) }
    }

    /// ELEMENT owed last.
    fn with(self, element: Element) -> Self {
        match self.without(element).0 {
            [None, _] => Self([Some(element), None]),
            [first, _] => Self([first, Some(element)]),
        }
    }
}

/// What a page's paints keep between them. A page starts unwatched.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Upkeep {
    /// A surface shows the paints.
    pub watched: bool,
    /// How its display keeps up, kept while no surface shows it.
    pace: Pace,
    owed: Owed,
    /// A repaint is posted and has not run.
    repaint_posted: bool,
    /// The repaints that ran since a paint was last acked.
    repaints: u8,
}

/// What a paint's end asks of CEF.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Due {
    /// The page's pace changed: set its [`Upkeep::rate`].
    pub paced: bool,
    /// Post the page's repaint, this many milliseconds from now.
    pub repaint: Option<i64>,
}

impl Upkeep {
    /// The most paints a second CEF is to make of the page; `None` leaves
    /// CEF's own rate, in a helper not FRAMED.
    #[must_use]
    pub fn rate(self, framed: bool) -> Option<i32> {
        framed.then_some(if self.watched { self.pace.rate() } else { UNWATCHED })
    }

    /// The upkeep after a paint of ELEMENT that ended as OUTCOME, and what
    /// is due. One skipped may be the last the page makes; so may a late
    /// one, whose buffer CEF had back while the display still read it.
    #[must_use]
    pub fn after(self, element: Element, outcome: &Outcome) -> (Self, Due) {
        let pace = self.pace.step(outcome);
        let owed = match outcome {
            Outcome::Late | Outcome::Skipped => self.owed.with(element),
            Outcome::Acked | Outcome::Dropped | Outcome::Closed(_) => self.owed.without(element),
        };
        let repaints = if *outcome == Outcome::Acked { 0 } else { self.repaints };
        let post = !self.repaint_posted && owed.first().is_some();
        let due = Due { paced: pace.rate() != self.pace.rate(), repaint: post.then(|| REPAINT_MS << repaints.min(DOUBLINGS)) };
        (Self { pace, owed, repaints, repaint_posted: self.repaint_posted || post, ..self }, due)
    }

    /// The upkeep once the posted repaint runs, and the element to paint
    /// again; a popup is owed nothing unless `popup_shows`. That paint's end
    /// posts the next repaint, if any is owed still.
    #[must_use]
    pub fn repainting(self, popup_shows: bool) -> (Self, Option<Element>) {
        let owed = if popup_shows { self.owed } else { self.owed.without(Element::Popup) };
        let element = owed.first();
        let owed = element.map_or(owed, |element| owed.without(element));
        (Self { owed, repaint_posted: false, repaints: self.repaints.saturating_add(1), ..self }, element)
    }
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
        let (slow, due) = page.after(Element::View, &Outcome::Late);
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

    /// PAGE after a paint of its view that ended as OUTCOME, and when its
    /// repaint is due.
    fn view(page: Upkeep, outcome: &Outcome) -> (Upkeep, Option<i64>) {
        let (page, due) = page.after(Element::View, outcome);
        (page, due.repaint)
    }

    #[test]
    fn a_skipped_or_late_paint_is_repainted_once() {
        for behind in [Outcome::Skipped, Outcome::Late] {
            let (first, due) = view(Upkeep::default(), &behind);
            assert_eq!(due, Some(100), "{behind:?}");
            let (second, due) = view(first, &behind);
            assert_eq!(due, None, "one is posted");
            let (page, element) = second.repainting(false);
            assert_eq!(element, Some(Element::View));
            let (page, due) = view(page, &Outcome::Acked);
            assert_eq!((due, page.repainting(false).1), (None, None), "the display has it");
        }
    }

    #[test]
    fn a_later_paint_that_is_acked_leaves_nothing_to_repaint() {
        let (page, _) = view(Upkeep::default(), &Outcome::Skipped);
        let (page, _) = view(page, &Outcome::Acked);
        assert_eq!(page.repainting(false).1, None);
    }

    #[test]
    fn repaints_of_a_page_whose_display_stays_behind_come_less_often() {
        let dues = (0..6).scan(Upkeep::default(), |page, _| {
            let (after, due) = view(*page, &Outcome::Skipped);
            *page = after.repainting(false).0;
            due
        });
        assert_eq!(dues.collect::<Vec<_>>(), [100, 200, 400, 800, 800, 800]);
    }

    /// A display that never acks in time takes the first paint of each
    /// round and none behind it: the view and the popup go by turns.
    #[test]
    fn a_popup_is_repainted_in_its_turn_though_every_paint_is_late() {
        let (page, _) = Upkeep::default().after(Element::View, &Outcome::Late);
        let (page, _) = page.after(Element::Popup, &Outcome::Skipped);
        let went = (0..4).scan(page, |page, _| {
            let (before, element) = page.repainting(true);
            let (after, due) = before.after(element?, &Outcome::Late);
            assert!(due.repaint.is_some());
            *page = after;
            element
        });
        assert_eq!(went.collect::<Vec<_>>(), [Element::View, Element::Popup, Element::View, Element::Popup]);
        assert_eq!(page.repainting(false).0.repainting(false).1, None, "a popup that closed is owed nothing");
    }

    #[test]
    fn what_is_owed_behind_an_acked_repaint_is_posted_too() {
        let (page, _) = Upkeep::default().after(Element::View, &Outcome::Late);
        let (page, _) = page.after(Element::Popup, &Outcome::Skipped);
        let (page, due) = view(page.repainting(true).0, &Outcome::Acked);
        assert_eq!((due, page.repainting(true).1), (Some(100), Some(Element::Popup)));
    }

    #[test]
    fn a_dropped_paint_is_owed_nothing() {
        assert_eq!(Upkeep::default().after(Element::View, &Outcome::Dropped), (Upkeep::default(), Due::default()));
        let (page, _) = view(Upkeep::default(), &Outcome::Late);
        assert_eq!(view(page.repainting(false).0, &Outcome::Dropped).1, None);
    }
}
