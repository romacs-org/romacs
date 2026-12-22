//! Helpers shared by this crate's tests.

use crate::engine::run::{ATTEMPTS, RECORDING, Recording};
use crate::engine::search::EVERY_START;

/// RUN with every filter off: each start runs the whole program.
pub(crate) fn every_start<R>(run: impl FnOnce() -> R) -> R {
    EVERY_START.set(true);
    let result = run();
    EVERY_START.set(false);
    result
}

/// RUN with its searches recording failures as RECORDING says.
pub(crate) fn recording<R>(how: Recording, run: impl FnOnce() -> R) -> R {
    RECORDING.set(how);
    let result = run();
    RECORDING.set(Recording::WHEN_BUSY);
    result
}

/// What RUN returns, and how many starts it tried.
pub(crate) fn attempts<R>(run: impl FnOnce() -> R) -> (R, u64) {
    let before = ATTEMPTS.get();
    let result = run();
    (result, ATTEMPTS.get() - before)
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

    pub(crate) fn pick<'a>(&mut self, items: &[&'a str]) -> &'a str {
        items[self.below(items.len())]
    }
}
