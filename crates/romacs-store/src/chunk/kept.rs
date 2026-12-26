//! Answers kept beside immutable bytes, each found when first asked.
use std::sync::atomic::{AtomicU8, Ordering::Relaxed};

/// What a chunk or a subtree remembers of its text. Growth and new sums
/// start with none of it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Kept {
    /// Every character is simple left-to-right text (`text/ltr.rs`).
    pub(crate) ltr: Proof,
    /// No letter, neither one nor a form feed, and nothing that runs right to
    /// left (`text/last.rs`).
    pub(crate) no_letter: Proof,
    pub(crate) no_mark: Proof,
    pub(crate) no_rtl: Proof,
    /// Where its blank lines are, as `text/last/blank.rs` packs it.
    pub(crate) lines: Slot,
}

impl Kept {
    // Only a successful proof applies to every substring.
    pub(crate) fn part(&self) -> Self {
        Self { ltr: self.ltr.part(), no_letter: self.no_letter.part(), no_mark: self.no_mark.part(), no_rtl: self.no_rtl.part(), lines: Slot::default() }
    }
}

/// A nonzero answer about immutable bytes, zero while unknown. A missed
/// race repeats the same pure scan.
#[derive(Debug, Default)]
pub(crate) struct Slot(AtomicU8);

impl Slot {
    /// A cancelled scan supplies no answer and leaves the slot cold.
    pub(crate) fn get(&self, scan: impl FnOnce() -> Option<u8>) -> Option<u8> {
        match self.0.load(Relaxed) {
            0 => {
                let answer = scan()?;
                self.0.store(answer, Relaxed);
                Some(answer)
            }
            kept => Some(kept),
        }
    }
}

impl Clone for Slot {
    fn clone(&self) -> Self {
        Self(AtomicU8::new(self.0.load(Relaxed)))
    }
}

// Cache state is not part of the text metrics.
impl PartialEq for Slot {
    fn eq(&self, _: &Self) -> bool { true }
}
impl Eq for Slot {}

/// A kept predicate: 1 holds, 2 fails.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Proof(Slot);

impl Proof {
    fn part(&self) -> Self {
        if self.0.0.load(Relaxed) == 1 { self.clone() } else { Self::default() }
    }

    pub(crate) fn check(&self, scan: impl FnOnce() -> Option<bool>) -> Option<bool> {
        self.0.get(|| scan().map(|yes| if yes { 1 } else { 2 })).map(|kept| kept == 1)
    }
}
