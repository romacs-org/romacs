//! The end a parse is given when its grammar gives it none.
//!
//! A grammar's error recovery can stand at one byte for ever: it inserts a
//! missing token, the scanner answers with an empty one, and the parser is
//! back where it was, its stack a little higher. The work of such a parse
//! is counted, not its time: in the runtime's progress checks, one each
//! hundred of its operations, which are the same for a text on every
//! machine, and in the text its scanner reads over, as one token can look
//! as far as the end. That and the memory it takes depend a little on how
//! the text is stored and on the allocator.
//!
//! A parser that has read all it needs balances its tree, which moves it no
//! further either, for as long as the tree is large. The runtime says when
//! it does (`ParseState::balancing`), and only the other limits hold then.
//!
//! The limits are for the parser's own loop. A grammar's external scanner
//! that never returns is out of their reach.

use std::cell::Cell;

/// The checks a parse may stand at one byte: these, and one for each
/// `STANDING_TEXT` bytes of text. The most an honest text took was 75, over
/// 157,000 parses of files in sixteen languages as they are, cut and typed
/// into. A chain nested to the right, as `else if` is, takes 29 for each
/// thousand of its links at its end, a link being ten bytes at least.
const STANDING: u32 = 500;
const STANDING_TEXT: usize = 100;
/// The checks for the rows a frame waits for, on the evaluator.
const STANDING_IN_VIEW: u32 = 150;
/// The bytes a parse may read over at one byte: these, and its text this
/// many times. The most an honest text took was its text once and a half.
const READ_STANDING: usize = 16 << 20;
const READ_TEXTS: usize = 8;
/// The most memory a parse may take: this, and `HELD_TEXT` bytes for each
/// byte of text. The most the texts measured took for each byte was 148 in
/// JSON of single digits, 60 in JSON of numbers of four, 36 in tables of C
/// or JSON records, 34 in Rust, 21 in C.
const HELD: usize = 1 << 30;
const HELD_TEXT: usize = 64;

/// A parse given up for good: its text has no tree until it changes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Refused {
    /// The furthest byte the parser reached, from the start of what it sees.
    pub byte: u32,
    /// Its tree would take too much memory: the text is too large for its
    /// grammar, not one that stands still.
    pub too_large: bool,
}

/// Why a parse gave no tree.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Halt {
    /// Its caller stopped it.
    Stopped,
    Refused(Refused),
}

/// How far a parse may go.
#[derive(Clone, Copy)]
pub(crate) struct Bound {
    standing: u32,
    /// All of its checks, balancing included: one for each byte of text. The
    /// most an honest text took was one for each four.
    total: u32,
    /// The bytes it may read over while it stands at one.
    read: usize,
    /// The bytes the runtime may take for it.
    held: isize,
}
impl Bound {
    pub(crate) fn of(bytes: usize) -> Self {
        let count = |n: usize| u32::try_from(n).unwrap_or(u32::MAX);
        Self {
            standing: STANDING.saturating_add(count(bytes / STANDING_TEXT)),
            total: STANDING.saturating_add(count(bytes)),
            read: READ_STANDING.saturating_add(bytes.saturating_mul(READ_TEXTS)),
            held: isize::try_from(HELD.saturating_add(bytes.saturating_mul(HELD_TEXT))).unwrap_or(isize::MAX),
        }
    }
    /// The bound of BYTES of text a frame waits for.
    pub(crate) fn in_view(bytes: usize) -> Self {
        Self { standing: STANDING_IN_VIEW, ..Self::of(bytes) }
    }
}

/// What a parse reads of its text.
#[derive(Default)]
pub(super) struct Reads {
    /// The bytes it went through: a read that goes on where the last ended
    /// says that one was read to its end.
    // CELL(Plain)
    over: Cell<usize>,
    // CELL(Plain)
    last: Cell<(usize, usize)>,
    /// `over` when the parser last came further.
    // CELL(Plain)
    since: Cell<usize>,
}
impl Reads {
    /// Whether a read at AT is within LIMIT bytes since the parser last
    /// came further.
    pub(super) fn begin(&self, at: usize, bound: Bound) -> bool {
        let (start, end) = self.last.get();
        if at == end {
            self.over.set(self.over.get().saturating_add(end - start));
        }
        self.within(bound)
    }
    /// The read at AT gave LEN bytes.
    pub(super) fn gave(&self, at: usize, len: usize) {
        self.last.set((at, at.saturating_add(len)));
    }
    fn within(&self, bound: Bound) -> bool {
        self.over.get() - self.since.get() <= bound.read
    }
}

/// One parse against its bound.
pub(super) struct Progress {
    bound: Bound,
    checks: u32,
    furthest: u32,
    /// The check that found the parser at `furthest` first.
    since: u32,
    /// The runtime's memory as the parse began.
    held: isize,
    too_large: bool,
}
impl Progress {
    pub(super) fn new(bound: Bound, held: isize) -> Self {
        Self { bound, checks: 0, furthest: 0, since: 0, held, too_large: false }
    }
    pub(super) fn checks(&self) -> u32 {
        self.checks
    }
    pub(super) fn refused(&self) -> Refused {
        Refused { byte: self.furthest, too_large: self.too_large }
    }
    /// Whether the parse may go on, its parser at byte AT with READS of its
    /// text so far, or BALANCING its tree, and the runtime holding HELD
    /// bytes.
    pub(super) fn check(&mut self, at: u32, balancing: bool, reads: &Reads, held: isize) -> bool {
        self.checks = self.checks.saturating_add(1);
        if at > self.furthest || balancing {
            (self.furthest, self.since) = (at.max(self.furthest), self.checks);
            reads.since.set(reads.over.get());
        }
        self.too_large = held - self.held > self.bound.held;
        !self.too_large && reads.within(self.bound) && self.checks <= self.bound.total
            && self.checks - self.since < self.bound.standing
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A tree so dense that balancing it takes longer than a parse may
    /// stand still is no endless parse, and no parse may hold any amount:
    /// its own, whatever its thread's count stood at, which only grows where
    /// the trees it makes are freed on another.
    #[test]
    fn a_parse_that_balances_may_stand_still() {
        let (bound, reads) = (Bound::of(100_000), Reads::default());
        let before = bound.held * 3;
        let mut progress = Progress::new(bound, before);
        assert!((0..bound.standing * 9).all(|_| progress.check(9, true, &reads, before + bound.held)));
        assert!(!progress.check(9, true, &reads, before + bound.held + 1), "too much memory");
        assert_eq!(progress.refused(), Refused { byte: 9, too_large: true });
        let mut progress = Progress::new(bound, 0);
        assert!((0..bound.standing).all(|_| progress.check(9, false, &reads, 0)));
        assert!(!progress.check(9, false, &reads, 0), "it stands still");
        assert_eq!(progress.refused(), Refused { byte: 9, too_large: false });
    }
}
