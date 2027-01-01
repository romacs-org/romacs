//! A lookup whose test changes the table, against a list of its entries.
use super::{HashTable, State, Weakness, probe::{Answer, Cursor, Probe}, user::UserTest};
use crate::Value;

/// Two spellings of each of three keys. The test takes both for one key; the
/// first two keys have the same hash.
const KEYS: usize = 3;
fn spelling(key: usize, second: bool) -> Value { Value::expect_fixnum(key * 2 + usize::from(second)) }
fn key_of(spelling: Value) -> usize { spelling.saved_index() / 2 }
fn hash_of(key: usize) -> u64 { if key < 2 { 9 } else { 17 } }

/// What happens to a table while its test runs.
#[derive(Clone, Copy)]
enum Meanwhile { Nothing, Put(usize, bool), Remove(usize), Clear, Sweep(usize), Rebuild, Copy, Churn(usize) }

fn meanwhiles() -> Vec<Meanwhile> {
    let keys = 0..KEYS;
    [Meanwhile::Nothing, Meanwhile::Clear, Meanwhile::Rebuild, Meanwhile::Copy].into_iter()
        .chain(keys.clone().flat_map(|key| [Meanwhile::Put(key, false), Meanwhile::Put(key, true)]))
        .chain(keys.flat_map(|key| [Meanwhile::Remove(key), Meanwhile::Sweep(key), Meanwhile::Churn(key)]))
        .collect()
}

/// A table and the entries it must hold, by key.
#[derive(Clone)]
struct Both { table: HashTable, entries: Vec<(usize, Value)> }

impl Both {
    fn new() -> Self {
        let user = UserTest::new(Value::NIL, Value::NIL);
        Self { table: HashTable::of_user(user, Weakness::None, 0), entries: Vec::new() }
    }
    fn slot(&self, key: usize) -> Option<usize> {
        self.table.entries().find(|&(_, stored, _)| key_of(stored) == key).map(|(slot, ..)| slot)
    }
    fn put(&mut self, key: usize, second: bool) {
        if self.slot(key).is_some() { return; }
        self.table.insert(spelling(key, second), Value::NIL, hash_of(key), false);
        // As `Vm::user_put` does.
        self.table.chains_changed();
        self.entries.push((key, spelling(key, second)));
    }
    fn take(&mut self, key: usize, sweep: bool) {
        let Some(slot) = self.slot(key) else { return };
        if sweep {
            self.table.sweep(slot);
            assert_eq!(self.table.state, State::LispStale);
            // As `Vm::freshen_table` does before the next step.
            self.table.rebuild();
        } else {
            self.table.remove(slot);
        }
        self.entries.retain(|&(each, _)| each != key);
    }
    fn meanwhile(&mut self, what: Meanwhile) {
        match what {
            Meanwhile::Nothing => {}
            Meanwhile::Put(key, second) => self.put(key, second),
            Meanwhile::Remove(key) => self.take(key, false),
            Meanwhile::Sweep(key) => self.take(key, true),
            Meanwhile::Clear => { self.table.clear(); self.entries.clear(); }
            Meanwhile::Rebuild => self.table.rebuild(),
            // Put, and then as many puts and removals of another key as take
            // a count of 23 bits, which a cursor once kept, round to where it was.
            Meanwhile::Churn(key) => {
                self.put(key, false);
                self.table.user.as_mut().expect("a user's table").changes += (1 << 23) - 1;
            }
            // The copy goes its own way: nothing done to it reaches this one.
            Meanwhile::Copy => {
                let mut copy = self.clone();
                assert_eq!(copy.table.state, State::Lisp);
                copy.put(0, true);
                copy.take(1, false);
            }
        }
        assert_eq!(self.table.state, State::Lisp, "only Lisp can compare its keys");
    }
    /// Look KEY up in its second spelling, each of ORDER done during one
    /// question, and hold the answer to the entries at that moment.
    fn check(mut self, key: usize, order: &[Meanwhile]) {
        let wanted = spelling(key, true);
        let (mut answer, mut order) = (None, order.iter());
        loop {
            match self.table.probe(wanted, hash_of(key), answer) {
                Probe::Found(slot) => {
                    let (stored, _) = self.table.entry(slot).expect("a found slot is in use");
                    return assert_eq!(self.entries.iter().find(|&&(each, _)| each == key), Some(&(key, stored)));
                }
                Probe::Missing => return assert!(self.entries.iter().all(|&(each, _)| each != key), "an entry was missed"),
                Probe::Ask(slot, cursor) => {
                    let (asked, _) = self.table.entry(slot).expect("a question is about an entry");
                    if let Some(&what) = order.next() { self.meanwhile(what); }
                    let cursor = Cursor::new(cursor.place(), cursor.changes);
                    answer = Some(Answer { cursor, asked, same: key_of(asked) == key });
                }
                Probe::Unsettled => panic!("three changes are not too many"),
            }
        }
    }
}

#[test]
fn a_probe_finds_what_the_table_holds_whatever_its_test_does_to_the_table() {
    let orders = meanwhiles();
    for held in 0..1 << KEYS {
        // A key put again takes its old slot, ahead of a later slot in its
        // chain, where only a rebuild reorders them.
        for history in [&[0, 1, 2][..], &[2, 1, 0], &[0, 1, 2, 0]] {
            let mut start = Both::new();
            for &key in history.iter().filter(|&&key| held >> key & 1 == 1) {
                start.take(key, false);
                start.put(key, false);
            }
            for key in 0..KEYS {
                for &a in &orders {
                    for &b in &orders {
                        for &c in &orders { start.clone().check(key, &[a, b, c]); }
                    }
                }
            }
        }
    }
}

/// Lisp can pass any cons back. None of these names the entry it was asked
/// about, so none may be believed.
#[test]
fn a_made_up_answer_starts_the_lookup_again() {
    let mut both = Both::new();
    both.put(0, false);
    both.put(2, false);
    let changes = both.table.user.as_ref().expect("a user's table").changes;
    let of = |slot: u32| Cursor::new(slot.into(), changes);
    for cursor in [of(0), of(1), of(7), of(u32::MAX), Cursor::new(0, u64::MAX)] {
        let answer = Some(Answer { cursor, asked: spelling(1, false), same: true });
        assert!(matches!(both.table.probe(spelling(1, true), hash_of(1), answer), Probe::Ask(0, _)));
    }
    // Slot 1 is another chain's, though it holds the key named.
    let answer = Some(Answer { cursor: of(1), asked: spelling(2, false), same: true });
    assert!(matches!(both.table.probe(spelling(1, true), hash_of(1), answer), Probe::Ask(0, _)));
}
