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
            Outcome::Dropped | Outcome::TooLarge { .. } | Outcome::Closed(_) => self,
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

    fn has(self, element: Element) -> bool { self.0.contains(&Some(element)) }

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
    /// A surface shows the paints ([`Upkeep::watching`]).
    watched: bool,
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
    #[must_use]
    pub fn watched(self) -> bool { self.watched }

    /// The upkeep once a surface shows the page, or none does: a new one
    /// has no paint of it yet, and one that went lacks none.
    #[must_use]
    pub fn watching(self, watched: bool) -> Self {
        let owed = if watched { Owed::default().with(Element::View).with(Element::Popup) } else { Owed::default() };
        Self { watched, owed, ..self }
    }

    /// The most paints a second CEF is to make of the page; `None` leaves
    /// CEF's own rate, in a helper not FRAMED.
    #[must_use]
    pub fn rate(self, framed: bool) -> Option<i32> {
        framed.then_some(if self.watched { self.pace.rate() } else { UNWATCHED })
    }

    /// The upkeep after a paint of ELEMENT that ended as OUTCOME, and what
    /// is due. One skipped may be the last the page makes; so may a late
    /// one, whose buffer CEF had back while the display still read it. The
    /// display draws a popup over the view it has, and acks one it has no
    /// view for: while the view is owed, an acked popup is owed after it.
    #[must_use]
    pub fn after(self, element: Element, outcome: &Outcome) -> (Self, Due) {
        let pace = self.pace.step(outcome);
        let owed = match outcome {
            // A software view includes the popup. Neither can be retried.
            Outcome::TooLarge { .. } => Owed::default(),
            Outcome::Late | Outcome::Skipped => self.owed.with(element),
            Outcome::Acked if element == Element::Popup && self.owed.has(Element::View) => self.owed.with(element),
            Outcome::Acked | Outcome::Dropped | Outcome::Closed(_) => self.owed.without(element),
        };
        let repaints = if *outcome == Outcome::Acked { 0 } else { self.repaints };
        let post = !self.repaint_posted && owed.first().is_some();
        let due = Due { paced: pace.rate() != self.pace.rate(), repaint: post.then(|| delay(repaints)) };
        (Self { pace, owed, repaints, repaint_posted: self.repaint_posted || post, ..self }, due)
    }

    /// The upkeep once the posted repaint runs, and the element to paint
    /// again with when to post the next repaint. An element is owed until a
    /// paint of it is acked, since the one asked for may never come; it
    /// waits behind the other meanwhile. A popup is owed nothing unless
    /// `popup_shows`, painted apart from the view.
    #[must_use]
    pub fn repainting(self, popup_shows: bool) -> (Self, Option<(Element, i64)>) {
        let owed = if popup_shows { self.owed } else { self.owed.without(Element::Popup) };
        let Some(element) = owed.first() else {
            return (Self { owed, repaint_posted: false, ..self }, None);
        };
        let repaints = self.repaints.saturating_add(1);
        (Self { owed: owed.with(element), repaint_posted: true, repaints, ..self }, Some((element, delay(repaints))))
    }

    /// The upkeep once the posted repaint runs for a page that is hidden,
    /// of which CEF paints nothing: it is owed the same, and the end of its
    /// first paint once shown posts the next.
    #[must_use]
    pub fn paused(self) -> Self { Self { repaint_posted: false, ..self } }
}

/// How long until the next repaint, after REPAINTS with no paint acked.
fn delay(repaints: u8) -> i64 { REPAINT_MS << repaints.min(DOUBLINGS) }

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
        let watched = |page: Upkeep| page.watching(true);
        assert_eq!([page, slow].map(|page| watched(page).rate(true)), [Some(120), Some(60)]);
        assert_eq!([slow, watched(slow)].map(|page| page.rate(false)), [None; 2], "a headless page keeps CEF's rate");
    }

    #[test]
    fn a_closed_socket_changes_no_pace() {
        let slow = Pace::default().step(&Outcome::Late);
        assert_eq!(slow.step(&Outcome::Closed("gone".into())).step(&Outcome::Dropped), slow);
    }

    /// A page a surface shows as it is, after paints that ended so.
    fn shown(paints: &[(Element, Outcome)]) -> Upkeep {
        paints.iter().fold(Upkeep { watched: true, ..Upkeep::default() }, |page, (element, outcome)| page.after(*element, outcome).0)
    }

    /// What PAGE's next COUNT repaints are of while it paints nothing.
    fn repaints(page: Upkeep, popup_shows: bool, count: usize) -> Vec<Option<Element>> {
        let next = |page: &mut Upkeep, _| {
            let (after, due) = page.repainting(popup_shows);
            *page = after;
            Some(due.map(|(element, _)| element))
        };
        (0..count).scan(page, next).collect()
    }

    use Element::{Popup, View};
    use Outcome::{Acked, Dropped, Late, Skipped};

    #[test]
    fn a_skipped_or_late_paint_posts_one_repaint_and_an_ack_ends_it() {
        for behind in [Skipped, Late] {
            let (page, due) = shown(&[]).after(View, &behind);
            assert_eq!(due.repaint, Some(100), "{behind:?}");
            let (page, due) = page.after(View, &behind);
            assert_eq!(due.repaint, None, "one is posted");
            assert_eq!(repaints(page, false, 1), [Some(View)]);
            let (page, due) = page.repainting(false).0.after(View, &Acked);
            assert_eq!((due.repaint, repaints(page, false, 1)), (None, vec![None]), "the display has it");
            assert_eq!(page.repainting(false).0.after(View, &behind).1.repaint, Some(100), "a later one posts anew");
        }
    }

    #[test]
    fn a_later_paint_that_is_acked_leaves_nothing_to_repaint() {
        assert_eq!(repaints(shown(&[(View, Skipped), (View, Acked)]), false, 1), [None]);
    }

    #[test]
    fn repaints_of_a_page_whose_display_stays_behind_come_less_often() {
        let delays = (0..5).scan(shown(&[(View, Skipped)]), |page, _| {
            let (after, due) = page.repainting(false);
            *page = after.after(View, &Skipped).0;
            due.map(|(_, delay)| delay)
        });
        assert_eq!(delays.collect::<Vec<_>>(), [200, 400, 800, 800, 800]);
    }

    /// A display that never acks in time takes the first paint of each
    /// round and none behind it: the view and the popup go by turns.
    #[test]
    fn the_view_and_the_popup_are_repainted_by_turns() {
        let page = shown(&[(View, Late), (Popup, Skipped)]);
        assert_eq!(repaints(page, true, 4), [Some(View), Some(Popup), Some(View), Some(Popup)]);
    }

    /// The popup's repaint was asked for, and it closed before it painted.
    #[test]
    fn a_view_is_repainted_though_the_popup_before_it_never_painted() {
        let page = shown(&[(Popup, Late), (View, Skipped)]);
        let (page, due) = page.repainting(true);
        assert_eq!(due.map(|(element, _)| element), Some(Popup));
        assert_eq!(repaints(page, false, 2), [Some(View), Some(View)]);
    }

    /// The view of a page shown anew was skipped, so the display has none to
    /// draw the popup over, though it acks it; even while the view's repaint
    /// is under way.
    #[test]
    fn a_popup_acked_before_its_view_goes_again_after_it() {
        let (page, due) = Upkeep::default().watching(true).after(Popup, &Acked);
        assert_eq!(due.repaint, Some(100));
        let (page, due) = page.repainting(true);
        assert_eq!(due.map(|(element, _)| element), Some(View));
        let page = page.after(Popup, &Acked).0.after(View, &Acked).0;
        assert_eq!(repaints(page, true, 1), [Some(Popup)]);
        assert_eq!(repaints(page.after(Popup, &Acked).0, true, 1), [None], "it is drawn now");
    }

    #[test]
    fn a_hidden_page_is_owed_the_same_with_no_repaint_posted() {
        let page = shown(&[(Popup, Late), (View, Skipped)]).paused();
        let (page, due) = page.after(View, &Acked);
        assert_eq!((due.repaint, repaints(page, true, 1)), (Some(100), vec![Some(Popup)]));
    }

    #[test]
    fn a_page_no_surface_shows_and_a_dropped_paint_are_owed_nothing() {
        let page = shown(&[(View, Skipped)]);
        assert_eq!(repaints(page.watching(false), true, 1), [None]);
        assert_eq!(repaints(page.after(View, &Dropped).0, false, 1), [None]);
        assert_eq!(shown(&[]).after(View, &Dropped).1, Due::default());
    }
}
