//! A search: what a host asks for, and the candidate starts it tries, in
//! either direction.
//!
//! GNU: `re_match_2` and `re_search_2` in regex-emacs.c.

mod backward;
pub(crate) mod starts;

use super::pattern::{CompiledPattern, MatchRegisters, register_position};
use super::required;
use super::run::{Matcher, Stop};
use super::facts::{Facts, Quit, Subject};
use std::cell::Cell;

/// Where a match lies in its window. Its groups stay with the search that
/// found it until it looks again ([`Search::groups`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Found {
    pub start: usize,
    pub end: usize,
}

/// A match, none, or why there is no telling.
pub type Answer = Result<Option<Found>, Stop>;

/// The text a search looks at, or a piece of it.
#[derive(Clone, Copy)]
pub struct Window<'a> {
    pub text: &'a [u8],
    /// Where a match must end by: never within a character.
    pub stop: usize,
    /// Whether the text goes on past `stop`: a match that could depend on
    /// it is [`Stop::More`].
    pub more: bool,
    /// Where `text` begins in the whole that is searched. Only at 0 does it
    /// begin where that does: elsewhere no start at its first character can
    /// be tried, for want of the one before.
    pub base: usize,
    /// What the caller knows of the characters, asked for by their place in
    /// the whole. None if the pattern asks nothing
    /// ([`CompiledPattern::reads_lookup`]), or for the standard table.
    pub facts: Option<&'a Facts<'a>>,
    /// The place in the whole where `\\=` matches.
    pub mark: usize,
    /// Asked once every few thousand steps, first when a search has done
    /// that many: its host looks itself after a short one.
    pub quit: Quit<'a>,
}

/// Starts a filter may pass between looks for `C-g`: at worst it compares some
/// hundred bytes at each.
pub(crate) const STARTS: usize = 1 << 18;

/// One logical search: a match at a position or the first from a start, over
/// as many windows of the text as its host needs. Its limits hold for all of
/// them together.
pub struct Search {
    /// Taken by `drop`, whose storage the next search reuses.
    matcher: Option<Box<Matcher>>,
}

thread_local! {
    static KEPT: Cell<Option<Box<Matcher>>> = const { Cell::new(None) };
}

impl Drop for Search {
    #[inline]
    fn drop(&mut self) {
        if let Some(mut matcher) = self.matcher.take() {
            matcher.renew();
            KEPT.set(Some(matcher));
        }
    }
}

impl Default for Search {
    fn default() -> Self {
        Self { matcher: Some(KEPT.take().unwrap_or_else(|| Box::new(Matcher::new()))) }
    }
}

impl Search {
    /// Start on another logical search.
    pub fn renew(&mut self) {
        self.matcher().renew();
    }

    /// The work done since it was new: instructions run, characters passed,
    /// starts tried.
    pub fn work(&mut self) -> u64 {
        self.matcher().work()
    }

    pub(crate) fn matcher(&mut self) -> &mut Matcher {
        self.matcher.as_mut().expect("only `drop` takes it")
    }

    /// The groups of the match last answered, the whole match first: where
    /// each lies in its window, or None for one that took no part.
    pub fn groups(&mut self) -> impl Iterator<Item = Option<(usize, usize)>> + '_ {
        self.matcher().groups()
    }

    /// [`Search::groups`] as a caller keeps them.
    #[must_use]
    pub fn registers(&mut self) -> MatchRegisters {
        let mut registers = MatchRegisters::default();
        for group in self.groups() {
            let (start, end) = group.map_or((-1, -1), |(start, end)| (register_position(start), register_position(end)));
            registers.start.push(start);
            registers.end.push(end);
        }
        registers
    }

    /// The match of PATTERN at AT.
    ///
    /// # Errors
    /// Why there is no answer.
    #[inline]
    pub fn match_at(&mut self, pattern: &CompiledPattern, mut window: Window<'_>, at: usize) -> Answer {
        if at > window.text.len() { return Ok(None); }
        window.clip();
        let (subject, program) = (Subject { pattern, window: &window }, &pattern.program);
        let matcher = self.matcher();
        matcher.look_if_due(&subject)?;
        matcher.enter(program, at, subject.stop.saturating_sub(at));
        let found = matcher.candidate(&subject, at, at);
        matcher.leave();
        found
    }

    /// The first match of PATTERN that starts from START to LAST, backward
    /// if LAST is before it. With more
    /// text to come a forward search tries no start at its end.
    ///
    /// # Errors
    /// Why there is no answer.
    #[inline(never)]
    pub fn find(&mut self, pattern: &CompiledPattern, mut window: Window<'_>, start: usize, last: usize) -> Answer {
        if start > window.text.len() { return Ok(None); }
        let forward = last >= start;
        window.clip();
        let (subject, program) = (Subject { pattern, window: &window }, &pattern.program);
        let mut last = last.min(window.text.len());
        if forward && window.more {
            if start >= subject.stop { return Err(Stop::More(start)); }
            last = last.min(subject.stop - 1);
        }
        let lowest = start.min(last);
        let matcher = self.matcher();
        let reach = subject.stop.saturating_sub(lowest);
        matcher.look_if_due(&subject)?;
        // A filter may pass over window after window and find nothing.
        if matcher.ends_stretch(reach, STARTS) { subject.poll()?; }
        matcher.enter(program, start, reach);
        let hopeless = !window.more && !matcher.filters_off() && pattern.required.may_reject()
            && required::rejects(pattern, subject.text, lowest, subject.stop);
        let mut scan = Scan { subject, matcher, last, end: last };
        let found = if hopeless { None } else { scan.run(start, last, forward) };
        if found.is_none() { matcher.pass_over(last); }
        matcher.leave();
        found.unwrap_or(Ok(None))
    }
}

impl Window<'_> {
    /// A caller's limit may lie past the text.
    #[inline]
    fn clip(&mut self) {
        self.stop = self.stop.min(self.text.len());
    }
}

/// A window under search. What finds the next start may pass one that no
/// match begins at; only the matcher decides a match.
struct Scan<'p, 'm> {
    subject: Subject<'p>,
    matcher: &'m mut Matcher,
    /// Inclusive limit on candidate starts, distinct from the input bound.
    last: usize,
    /// The last of the whole search, of which `last` ends a stretch.
    end: usize,
}

/// What a search ends with before its last start.
type End = Answer;

impl Scan<'_, '_> {
    /// Every start from START to LAST, a stretch at a time.
    fn run(&mut self, mut start: usize, last: usize, forward: bool) -> Option<End> {
        loop {
            let past = if forward { start > last } else { start < last };
            if past { return None; }
            self.last = if forward { last.min(start.saturating_add(STARTS)) } else { last.max(start.saturating_sub(STARTS)) };
            let found = if forward { self.forward(start) } else { self.backward(start) };
            if self.matcher.decided {
                start = self.matcher.next_start(forward)?;
                continue;
            }
            if found.is_some() || self.last == last { return found; }
            if let Err(stop) = self.subject.poll() { return Some(Err(stop)); }
            start = if forward { self.last + 1 } else { self.last - 1 };
        }
    }

    /// Try a match at POS. `None` goes on to the next start. If others have
    /// been looked at with it, `run` goes on past them.
    #[inline]
    fn candidate(&mut self, pos: usize) -> Option<End> {
        match self.matcher.candidate(&self.subject, pos, self.end) {
            Ok(None) if !self.matcher.decided => None,
            answer => Some(answer),
        }
    }

    /// Whether POS is inside a character, where no match starts.
    #[inline]
    fn inside_char(&self, pos: usize) -> bool {
        self.subject.pattern.target_multibyte() && self.subject.text.get(pos).is_some_and(|&b| b & 0xC0 == 0x80)
    }
}
