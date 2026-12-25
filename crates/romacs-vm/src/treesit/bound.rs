//! The end a parse is given when its grammar gives it none.
//!
//! A grammar's error recovery can stand at one byte for ever: it inserts a
//! missing token, the scanner answers with an empty one, and the parser is
//! back where it was, its stack a little higher. The work of such a parse
//! is counted, not its time, so a text ends the same way on every machine:
//! in the runtime's progress checks, one each hundred of its operations,
//! and in the text its scanner reads over, as one token can look as far as
//! the end.
//!
//! A parser that has read all it needs balances its tree, which moves it no
//! further either, for as long as the tree is large. Balancing reads
//! nothing, and a parser that goes on parsing reads its text again, so one
//! that stands still is stopped once and resumed, and what it does then
//! tells which it is.
//!
//! The limits are for the parser's own loop. A grammar's external scanner
//! that never returns is out of their reach.

use std::cell::Cell;

/// The checks a parse may stand at one byte. The most an honest text took
/// was 50, over 88,000 parses of files in sixteen languages as they are and
/// as they are typed into.
const STANDING: u32 = 500;
/// The same for the rows a frame waits for, on the evaluator.
const STANDING_IN_VIEW: u32 = 50;
/// The bytes a parse may read over at one byte: these, and its text this
/// many times. The most an honest text took was its text once and a half.
const READ_STANDING: usize = 16 << 20;
const READ_TEXTS: usize = 8;
/// The most memory a parse may take: the largest honest file measured,
/// of 2.3 MB, took 50 MB.
const HELD: isize = 1 << 30;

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

/// What a parse does after a check.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Verdict {
    Go,
    /// Stop, and resume to tell balancing from standing still.
    Probe,
    Refuse,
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
}
impl Bound {
    pub(crate) fn of(bytes: usize) -> Self {
        Self {
            standing: STANDING,
            total: STANDING.saturating_add(u32::try_from(bytes).unwrap_or(u32::MAX)),
            read: READ_STANDING.saturating_add(bytes.saturating_mul(READ_TEXTS)),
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
    times: Cell<u32>,
    /// The bytes it went through: a read that goes on where the last ended
    /// says that one was read to its end.
    over: Cell<usize>,
    last: Cell<(usize, usize)>,
    /// `over` when the parser last came further.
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
        self.times.set(self.times.get().saturating_add(1));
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
    /// The reads of the text when the parse was resumed.
    resumed: Option<u32>,
    too_large: bool,
}
impl Progress {
    pub(super) fn new(bound: Bound, held: isize) -> Self {
        Self { bound, checks: 0, furthest: 0, since: 0, held, resumed: None, too_large: false }
    }
    pub(super) fn checks(&self) -> u32 {
        self.checks
    }
    pub(super) fn refused(&self) -> Refused {
        Refused { byte: self.furthest, too_large: self.too_large }
    }
    /// The parser stands at byte AT with READS of its text so far, the
    /// runtime holding HELD bytes.
    pub(super) fn check(&mut self, at: u32, reads: &Reads, held: isize) -> Verdict {
        self.checks = self.checks.saturating_add(1);
        let times = reads.times.get();
        self.too_large = held - self.held > HELD;
        if self.too_large || !reads.within(self.bound) || self.checks > self.bound.total
            || self.resumed.is_some_and(|before| times > before) {
            return Verdict::Refuse;
        }
        if at > self.furthest {
            (self.furthest, self.since) = (at, self.checks);
            reads.since.set(reads.over.get());
        }
        if self.resumed.is_none() && self.checks - self.since >= self.bound.standing {
            self.resumed = Some(times);
            return Verdict::Probe;
        }
        Verdict::Go
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A tree so dense that balancing it takes longer than a parse may
    /// stand still is no endless parse, and no parse may hold any amount.
    #[test]
    fn a_parse_that_reads_nothing_more_is_left_to_balance() {
        let (bound, reads) = (Bound::of(100_000), Reads::default());
        let mut progress = Progress::new(bound, 0);
        assert!(reads.begin(0, bound));
        assert!((0..STANDING).all(|_| progress.check(9, &reads, 0) == Verdict::Go));
        assert_eq!(progress.check(9, &reads, 0), Verdict::Probe);
        assert!((0..STANDING * 9).all(|_| progress.check(9, &reads, HELD) == Verdict::Go));
        assert_eq!(progress.check(9, &reads, HELD + 1), Verdict::Refuse, "too much memory");
        assert_eq!(progress.refused(), Refused { byte: 9, too_large: true });
        assert!(reads.begin(0, bound));
        assert_eq!(progress.check(9, &reads, 0), Verdict::Refuse, "it was parsing");
        assert_eq!(progress.refused(), Refused { byte: 9, too_large: false });
    }
}
