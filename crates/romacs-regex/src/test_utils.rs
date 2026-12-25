//! Helpers shared by this crate's tests.

use crate::engine::facts::{Facts, Tables};
use crate::engine::gap;
use crate::engine::pattern::{CompiledPattern, MatchRegisters};
use crate::engine::run::Stop;
use crate::engine::search::{STARTS, Search, Window};
use std::cell::Cell;

/// A search's answer with its registers: where the match starts, or ends when
/// it was asked for at a position.
pub(crate) type Answer = Result<Option<(usize, MatchRegisters)>, Stop>;

/// How the searches of a test run, and what they have done.
#[derive(Clone, Copy)]
pub(crate) struct Lab {
    /// The work each attempt may do before lockstep goes on: as in use, or 0
    /// for lockstep at once, or `u64::MAX` for attempts alone.
    pub(crate) allowance: Option<u64>,
    /// The states a scan may hold: as in use, or no scan at 0.
    pub(crate) states: Option<usize>,
    /// With every filter off, each start runs the whole program.
    pub(crate) every_start: bool,
    pub(crate) quit: fn() -> bool,
    pub(crate) tried: u64,
    pub(crate) work: u64,
    pub(crate) peak: usize,
    /// The bytes the last search left for the next.
    pub(crate) kept: usize,
}

const PLAIN: Lab = Lab { allowance: None, states: None, every_start: false, quit: || false, tried: 0, work: 0, peak: 0, kept: 0 };

thread_local! {
    static LAB: Cell<Lab> = const { Cell::new(PLAIN) };
}

/// What RUN returns, its searches made as SET says, and what they did.
pub(crate) fn lab<R>(set: impl FnOnce(&mut Lab), run: impl FnOnce() -> R) -> (R, Lab) {
    let before = LAB.get();
    let mut lab = Lab { tried: 0, work: 0, peak: 0, kept: 0, ..before };
    set(&mut lab);
    LAB.set(lab);
    let result = run();
    (result, LAB.replace(before))
}

pub(crate) fn every_start<R>(run: impl FnOnce() -> R) -> R {
    lab(|lab| lab.every_start = true, run).0
}

/// Whether ONE is as good as OTHER for a search forward from START: the same,
/// or both want more text and ONE wants it from an earlier place.
///
/// `More(at)` says that no match begins before `at`, and that the caller is to
/// search on from there with more text. From an earlier place it looks again
/// at starts that fail again, and finds the same match: that costs time, no
/// more. A scan may answer so, as it knows where no path was under way, not
/// which start the living paths come from. A later place is never right: the
/// starts between would not be tried, and a match from one of them be lost.
/// Nor is one before START, where no match was asked for, or in the middle of
/// a character of TEXT. That it moves on at all, `look_ahead_test` tells.
pub(crate) fn as_good(one: &Answer, other: &Answer, start: usize, (text, multibyte): (&[u8], bool)) -> bool {
    let whole = |at: usize| !multibyte || text.get(at).is_none_or(|b| b & 0xC0 != 0x80);
    one == other || matches!((one, other), (Err(Stop::More(one)), Err(Stop::More(other))) if (start..*other).contains(one) && whole(*one))
}

/// RUN with [`Lab::allowance`] and [`Lab::states`].
pub(crate) fn by<R>((allowance, states): (Option<u64>, Option<usize>), run: impl FnOnce() -> R) -> R {
    lab(|lab| (lab.allowance, lab.states) = (allowance, states), run).0
}

/// RUN with [`Lab::allowance`] as HOW says.
pub(crate) fn allowing<R>(how: Option<u64>, run: impl FnOnce() -> R) -> R {
    lab(|lab| lab.allowance = how, run).0
}

/// What RUN returns, and how many starts it tried.
pub(crate) fn attempts<R>(run: impl FnOnce() -> R) -> (R, u64) {
    let (result, lab) = lab(|_| (), run);
    (result, lab.tried)
}

/// The answer of RUN over TEXT. Whatever the test is about, the search looks
/// for `C-g` in time, together with those before it. A filter alone may pass
/// a stretch of cheap bytes.
fn search(pattern: &CompiledPattern, text: &[u8], run: impl FnOnce(&mut Search) -> Answer) -> Answer {
    let mut lab = LAB.get();
    let mut search = Search::default();
    let matcher = search.matcher();
    (matcher.allowance, matcher.every_start) = (lab.allowance, lab.every_start);
    matcher.set_states(lab.states);
    (matcher.tried, matcher.peak) = (0, 0);
    let (answer, [all, work]) = gap::during(|| run(&mut search));
    let insts = &pattern.program.insts;
    assert!(work <= 32_768 && all <= 32_768 + text.len().min(STARTS), "{work} steps without a look, {all} with filters on {} bytes: {:?}", text.len(), &insts[..insts.len().min(24)]);
    let matcher = search.matcher();
    lab.tried += matcher.tried;
    lab.work += matcher.work();
    lab.peak = lab.peak.max(matcher.peak);
    matcher.renew();
    lab.kept = matcher.storage();
    LAB.set(lab);
    answer
}

/// The test's own quit probe, whose calls are looks.
fn heard() -> impl Fn() -> bool {
    let quit = LAB.get().quit;
    move || {
        gap::heard();
        quit()
    }
}

/// The first match in WINDOW from START to LAST, whose own probe goes unasked.
pub(crate) fn find_in(pattern: &CompiledPattern, window: Window<'_>, start: usize, last: usize) -> Answer {
    let quit = heard();
    search(pattern, window.text, |search| search.find(pattern, Window { quit: &quit, ..window }, start, last).map(|found| found.map(|found| (found.start, search.registers()))))
}

/// The match at AT in WINDOW.
pub(crate) fn match_in(pattern: &CompiledPattern, window: Window<'_>, at: usize) -> Answer {
    let quit = heard();
    search(pattern, window.text, |search| search.match_at(pattern, Window { quit: &quit, ..window }, at).map(|found| found.map(|found| (found.end, search.registers()))))
}

/// The first match that starts within RANGE bytes of START, back from it
/// when RANGE is negative, and ends by STOP.
pub(crate) fn find_within(
    pattern: &CompiledPattern, text: &[u8], start: usize, range: isize, (stop, more): (usize, bool), tables: &dyn Tables, mark: usize,
) -> Answer {
    let last = if range < 0 { start.saturating_sub(range.unsigned_abs()) } else { start.saturating_add(range.unsigned_abs()) };
    find_in(pattern, Window { text, stop, more, base: 0, facts: Some(&Facts::new(tables)), mark, quit: &|| false }, start, last)
}

/// [`find_within`], the match ending within the range forward, by START
/// backward. With MORE, the text goes on past the range, or its end backward.
pub(crate) fn find(
    pattern: &CompiledPattern, text: &[u8], start: usize, range: isize, tables: &dyn Tables, mark: usize, more: bool,
) -> Answer {
    let stop = if range >= 0 { start.saturating_add(range.unsigned_abs()) } else if more { text.len() } else { start };
    find_within(pattern, text, start, range, (stop, more), tables, mark)
}

pub(crate) fn match_at(
    pattern: &CompiledPattern, text: &[u8], at: usize, stop: usize, tables: &dyn Tables, mark: usize, more: bool,
) -> Answer {
    match_in(pattern, Window { text, stop, more, base: 0, facts: Some(&Facts::new(tables)), mark, quit: &|| false }, at)
}

fn given(answer: Answer) -> Option<(usize, MatchRegisters)> {
    answer.expect("an answer")
}

/// [`find`]'s answer, which there must be.
pub(crate) fn re_search(pattern: &CompiledPattern, text: &[u8], start: usize, range: isize, tables: &dyn Tables, mark: usize) -> Option<(usize, MatchRegisters)> {
    given(find(pattern, text, start, range, tables, mark, false))
}

/// [`match_at`]'s answer, which there must be.
pub(crate) fn re_match(pattern: &CompiledPattern, text: &[u8], at: usize, stop: usize, tables: &dyn Tables, mark: usize) -> Option<(usize, MatchRegisters)> {
    given(match_at(pattern, text, at, stop, tables, mark, false))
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
