//! Where positions go when ranges of the text are deleted, one or many at
//! once: a position inside a range, or at its end, goes to its start, and
//! those after it move back. The anchors and the overlays' trees read the
//! same cuts, by binary search.

use crate::anchors::narrow;
use std::ops::Range;

/// One deleted range, in positions before any deletion.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Cut {
    pub(crate) start: u32,
    pub(crate) end: u32,
    /// Where its start is once every range is gone.
    pub(crate) to: u32,
}

impl Cut {
    /// A..B deleted alone.
    pub(crate) fn one(a: usize, b: usize) -> Self {
        Self { start: narrow(a), end: narrow(b), to: narrow(a) }
    }

    /// RANGES, ascending, disjoint and not empty, deleted together.
    pub(crate) fn many(ranges: &[Range<usize>]) -> Vec<Self> {
        let mut gone = 0;
        let cut = |range: &Range<usize>| {
            let to = narrow(range.start - gone);
            gone += range.len();
            Self { to, ..Self::one(range.start, range.end) }
        };
        ranges.iter().map(cut).collect()
    }
}

/// Where POS goes when CUTS are deleted.
pub(crate) fn moved(cuts: &[Cut], pos: u32) -> u32 {
    match cuts[..cuts.partition_point(|cut| cut.start < pos)].last() {
        Some(cut) => cut.to + pos.saturating_sub(cut.end),
        None => pos,
    }
}

/// Whether every position from A to B moves by the same distance: no cut
/// reaches in between them.
pub(crate) fn alike(cuts: &[Cut], a: u32, b: u32) -> bool {
    cuts.get(cuts.partition_point(|cut| cut.end <= a)).is_none_or(|cut| cut.start >= b)
}
