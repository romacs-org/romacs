//! The record of failures: which (program state, text position) pairs
//! cannot lead to a match.
//!
//! A fixed-size, direct-mapped cache of blocks. A block covers 64 positions
//! with one word per state. Dropping a block costs time only, since a state
//! with no record is tried again. Any stretch of text no longer than the
//! cache keeps every block, so nothing is dropped until a search looks at
//! more text than that at once.

const BLOCK: usize = 64;

pub(super) struct Memo {
    /// Per block: its number plus one, then a word per state.
    words: Vec<u64>,
    width: usize,
    mask: usize,
    /// Words cleared since last asked.
    pub(super) cleared: usize,
}

impl Memo {
    /// A record for STATES over at most SPAN bytes of text in LIMIT bytes, or
    /// in one block, which a program's own limit on states keeps to 128 KB.
    /// The kernel supplies zeroed pages as they are touched.
    pub(super) fn new(states: usize, span: usize, limit: usize) -> Self {
        let width = states + 1;
        let most = (limit / (width * size_of::<u64>())).max(1);
        let wanted = (span / BLOCK + 2).next_power_of_two();
        let blocks = if wanted <= most { wanted } else { (most / 2 + 1).next_power_of_two() };
        let words = vec![0; blocks * width];
        Self { cleared: words.len(), words, width, mask: blocks - 1 }
    }

    /// The work of clearing blocks since last asked.
    #[cold]
    pub(super) fn take_cleared(&mut self) -> i64 {
        (std::mem::take(&mut self.cleared) / 16).cast_signed() as i64
    }

    #[cfg(test)]
    pub(super) fn bytes(&self) -> usize {
        self.words.len() * size_of::<u64>()
    }

    #[inline]
    fn block(&mut self, d: usize) -> usize {
        let number = d / BLOCK;
        let at = (number & self.mask) * self.width;
        if self.words[at] != number as u64 + 1 {
            super::gap::step(self.width / 16);
            self.words[at..at + self.width].fill(0);
            self.cleared += self.width;
            self.words[at] = number as u64 + 1;
        }
        at
    }

    #[inline]
    pub(super) fn failed(&mut self, state: usize, d: usize) -> bool {
        let at = self.block(d);
        self.words[at + 1 + state] >> (d % BLOCK) & 1 != 0
    }

    #[inline]
    pub(super) fn record(&mut self, state: usize, d: usize) {
        let at = self.block(d);
        self.words[at + 1 + state] |= 1 << (d % BLOCK);
    }
}
