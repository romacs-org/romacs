//! Entry points: one match at a position, and a search over candidate
//! starts in either direction.
//!
//! GNU: `re_match_2` and `re_search_2` in regex-emacs.c.

mod backward;
pub(crate) mod starts;

use super::pattern::{CompiledPattern, MatchRegisters};
use super::required;
use super::run::{Matcher, Stop};
use super::subject::Subject;
use super::syntax::SyntaxLookup;
use std::cell::Cell;

/// Result of an anchored match whose right edge may be a tentative horizon.
#[derive(Debug, PartialEq, Eq)]
pub enum HorizonMatch {
    Found(usize, MatchRegisters),
    NotFound,
    HitHorizon,
}

/// Result of searching a slice whose right edge may be a tentative horizon.
#[derive(Debug, PartialEq, Eq)]
pub enum HorizonSearch {
    Found(usize, MatchRegisters),
    NotFound,
    /// Earliest (forward) or latest (backward) candidate that touched `stop`.
    HitHorizon(usize),
}

#[cfg(test)]
thread_local! {
    /// Searches run the program from every start: what the filters are
    /// compared with.
    pub(crate) static EVERY_START: Cell<bool> = const { Cell::new(false) };
}

#[cfg(test)]
pub(crate) fn filters_off() -> bool {
    EVERY_START.get()
}

#[cfg(not(test))]
pub(crate) const fn filters_off() -> bool {
    false
}

/// Run F with this thread's matcher, whose storage the next search reuses.
/// A search inside another works on a fresh one.
fn with_matcher<R>(f: impl FnOnce(&mut Matcher) -> R) -> R {
    thread_local! {
        static KEPT: Cell<Option<Box<Matcher>>> = const { Cell::new(None) };
    }
    let mut matcher = KEPT.take().unwrap_or_default();
    let result = f(&mut matcher);
    matcher.finish();
    KEPT.set(Some(matcher));
    result
}

/// Match a compiled pattern against TEXT at POS, up to STOP. POINT is where
/// `\=` matches.
pub fn re_match(
    pattern: &CompiledPattern,
    text: &[u8],
    pos: usize,
    stop: usize,
    syntax: &dyn SyntaxLookup,
    point: usize,
) -> Option<(usize, MatchRegisters)> {
    match re_match_horizon(pattern, text, pos, stop, syntax, point, false) {
        HorizonMatch::Found(end, regs) => Some((end, regs)),
        HorizonMatch::NotFound | HorizonMatch::HitHorizon => None,
    }
}

/// [`re_match`] with an optional tentative right horizon at `stop`.
pub fn re_match_horizon(
    pattern: &CompiledPattern,
    text: &[u8],
    pos: usize,
    stop: usize,
    syntax: &dyn SyntaxLookup,
    point: usize,
    horizon: bool,
) -> HorizonMatch {
    // A caller's limit may lie past the text.
    let stop = stop.min(text.len());
    let subject = Subject { pattern, text, stop, syntax, point };
    let mut regs = MatchRegisters::default();
    with_matcher(|matcher| {
        matcher.begin(&pattern.program, stop.saturating_sub(pos));
        if pos > text.len() { return HorizonMatch::NotFound; }
        match matcher.candidate(&subject, horizon, pos, &mut regs) {
            Some(end) => HorizonMatch::Found(end, regs),
            None if matcher.stopped == Some(Stop::Horizon) => HorizonMatch::HitHorizon,
            None => HorizonMatch::NotFound,
        }
    })
}

/// Search TEXT for the first match that starts in RANGE bytes from START,
/// back from it when RANGE is negative. A forward match ends within the
/// range, a backward one by START.
///
/// Equivalent to GNU's `re_search_2` over one contiguous string.
#[expect(
    clippy::inline_always,
    reason = "a plain #[inline] wrapper stayed out of line in romacs-vm's caller and cost every search 19 instructions (callgrind, 2026-11-21)"
)]
#[inline(always)]
pub fn re_search(
    pattern: &CompiledPattern,
    text: &[u8],
    start: usize,
    range: isize,
    syntax: &dyn SyntaxLookup,
    point: usize,
) -> Option<(usize, MatchRegisters)> {
    match re_search_horizon(pattern, text, start, range, syntax, point, false) {
        HorizonSearch::Found(pos, regs) => Some((pos, regs)),
        HorizonSearch::NotFound | HorizonSearch::HitHorizon(_) => None,
    }
}

/// [`re_search`] with an explicit match bound. The range limits candidate
/// starts. A match may extend past the last start up to `stop`, which must
/// be at least `start`.
pub fn re_search_bounded(
    pattern: &CompiledPattern,
    text: &[u8],
    start: usize,
    range: isize,
    stop: usize,
    syntax: &dyn SyntaxLookup,
    point: usize,
) -> Option<(usize, MatchRegisters)> {
    let stop = stop.min(text.len());
    if start > stop { return None; }
    let last = last_start(start, range, stop);
    let subject = Subject { pattern, text, stop, syntax, point };
    match search(subject, start, last, range >= 0, false) {
        HorizonSearch::Found(pos, regs) => Some((pos, regs)),
        HorizonSearch::NotFound | HorizonSearch::HitHorizon(_) => None,
    }
}

/// [`re_search`] with an optional tentative right horizon: the end of the
/// range forward, of the text backward.
#[inline]
pub fn re_search_horizon(
    pattern: &CompiledPattern,
    text: &[u8],
    start: usize,
    range: isize,
    syntax: &dyn SyntaxLookup,
    point: usize,
    horizon: bool,
) -> HorizonSearch {
    if start > text.len() { return HorizonSearch::NotFound; }
    let forward = range >= 0;
    let last = last_start(start, range, text.len());
    let stop = match (forward, horizon) {
        (true, _) => last,
        (false, true) => text.len(),
        (false, false) => start,
    };
    let subject = Subject { pattern, text, stop, syntax, point };
    if forward && horizon {
        if start >= stop { return HorizonSearch::HitHorizon(start); }
        return search(subject, start, last - 1, true, true);
    }
    search(subject, start, last, forward, horizon)
}

/// The last start RANGE reaches from START, up to END.
#[inline]
fn last_start(start: usize, range: isize, end: usize) -> usize {
    if range < 0 { start.saturating_sub(range.unsigned_abs()) } else { start.saturating_add(range.unsigned_abs()).min(end) }
}

#[inline(never)]
fn search(subject: Subject<'_>, start: usize, last: usize, forward: bool, horizon: bool) -> HorizonSearch {
    let lowest = start.min(last);
    let pattern = subject.pattern;
    with_matcher(|matcher| {
        matcher.begin(&pattern.program, subject.stop.saturating_sub(lowest));
        if !horizon && !filters_off() && pattern.required.may_reject() && required::rejects(pattern, subject.text, lowest, subject.stop) {
            return HorizonSearch::NotFound;
        }
        let mut scan = Scan { subject, matcher, horizon, last, regs: MatchRegisters::default() };
        match if forward { scan.forward(start) } else { scan.backward(start) } {
            Some(End::Found(pos)) => HorizonSearch::Found(pos, scan.regs),
            Some(End::Horizon(pos)) => HorizonSearch::HitHorizon(pos),
            Some(End::GaveUp) | None => HorizonSearch::NotFound,
        }
    })
}

/// A search under way. What finds the next start may pass one that no
/// match begins at; only the matcher decides a match.
struct Scan<'p, 'm> {
    subject: Subject<'p>,
    matcher: &'m mut Matcher,
    horizon: bool,
    /// Inclusive limit on candidate starts, distinct from the input bound.
    last: usize,
    /// Kept across failed attempts, which leave it alone.
    regs: MatchRegisters,
}

#[derive(Clone, Copy)]
enum End {
    Found(usize),
    /// This start's match depends on text past the horizon.
    Horizon(usize),
    GaveUp,
}

impl Scan<'_, '_> {
    /// Try a match at POS. `None` goes on to the next start.
    #[inline]
    fn candidate(&mut self, pos: usize) -> Option<End> {
        if self.matcher.candidate(&self.subject, self.horizon, pos, &mut self.regs).is_some() { return Some(End::Found(pos)); }
        match self.matcher.stopped {
            None => None,
            Some(Stop::Horizon) => Some(End::Horizon(pos)),
            Some(_) => Some(End::GaveUp),
        }
    }

    /// Whether POS is inside a character, where no match starts.
    #[inline]
    fn inside_char(&self, pos: usize) -> bool {
        self.subject.pattern.target_multibyte() && self.subject.text.get(pos).is_some_and(|&b| b & 0xC0 == 0x80)
    }
}
