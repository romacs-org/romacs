//! Helpers shared by this crate's tests.

use crate::engine::pattern::{CompiledPattern, MatchRegisters};
use crate::engine::run::{Recording, Stop};
use crate::engine::search::{Search, Window};
use crate::engine::syntax::SyntaxLookup;
use std::cell::Cell;

/// A search's answer with its registers: where the match starts, or ends when
/// it was asked for at a position.
pub(crate) type Answer = Result<Option<(usize, MatchRegisters)>, Stop>;

/// How the searches of a test run, and what they have done.
#[derive(Clone, Copy)]
pub(crate) struct Lab {
    pub(crate) recording: Recording,
    /// With every filter off, each start runs the whole program.
    pub(crate) every_start: bool,
    pub(crate) quit: fn() -> bool,
    pub(crate) tried: u64,
    pub(crate) work: u64,
    pub(crate) peak: usize,
}

const PLAIN: Lab = Lab { recording: Recording::WHEN_BUSY, every_start: false, quit: || false, tried: 0, work: 0, peak: 0 };

thread_local! {
    static LAB: Cell<Lab> = const { Cell::new(PLAIN) };
}

/// What RUN returns, its searches made as SET says, and what they did.
pub(crate) fn lab<R>(set: impl FnOnce(&mut Lab), run: impl FnOnce() -> R) -> (R, Lab) {
    let before = LAB.get();
    let mut lab = Lab { tried: 0, work: 0, peak: 0, ..before };
    set(&mut lab);
    LAB.set(lab);
    let result = run();
    (result, LAB.replace(before))
}

pub(crate) fn every_start<R>(run: impl FnOnce() -> R) -> R {
    lab(|lab| lab.every_start = true, run).0
}

/// RUN with its searches recording failures as HOW says.
pub(crate) fn recording<R>(how: Recording, run: impl FnOnce() -> R) -> R {
    lab(|lab| lab.recording = how, run).0
}

/// What RUN returns, and how many starts it tried.
pub(crate) fn attempts<R>(run: impl FnOnce() -> R) -> (R, u64) {
    let (result, lab) = lab(|_| (), run);
    (result, lab.tried)
}

fn search(run: impl FnOnce(&mut Search) -> Answer) -> Answer {
    let mut lab = LAB.get();
    let mut search = Search::default();
    let matcher = search.matcher();
    matcher.record_as(lab.recording);
    (matcher.every_start, matcher.tried, matcher.peak) = (lab.every_start, 0, 0);
    let answer = run(&mut search);
    let matcher = search.matcher();
    lab.tried += matcher.tried;
    lab.work += matcher.work();
    lab.peak = lab.peak.max(matcher.peak);
    LAB.set(lab);
    answer
}

/// The first match that starts within RANGE bytes of START, back from it
/// when RANGE is negative, and ends by STOP.
pub(crate) fn find_within(
    pattern: &CompiledPattern, text: &[u8], start: usize, range: isize, (stop, more): (usize, bool), syntax: &dyn SyntaxLookup, point: usize,
) -> Answer {
    let last = if range < 0 { start.saturating_sub(range.unsigned_abs()) } else { start.saturating_add(range.unsigned_abs()) };
    let quit = LAB.get().quit;
    search(|search| search.find(pattern, Window { text, stop, more, syntax, point, quit: &quit }, start, last).map(|found| found.map(|found| (found.start, search.registers(found)))))
}

/// [`find_within`], the match ending within the range forward, by START
/// backward. With MORE, the text goes on past the range, or its end backward.
pub(crate) fn find(
    pattern: &CompiledPattern, text: &[u8], start: usize, range: isize, syntax: &dyn SyntaxLookup, point: usize, more: bool,
) -> Answer {
    let stop = if range >= 0 { start.saturating_add(range.unsigned_abs()) } else if more { text.len() } else { start };
    find_within(pattern, text, start, range, (stop, more), syntax, point)
}

pub(crate) fn match_at(
    pattern: &CompiledPattern, text: &[u8], at: usize, stop: usize, syntax: &dyn SyntaxLookup, point: usize, more: bool,
) -> Answer {
    let quit = LAB.get().quit;
    search(|search| search.match_at(pattern, Window { text, stop, more, syntax, point, quit: &quit }, at).map(|found| found.map(|found| (found.end, search.registers(found)))))
}

fn given(answer: Answer) -> Option<(usize, MatchRegisters)> {
    answer.expect("an answer")
}

/// [`find`]'s answer, which there must be.
pub(crate) fn re_search(pattern: &CompiledPattern, text: &[u8], start: usize, range: isize, syntax: &dyn SyntaxLookup, point: usize) -> Option<(usize, MatchRegisters)> {
    given(find(pattern, text, start, range, syntax, point, false))
}

/// [`match_at`]'s answer, which there must be.
pub(crate) fn re_match(pattern: &CompiledPattern, text: &[u8], at: usize, stop: usize, syntax: &dyn SyntaxLookup, point: usize) -> Option<(usize, MatchRegisters)> {
    given(match_at(pattern, text, at, stop, syntax, point, false))
}

/// Why ANSWER is that a search gave up.
pub(crate) fn gave_up(answer: &Answer) -> Option<&'static str> {
    if let Err(Stop::GaveUp(why)) = answer { Some(why) } else { None }
}

/// Repeat the same xorshift64 stream on 32- and 64-bit hosts. Reducing
/// before narrowing keeps the generated patterns and texts identical.
pub(crate) struct Rng(pub(crate) u64);

impl Rng {
    pub(crate) fn below(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        usize::try_from(self.0 % n as u64).expect("a remainder is smaller than the usize bound")
    }
}
