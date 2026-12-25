//! A page's input held until its document paints: Chromium drops input
//! to a document it has not painted.
//!
//! Keys, text and the pointer wait from a navigation to its document's
//! first paint, or to a deadline armed while the page is shown; a hidden
//! page's wait until it is shown, which arms a fresh deadline. The
//! deadline is short ([`Wait::Start`]) while no document has started, and
//! long ([`Wait::Paint`]) once one has, as input it lets go before the
//! paint is lost. While anything waits, every later input and
//! navigation waits behind it, and a drain hands them to Chromium in the
//! order the session sent them, in place. Chromium itself may let a move
//! within the document overtake input it has not delivered yet.

use std::collections::VecDeque;

use romacs_browser_proto::{Go, Request};

/// What a deadline bounds the wait for.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Wait {
    /// A document, which a download or a refused load never starts; or,
    /// for a request behind the input, the paint: it is not held up.
    Start,
    /// The paint of a document that started.
    Paint,
}

/// A deadline to arm: its number, and what it waits for.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Deadline {
    pub number: u64,
    pub wait: Wait,
}

/// One page's hold.
#[derive(Debug, Default)]
pub struct Hold {
    /// A navigation was carried out, and the document it may start has
    /// not: what paints is the one it leaves.
    awaits: bool,
    /// The page's document painted, or its deadline passed.
    painted: bool,
    hidden: bool,
    queue: VecDeque<Request>,
    /// The number of the last deadline armed; an older one does nothing.
    armed: u64,
}

/// What to do with a request offered to a hold.
#[derive(Debug, PartialEq)]
pub enum Offer {
    /// Carry it out now.
    Now(Request),
    /// It waits; arm the deadline when given.
    Held(Option<Deadline>),
}

/// Whether REQUEST starts a new document: input after it waits for that
/// document's paint.
fn navigates(request: &Request) -> bool {
    matches!(request, Request::Navigate { .. } | Request::Go { go: Go::Back | Go::Forward | Go::Reload, .. })
}

/// Whether REQUEST is input to the page's document.
#[must_use]
pub fn is_input(request: &Request) -> bool { matches!(request, Request::Key { .. } | Request::Text { .. } | Request::Mouse { .. }) }

impl Hold {
    #[must_use]
    pub fn new(hidden: bool) -> Self { Self { hidden, ..Self::default() } }

    /// Whether input goes in.
    fn open(&self) -> bool { self.painted && !self.awaits }

    fn wait(&self) -> Wait {
        if !self.awaits && self.queue.iter().all(is_input) { Wait::Paint } else { Wait::Start }
    }

    fn arm(&mut self) -> Option<Deadline> {
        (!self.open() && !self.hidden && !self.queue.is_empty()).then(|| {
            self.armed += 1;
            Deadline { number: self.armed, wait: self.wait() }
        })
    }

    /// Input or a navigation the session sent. Input waits while the
    /// document has not painted; anything waits while something is
    /// queued ahead of it, except a navigation on a hidden page: no
    /// deadline is armed while hidden, so stale pre-navigation input
    /// for the unpainted hidden document is dropped and the navigation
    /// runs immediately. A navigation carried out now closes the hold
    /// for the document it starts.
    pub fn offer(&mut self, request: Request) -> Offer {
        if self.hidden && navigates(&request) && !self.queue.is_empty() {
            self.clear();
            return Offer::Now(request);
        }
        let waits = !self.queue.is_empty() || (is_input(&request) && !self.open());
        if !waits {
            if navigates(&request) { self.awaits = true; }
            return Offer::Now(request);
        }
        let waited = self.wait();
        self.queue.push_back(request);
        Offer::Held(if self.queue.len() == 1 || self.wait() != waited { self.arm() } else { None })
    }

    /// A main-frame load started: its document has painted nothing. What
    /// waits gets a deadline for its paint.
    pub fn document_started(&mut self) -> Option<Deadline> {
        self.awaits = false;
        self.painted = false;
        self.arm()
    }

    /// The page painted: whether a drain should run.
    pub fn painted(&mut self) -> bool {
        self.painted = true;
        self.open() && !self.queue.is_empty()
    }

    /// The page's last navigation ended: whether a drain should run, as
    /// the page stays at its document unless another started.
    pub fn navigated(&mut self) -> bool { std::mem::take(&mut self.awaits) && !self.queue.is_empty() }

    /// Deadline N passed: whether a drain should run. An older deadline,
    /// or one for a page hidden since, does nothing. A document that is
    /// not coming leaves the input to the paint of the one there.
    pub fn deadline(&mut self, n: u64) -> bool {
        if n != self.armed || self.hidden || self.open() { return false }
        self.painted |= !self.awaits || !self.queue.iter().all(is_input);
        self.awaits = false;
        !self.queue.is_empty()
    }

    #[must_use]
    pub fn hidden(&self) -> bool { self.hidden }

    /// The session hid or showed the page. Showing it arms a fresh
    /// deadline for what waits.
    pub fn set_hidden(&mut self, hidden: bool) -> Option<Deadline> {
        self.hidden = hidden;
        if hidden { None } else { self.arm() }
    }

    /// The next request a drain carries out, or None once the queue is
    /// empty or the document a carried navigation starts must paint first.
    pub fn pop(&mut self) -> Option<Request> {
        if !self.open() { return None }
        let request = self.queue.pop_front()?;
        if navigates(&request) { self.awaits = true; }
        Some(request)
    }

    /// After a drain: the deadline to arm for what still waits, if any.
    pub fn rearm(&mut self) -> Option<Deadline> { self.arm() }

    /// The page's renderer is gone: what waited is dropped and any
    /// in-flight deadline is invalidated.
    pub fn clear(&mut self) {
        self.queue.clear();
        self.awaits = true;
        self.painted = false;
        self.armed += 1;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key(n: u16) -> Request { Request::Key { page: 1, key: n, mods: 0, text: String::new(), commands: Vec::new() } }
    fn click() -> Request {
        Request::Mouse { page: 1, action: romacs_browser_proto::Mouse::Down { button: romacs_browser_proto::Button::Left, clicks: 1 }, x: 1, y: 1, mods: 0 }
    }
    fn navigate() -> Request { Request::Navigate { page: 1, url: "about:blank".into(), load: 2 } }

    fn starts(number: u64) -> Deadline { Deadline { number, wait: Wait::Start } }
    fn paints(number: u64) -> Deadline { Deadline { number, wait: Wait::Paint } }

    fn drain(hold: &mut Hold) -> Vec<Request> { std::iter::from_fn(|| hold.pop()).collect() }

    #[test]
    fn held_input_and_a_navigation_go_in_the_order_sent() {
        let mut hold = Hold::new(false);
        assert_eq!(hold.offer(key(1)), Offer::Held(Some(paints(1))));
        assert_eq!(hold.offer(key(2)), Offer::Held(None));
        assert_eq!(hold.offer(click()), Offer::Held(None));
        // The navigation waits no longer than for a document to start.
        assert_eq!(hold.offer(navigate()), Offer::Held(Some(starts(2))));
        assert!(!hold.deadline(1));
        assert!(hold.painted());
        // Input sent after the paint, before the drain ran, waits its turn.
        assert_eq!(hold.offer(key(3)), Offer::Held(None));
        assert_eq!(drain(&mut hold), vec![key(1), key(2), click(), navigate()]);
        // The navigation's document has not painted: the rest waits for it.
        assert_eq!(hold.rearm(), Some(starts(3)));
        assert!(!hold.painted(), "the document it leaves painted");
        assert_eq!(hold.document_started(), Some(paints(4)));
        assert!(!hold.deadline(3), "it started in time");
        assert!(hold.painted());
        assert_eq!(drain(&mut hold), vec![key(3)]);
        assert_eq!(hold.offer(key(4)), Offer::Now(key(4)));
    }

    #[test]
    fn a_navigation_with_nothing_held_goes_now_and_holds_what_follows() {
        let mut hold = Hold::new(false);
        hold.painted();
        assert_eq!(hold.offer(navigate()), Offer::Now(navigate()));
        assert_eq!(hold.offer(key(1)), Offer::Held(Some(starts(1))));
        assert!(hold.deadline(1));
        assert_eq!(drain(&mut hold), vec![key(1)]);
    }

    #[test]
    fn a_hidden_page_holds_until_shown_then_a_fresh_deadline_or_paint() {
        let mut hold = Hold::new(true);
        assert_eq!(hold.offer(key(1)), Offer::Held(None));
        assert_eq!(hold.set_hidden(false), Some(paints(1)));
        hold.set_hidden(true);
        // A deadline of a page hidden again does nothing; showing it arms another.
        assert!(!hold.deadline(1));
        assert_eq!(hold.set_hidden(false), Some(paints(2)));
        assert!(!hold.deadline(1));
        assert!(hold.deadline(2));
        assert_eq!(drain(&mut hold), vec![key(1)]);
    }

    #[test]
    fn a_crash_drops_what_waits_and_invalidates_armed_deadlines() {
        let mut hold = Hold::new(false);
        assert_eq!(hold.offer(key(1)), Offer::Held(Some(paints(1))));
        hold.clear();
        assert!(!hold.deadline(1));
        assert!(!hold.painted());
        assert_eq!(drain(&mut hold), vec![]);
    }

    #[test]
    fn a_navigation_on_a_hidden_page_drops_stale_held_input_and_goes_now() {
        let mut hold = Hold::new(true);
        assert_eq!(hold.offer(key(1)), Offer::Held(None));
        assert_eq!(hold.offer(navigate()), Offer::Now(navigate()));
        // The new document is still unpainted; new input waits until shown.
        assert_eq!(hold.offer(key(2)), Offer::Held(None));
        assert_eq!(hold.set_hidden(false), Some(starts(2)));
        hold.document_started();
        assert!(hold.painted());
        assert_eq!(drain(&mut hold), vec![key(2)]);
    }

    #[test]
    fn a_navigation_that_ends_with_no_document_lets_input_in() {
        let mut hold = Hold::new(false);
        hold.painted();
        assert_eq!(hold.offer(navigate()), Offer::Now(navigate()));
        assert_eq!(hold.offer(key(1)), Offer::Held(Some(starts(1))));
        assert!(hold.navigated());
        assert_eq!(drain(&mut hold), vec![key(1)]);
        // One that started a document leaves the input to its paint.
        assert_eq!(hold.offer(navigate()), Offer::Now(navigate()));
        assert_eq!(hold.offer(key(2)), Offer::Held(Some(starts(2))));
        hold.document_started();
        assert!(!hold.navigated());
        assert_eq!(hold.offer(navigate()), Offer::Held(Some(starts(4))));
        assert!(hold.painted());
        assert_eq!(drain(&mut hold), vec![key(2), navigate()]);
    }

    #[test]
    fn a_navigation_that_starts_nothing_leaves_input_to_the_unpainted_page() {
        let waits_for_paint = |ended: fn(&mut Hold) -> bool| {
            let mut hold = Hold::new(false);
            hold.document_started();
            assert_eq!(hold.offer(navigate()), Offer::Now(navigate()));
            assert_eq!(hold.offer(key(1)), Offer::Held(Some(starts(1))));
            assert!(ended(&mut hold));
            assert_eq!((drain(&mut hold), hold.rearm()), (vec![], Some(paints(2))));
            assert!(hold.painted());
            assert_eq!(drain(&mut hold), vec![key(1)]);
        };
        waits_for_paint(Hold::navigated);
        waits_for_paint(|hold| hold.deadline(1));
    }
}
