//! A lookup whose test only Lisp can run, one question at a time. Between
//! two of them Lisp may do anything, to this table too, so each step takes
//! what it knows as plain values and checks them against the table as it now
//! is. No step runs Lisp, and a made-up answer can only start it again.
use super::HashTable;
use crate::Value;

/// Where a probe stopped to ask. Lisp keeps it as two fixnums, `place` and
/// the changes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Cursor {
    slot: u32,
    /// How often this lookup has started again.
    restarts: u32,
    /// The table's changes when the question was put.
    pub(super) changes: u64,
}
const SLOT_BITS: u32 = 32;
/// The restarts a lookup gets before it gives up on a test that changes the
/// table at every question.
const RESTARTS: u32 = (1 << 6) - 1;

impl Cursor {
    pub(super) fn place(self) -> u64 {
        u64::from(self.slot) | u64::from(self.restarts) << SLOT_BITS
    }
    /// The cursor of any two words: one Lisp made up is a place like another.
    pub(super) fn new(place: u64, changes: u64) -> Self {
        let restarts = crate::repr::low_word(place >> SLOT_BITS) & RESTARTS;
        Self { slot: crate::repr::low_word(place), restarts, changes }
    }
}

/// The table's key ASKED at CURSOR, and whether the test took it for the
/// key looked up.
#[derive(Clone, Copy)]
pub(super) struct Answer {
    pub(super) cursor: Cursor,
    pub(super) asked: Value,
    pub(super) same: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Probe {
    Found(usize),
    Missing,
    /// Whether the key in this slot is the one looked up.
    Ask(usize, Cursor),
    /// The test changed the table at every start.
    Unsettled,
}

impl HashTable {
    fn changes(&self) -> u64 {
        self.user.as_ref().map_or(0, |user| user.changes)
    }
    /// The next step of a lookup of KEY, whose hash is HASH, given the ANSWER
    /// to its last question. A yes stands while the slot holds the key that
    /// was asked about, whatever else changed. A no says nothing of the
    /// entries added since, which come first in the chain, so after any
    /// change the lookup starts again.
    pub(super) fn probe(&self, key: Value, hash: u64, answer: Option<Answer>) -> Probe {
        let head = self.buckets[self.bucket(hash)];
        let Some(Answer { cursor, asked, same }) = answer else { return self.probe_from(head, key, hash, 0) };
        let slot = cursor.slot as usize;
        // With this key and hash the slot is in this very chain.
        let holds = self.entry(slot).is_some_and(|(stored, _)| stored == asked) && self.hashes[slot] == hash;
        if holds && same { return Probe::Found(slot); }
        if holds && cursor.changes == self.changes() {
            return self.probe_from(self.next[slot], key, hash, cursor.restarts);
        }
        if cursor.restarts == RESTARTS { return Probe::Unsettled; }
        self.probe_from(head, key, hash, cursor.restarts + 1)
    }
    fn probe_from(&self, at: u32, key: Value, hash: u64, restarts: u32) -> Probe {
        for slot in self.links(at) {
            if self.keys[slot] == key { return Probe::Found(slot); }
            if self.hashes[slot] == hash {
                return Probe::Ask(slot, Cursor { slot: Self::slot(slot), changes: self.changes(), restarts });
            }
        }
        Probe::Missing
    }
}
