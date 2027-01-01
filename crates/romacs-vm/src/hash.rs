//! GNU-compatible Lisp hash tables (`src/fns.c` at the pinned GNU revision).
//!
//! Slot model: GNU keeps entries in a `key_and_value` slot array with a LIFO
//! free list, and `maphash` walks slot indices (`DOHASH_SAFE`). Iteration
//! order and mutation during iteration are therefore functions of the slot
//! model alone, which is reproduced exactly: growth sizes, free-list order
//! and the `clrhash` reset (only when the table has entries).
//!
//! Moving collection: a key's hash may read a private heap index, which
//! compaction changes. Such entries carry a `moving` bit; the collector
//! rewrites every key and value and marks the table stale when such a hash
//! may have changed, and the bucket index is rebuilt before the next lookup.
//! Content-hashed keys (numbers, symbols, strings, trees of those) are never
//! re-hashed. Slot indices never move, so iteration order is independent of
//! collection. No borrowed `&Value` outlives a single primitive call.
use super::{Primitive, Result, Value, Vm, data, prim};
use crate::table::Stores;

mod equal;
mod in_place;
mod keys;
mod primitives;
mod probe;
mod user;

#[cfg(test)]
mod fixnum_tag_tests;
#[cfg(test)]
mod in_place_tests;
#[cfg(test)]
mod probe_tests;
#[cfg(test)]
mod slot_tests;
mod walk;
mod kinds;
pub(super) use kinds::{Native, Rule, Test, Weakness};
use kinds::State;
pub(super) use user::half;

#[cfg(feature = "test-hooks")]
thread_local! {
    /// Stores into declaration tables (`Vm::declaration_hash_put` and
    /// `Vm::declaration_hash_remove`) this thread's VMs made.
    static DECLARATION_STORES: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}
/// The stores into declaration tables this thread's VMs have made: tables
/// that are no one buffer's, so a store into one is a store every buffer
/// shares (`tests/locals_shared_stores.rs`). Only under the `test-hooks`
/// feature, which only test targets enable.
#[cfg(feature = "test-hooks")]
pub fn declaration_stores() -> u64 {
    DECLARATION_STORES.with(std::cell::Cell::get)
}
#[inline]
fn count_declaration_store() {
    #[cfg(feature = "test-hooks")]
    DECLARATION_STORES.with(|stores| stores.set(stores.get() + 1));
}

/// Marks an unused slot. `UNBOUND` is never a Lisp-visible value, and tag 7
/// is neither marked nor rewritten by the collector.
pub(super) const UNUSED: Value = Value::UNBOUND;
const END: u32 = u32::MAX;

#[inline]
fn immediate_identity_key(key: Value) -> bool {
    key.tag_is(1) || symbol_identity_key(key)
}
#[inline]
fn symbol_identity_key(key: Value) -> bool {
    key.tag_is(7) || key == Value::NIL || key == Value::TRUE
}

#[derive(Clone, romacs_snapshot::Snapshot)]
// GC_PUBLIC: hash table accessors
pub(super) struct HashTable {
    /// The test of a table without `user`, and `Eq` in one with it: identity
    /// is the part of a user's test Rust can settle. Only what has found the
    /// table `Ready` may read it. Everyone else asks `rule`.
    test: Test,
    /// The functions of a test that is Lisp's.
    user: Option<Box<user::UserTest>>,
    pub(super) weakness: Weakness,
    /// Private buffer-local tables can compact their unobservable slot layout.
    pub(super) local_bindings: bool,
    /// GNU `table_size`: observable through `hash-table-size` and growth.
    size: usize,
    /// Materialized slots `0..keys.len()`; slots beyond are untouched and free.
    keys: Vec<Value>,
    values: Vec<Value>,
    hashes: Vec<u64>,
    moving: Vec<bool>,
    next: Vec<u32>,
    buckets: Vec<u32>,
    /// Freed slots, most recently freed last (GNU's free-list head).
    free: Vec<u32>,
    count: usize,
    state: State,
    /// Conservative flag set whenever `Value::TRUE` is stored as a value.
    may_hold_true: bool,
}
impl HashTable {
    pub(super) fn new(test: Test, weakness: Weakness, size: usize) -> Self {
        Self {
            test,
            user: None,
            weakness,
            local_bindings: false,
            size,
            keys: vec![],
            values: vec![],
            hashes: vec![],
            moving: vec![],
            next: vec![],
            buckets: vec![END; 8],
            free: vec![],
            count: 0,
            state: State::Ready,
            may_hold_true: false,
        }
    }
    fn of_user(user: user::UserTest, weakness: Weakness, size: usize) -> Self {
        Self { user: Some(Box::new(user)), state: State::Lisp, ..Self::new(Test::Eq, weakness, size) }
    }
    fn for_json(size: usize) -> Self {
        let mut table = Self::new(Test::Equal, Weakness::None, size);
        // Small objects fit without growing. Cap the reservation because a
        // document can mention the same key any number of times.
        let capacity = size.min(8);
        table.keys.reserve_exact(capacity);
        table.values.reserve_exact(capacity);
        table.hashes.reserve_exact(capacity);
        table.moving.reserve_exact(capacity);
        table.next.reserve_exact(capacity);
        if capacity > 4 {
            table.buckets.resize(16, END);
        }
        table
    }
    pub(super) fn new_local_bindings() -> Self {
        let mut table = Self::new(Test::Eq, Weakness::Key, 65);
        table.local_bindings = true;
        table
    }
    /// Sweeping removes edges but ordinary GNU tables retain their slot array.
    /// Only private local tables shed dead slots and capacity after collection.
    pub(super) fn compact_local_bindings(&mut self) {
        if !self.local_bindings || self.count == self.keys.len() {
            return;
        }
        let mut compact = Self::new_local_bindings();
        for (i, key, value) in self.entries() {
            compact.insert(key, value, self.hashes[i], self.moving[i]);
        }
        // Existing hashes may refer to pre-compaction buffer indices. Preserve
        // invalidation until the normal lazy rehash can recompute them.
        compact.state = self.state;
        *self = compact;
    }
    pub(super) fn count(&self) -> usize {
        self.count
    }
    pub(super) fn rule(&self) -> Rule<'_> {
        self.user.as_deref().map_or(Rule::Native(self.test), Rule::User)
    }
    /// Whether Rust compares the keys, by TEST.
    pub(super) fn tests_by(&self, test: Test) -> bool {
        matches!(self.rule(), Rule::Native(native) if native == test)
    }
    /// The chains hold a new entry or another order: a probe Lisp runs in the
    /// middle of cannot go on from where it stopped (`probe.rs`).
    fn chains_changed(&mut self) {
        if let Some(user) = &mut self.user { user.changes = user.changes.wrapping_add(1); }
    }
    pub(super) fn may_hold_true(&self) -> bool {
        self.may_hold_true
    }
    pub(super) fn size(&self) -> usize {
        self.size
    }
    /// The free list as later inserts observe it, the slot the next one
    /// takes last. A bottom run that continues the fresh slot order, the
    /// last materialized slot down, is dropped: such a table takes the same
    /// slots as one that never materialized them. With the count it fixes
    /// where later entries iterate.
    pub(super) fn free_slots(&self) -> &[u32] {
        let len = self.keys.len();
        let fresh = self.free.iter().enumerate().take_while(|&(k, &slot)| slot as usize + k + 1 == len).count();
        &self.free[fresh..]
    }
    /// The hash slot I's lookups compare, which a key mutated since its
    /// insertion no longer has; None when it read a heap index, which a
    /// collection moves.
    pub(super) fn content_hash(&self, i: usize) -> Option<u64> {
        (!self.moving[i]).then(|| self.hashes[i])
    }
    pub(super) fn entry(&self, i: usize) -> Option<(Value, Value)> {
        let key = *self.keys.get(i)?;
        (key != UNUSED).then(|| (key, self.values[i]))
    }
    pub(super) fn entries(&self) -> impl DoubleEndedIterator<Item = (usize, Value, Value)> + '_ {
        self.keys
            .iter()
            .zip(&self.values)
            .enumerate()
            .filter(|(_, (k, _))| **k != UNUSED)
            .map(|(i, (k, v))| (i, *k, *v))
    }
    /// First used slot at or after `from` (one `DOHASH_SAFE` step).
    pub(super) fn next_used(&self, from: usize) -> Option<usize> {
        (from..self.keys.len()).find(|&i| self.keys[i] != UNUSED)
    }
    fn bucket(&self, hash: u64) -> usize {
        let bits = mix(hash);
        let word = usize::try_from(bits).unwrap_or_else(|_| crate::repr::low_word(bits) as usize);
        word & (self.buckets.len() - 1)
    }
    #[inline]
    fn chain(&self, hash: u64) -> impl Iterator<Item = usize> + '_ {
        self.links(self.buckets[self.bucket(hash)])
    }
    /// The slots of a chain from AT on.
    #[inline]
    fn links(&self, mut at: u32) -> impl Iterator<Item = usize> + '_ {
        debug_assert!(!self.state.is_stale(), "hash table lookup through a stale index");
        std::iter::from_fn(move || {
            if at == END { return None; }
            let slot = at as usize;
            at = self.next[slot];
            Some(slot)
        })
    }
    #[inline]
    fn identity_slot(&self, key: Value, hash: u64) -> Option<usize> {
        self.chain(hash).find(|&slot| self.keys[slot] == key)
    }
    /// GNU `hash_find`: identity first, then the stored hash and the test.
    #[inline]
    fn find<E>(&self, key: Value, hash: u64, matches: impl Fn(Value) -> std::result::Result<bool, E>) -> std::result::Result<Option<usize>, E> {
        for slot in self.chain(hash) {
            let stored = self.keys[slot];
            if key == stored || self.hashes[slot] == hash && matches(stored)? {
                return Ok(Some(slot));
            }
        }
        Ok(None)
    }
    /// Every native test handles fixnums by identity, as do `eq` and
    /// `eql` for symbols. Request the arena's barrier after the lookup.
    #[inline]
    pub(super) fn put_immediate_key<'a, const FIXNUM_KEY: bool>(
        &mut self, key: Value, value: Value, outside_image: bool,
        stores: impl FnOnce() -> Stores<'a>,
    ) -> bool {
        if self.state != State::Ready || !FIXNUM_KEY && !matches!(self.test, Test::Eq | Test::Eql) {
            return false;
        }
        let found = self.identity_slot(key, key.0);
        if let Some(slot) = found
            && outside_image
            && self.weakness == Weakness::None
            && value.tag_is(1)
        {
            self.values[slot] = value;
        } else {
            self.put(stores(), found, key, value, key.0, false);
        }
        true
    }
    /// `puthash` after a lookup that found slot FOUND, or none. Every table
    /// tells its stores, weak ones too: a key-weak table holds its value while
    /// the key lives, so a generational collector needs the edge, and the
    /// barrier's slow path decides what a store means for the table it is in.
    #[inline]
    fn put(&mut self, mut stores: Stores<'_>, found: Option<usize>, key: Value, value: Value, hash: u64, moving: bool) {
        if value == Value::TRUE {
            self.may_hold_true = true;
        }
        if let Some(slot) = found {
            stores.stored(value);
            self.values[slot] = value;
        } else {
            stores.stored(key);
            stores.stored(value);
            self.insert(key, value, hash, moving);
        }
    }
    /// GNU `hash_put` after a failed lookup, including `maybe_resize_hash_table`.
    fn insert(&mut self, key: Value, value: Value, hash: u64, moving: bool) {
        assert!(!self.state.is_stale() && key != UNUSED);
        if value == Value::TRUE {
            self.may_hold_true = true;
        }
        if self.free.is_empty() && self.keys.len() == self.size {
            let base = self.size.max(6);
            self.size = if self.size == 0 {
                6
            } else if base <= 64 {
                base * 4
            } else {
                base * 2
            };
        }
        let index = if let Some(slot) = self.free.pop() {
            let i = slot as usize;
            self.keys[i] = key;
            self.values[i] = value;
            self.hashes[i] = hash;
            self.moving[i] = moving;
            i
        } else {
            let i = self.keys.len();
            assert!(i < END as usize, "hash table has no free slot indices");
            self.keys.push(key);
            self.values.push(value);
            self.hashes.push(hash);
            self.moving.push(moving);
            self.next.push(END);
            i
        };
        self.count += 1;
        if self.keys.len() * 2 > self.buckets.len() {
            self.rebuild();
        } else {
            self.link(index, hash);
        }
    }

    /// Slots enter the table below END and never move. Bucket chains and
    /// the free list both store that same 32-bit slot number.
    fn slot(index: usize) -> u32 {
        debug_assert!(index < END as usize);
        crate::repr::low_word(index as u64)
    }

    fn link(&mut self, index: usize, hash: u64) {
        let bucket = self.bucket(hash);
        self.next[index] = std::mem::replace(&mut self.buckets[bucket], Self::slot(index));
    }

    /// GNU `hash_remove_from_table` for a slot found by lookup.
    fn remove(&mut self, i: usize) {
        assert!(!self.state.is_stale());
        let bucket = self.bucket(self.hashes[i]);
        let successor = self.next[i];
        let mut link = &mut self.buckets[bucket];
        while *link as usize != i {
            let previous = *link as usize;
            link = &mut self.next[previous];
        }
        *link = successor;
        self.release(i);
    }
    fn release(&mut self, i: usize) {
        self.keys[i] = UNUSED;
        self.values[i] = Value::NIL;
        self.moving[i] = false;
        self.next[i] = END;
        self.free.push(Self::slot(i));
        self.count -= 1;
    }
    /// GNU `hash_clear`: a table with no entries keeps its free-list order.
    fn clear(&mut self) {
        if self.count == 0 {
            return;
        }
        self.keys.clear();
        self.values.clear();
        self.hashes.clear();
        self.moving.clear();
        self.next.clear();
        self.free.clear();
        self.buckets = vec![END; 8];
        self.count = 0;
        self.state = self.state.rebuilt();
        self.may_hold_true = false;
    }
    /// Collector removal of a dead weak entry; the chain is rebuilt lazily.
    pub(super) fn sweep(&mut self, i: usize) {
        self.release(i);
        self.state = self.state.spoiled();
    }
    #[cold]
    fn rehash_identities(&mut self) {
        for (slot, &key) in self.keys.iter().enumerate() {
            if self.moving[slot] {
                (self.hashes[slot], self.moving[slot]) = keys::identity_hash(key);
            }
        }
        self.rebuild();
    }
    fn rebuild(&mut self) {
        let wanted = (self.keys.len() * 2).next_power_of_two().max(8);
        self.buckets.clear();
        self.buckets.resize(wanted, END);
        for i in 0..self.keys.len() {
            if self.keys[i] == UNUSED {
                self.next[i] = END;
            } else {
                self.link(i, self.hashes[i]);
            }
        }
        self.state = self.state.rebuilt();
        self.chains_changed();
    }
    /// A strong table's slots, its keys and its values in step, which the
    /// mark reads in parts; None for a weak one, whose entries the mark's
    /// rounds decide. A free slot's key is `UNUSED`.
    pub(super) fn strong_slots(&self) -> Option<(&[Value], &[Value])> {
        (self.weakness == Weakness::None).then_some((&self.keys, &self.values))
    }
    /// What the table's test holds: its name, and a user's functions.
    pub(super) fn visit_rule(&mut self, visit: &mut impl FnMut(&mut Value)) {
        if let Test::User(name, _) = &mut self.test { visit(name); }
        if let Some(user) = &mut self.user { visit(&mut user.name); visit(&mut user.functions); }
    }
    /// Strong edges. Weakness applies only to entries, never to the test.
    pub(super) fn visit_values(&mut self, visit: &mut impl FnMut(&mut Value)) {
        self.visit_rule(visit);
        if self.weakness != Weakness::None { return; }
        for i in 0..self.keys.len() {
            if self.keys[i] != UNUSED {
                visit(&mut self.keys[i]);
                visit(&mut self.values[i]);
            }
        }
    }
    /// Compaction forwarding. An identity hash changes when its key moves. A
    /// content hash can read an index the key contains, which moves without
    /// it, so any compaction invalidates one that does.
    pub(super) fn forward(&mut self, rewrite: &mut impl FnMut(&mut Value)) {
        let content = matches!(self.rule(), Rule::Native(Test::Equal | Test::User(_, Native::EqualIncludingProperties)));
        self.visit_rule(rewrite);
        for i in 0..self.keys.len() {
            if self.keys[i] == UNUSED {
                continue;
            }
            let old = self.keys[i];
            rewrite(&mut self.keys[i]);
            rewrite(&mut self.values[i]);
            if self.moving[i] && (content || self.keys[i] != old) {
                self.state = self.state.spoiled();
            }
        }
    }
    pub(super) fn storage_bytes(&self, capacity: bool) -> usize {
        let per = 2 * size_of::<Value>() + size_of::<u64>() + size_of::<bool>() + 4;
        size_of::<Self>()
            + self.user.as_ref().map_or(0, |_| size_of::<user::UserTest>())
            + if capacity {
                self.keys.capacity() * per + self.buckets.capacity() * 4 + self.free.capacity() * 4
            } else {
                self.keys.len() * per + self.buckets.len() * 4 + self.free.len() * 4
            }
    }
}

/// splitmix64 finalizer, for bucket selection only. Hashes are not Lisp-visible.
fn mix(mut x: u64) -> u64 {
    x ^= x >> 30;
    x = x.wrapping_mul(0xbf58_476d_1ce4_e5b9);
    x ^= x >> 27;
    x = x.wrapping_mul(0x94d0_49bb_1331_11eb);
    x ^ (x >> 31)
}
/// Lisp-visible failures, converted to GNU-shaped signals at the boundary.
pub(super) enum HashFault {
    Error(&'static str, Option<Value>),
    Wrong(&'static str, Value),
    Arity(Primitive, usize),
    Internal(String),
    /// A polled `equal` walk its quit probe stopped (`Mode::Polled`).
    Stopped,
    /// A table whose test, of this name, is Lisp's to run. The engine runs
    /// it (`hash_call`); every other caller refuses the table.
    UserTest(Value),
}
type Hashed<T> = std::result::Result<T, HashFault>;

struct Lookup<T> {
    index: usize,
    found: Option<T>,
    hash: u64,
    moving: bool,
}

pub(super) fn is_hash_primitive(p: Primitive) -> bool {
    (Primitive::MakeHashTable as usize..=Primitive::DefineHashTableTest as usize).contains(&(p as usize))
}

impl Vm {
    /// GNU's read-only error for an already checked frozen table.
    fn check_table_writable(v: Value) -> Hashed<()> {
        if Self::image_value(v) {
            return Err(HashFault::Error(crate::frozen::READ_ONLY, Some(v)));
        }
        Ok(())
    }
    /// The table V, private or frozen, for reading.
    fn table(&self, v: Value) -> Hashed<&HashTable> {
        match self.object_if(v) {
            Some(data::Object::HashTable(t)) => Ok(t),
            _ => Err(HashFault::Wrong("hash-table-p", v)),
        }
    }
    /// A table of TEST over ENTRIES, hashed by this VM: how a frozen table
    /// is built at attachment and a thawed one on its copy (`frozen.rs`).
    pub(crate) fn table_from_entries(&self, test: Test, entries: &[(Value, Value)]) -> HashTable {
        let mut table = HashTable::new(test, Weakness::None, entries.len().max(1));
        for &(key, value) in entries {
            let (hash, moving) = self.hash_key(test, key);
            table.insert(key, value, hash, moving);
        }
        table
    }
    /// Build an ordinary JSON hash table before publishing it. Its values
    /// have no older owner, so insertion into these local vectors cannot
    /// need a write barrier. An equal key keeps its slot and spelling.
    pub(super) fn table_from_json(&self, entries: &[[Value; 2]]) -> Hashed<HashTable> {
        let mut table = HashTable::for_json(entries.len());
        for &[key, value] in entries {
            let (hash, moving) = self.hash_key(Test::Equal, key);
            if let Some(slot) = table.find(key, hash, |stored| self.equal(key, stored))? {
                if value == Value::TRUE {
                    table.may_hold_true = true;
                }
                table.values[slot] = value;
            } else {
                table.insert(key, value, hash, moving);
            }
        }
        Ok(table)
    }

    fn table_mut(&mut self, i: usize) -> (&mut HashTable, Stores<'_>) {
        self.objects.hash_mut(i).expect("checked hash table")
    }
    pub(super) fn clear_table_may_hold_true(&mut self, table: Value) {
        if Self::image_value(table) { return; }
        if let Some(index) = table.object_index_if()
            && let Some((t, _)) = self.objects.hash_mut(index)
        {
            t.may_hold_true = false;
        }
    }
    /// Rehash only stale private tables. Content tests must read the old
    /// table's keys before borrowing it for mutation. `eq` works in place.
    pub(super) fn freshen_table(&mut self, table: Value) {
        if Self::image_value(table) { return; }
        let Ok(t) = self.table(table) else { return };
        if !t.state.is_stale() { return; }
        let Some(index) = table.object_index_if() else { return };
        let hashes: Vec<_> = match t.rule() {
            Rule::Native(Test::Eq) => {
                self.table_mut(index).0.rehash_identities();
                return;
            }
            Rule::Native(test) => t.entries()
                .filter(|(slot, _, _)| t.moving[*slot])
                .map(|(slot, key, _)| (slot, self.hash_key(test, key)))
                .collect(),
            // Its hashes are the user's, which read no address.
            Rule::User(_) => Vec::new(),
        };
        let (t, _) = self.table_mut(index);
        for (slot, hash) in hashes {
            (t.hashes[slot], t.moving[slot]) = hash;
        }
        t.rebuild();
    }
    /// Make TABLE `Ready`, or refuse a user's: whether or not its functions
    /// could run in place, for they are read only once compiled, so the
    /// answer would hang on what was called before.
    #[cold]
    #[inline(never)]
    fn ready_table(&mut self, table: Value) -> Hashed<()> {
        if self.table(table)?.state.is_stale() { self.freshen_table(table); }
        match self.table(table)?.rule() {
            Rule::Native(_) => Ok(()),
            Rule::User(user) => Err(HashFault::UserTest(user.name)),
        }
    }
    /// The lookup of every caller that runs no Lisp.
    fn table_lookup<T>(
        &mut self,
        table: Value,
        key: Value,
        hit: impl FnOnce(&HashTable, usize) -> T,
    ) -> Hashed<Lookup<T>> {
        let t = self.table(table)?;
        let index = table.payload() - 1;
        let t = if t.state == State::Ready {
            t
        } else {
            self.ready_table(table)?;
            self.table(table)?
        };
        let (hash, moving, slot) = if matches!(t.test, Test::Eq | Test::Eql) && immediate_identity_key(key) {
            (key.0, false, t.identity_slot(key, key.0))
        } else {
            let (hash, moving) = self.hash_key(t.test, key);
            (hash, moving, t.find(key, hash, |stored| self.keys_match(t.test, key, stored))?)
        };
        let found = slot.map(|slot| hit(t, slot));
        Ok(Lookup { index, found, hash, moving })
    }
    #[inline]
    fn hash_put(&mut self, table: Value, key: Value, value: Value) -> Hashed<Value> {
        if key.tag_is(1)
            && let Some(index) = table.index_if(0)
            && self.objects.put_hash_immediate_key::<true>(index.wrapping_sub(1), key, value)
        {
            return Ok(value);
        }
        self.hash_put_general(table, key, value)
    }
    #[inline(never)]
    fn hash_put_general(&mut self, table: Value, key: Value, value: Value) -> Hashed<Value> {
        // Bare in `eq` and `eql` tables while the flag is set, found by its symbol; an `equal` table keeps it, weak keys stay collectable.
        // A user's table is refused below, and its Lisp half has the caller's own key.
        let key = if matches!(self.table(table)?.test, Test::Eq | Test::Eql) { self.sympos_bare(key) } else { key };
        if symbol_identity_key(key)
            && let Some(index) = table.index_if(0)
            && self.objects.put_hash_immediate_key::<false>(index.wrapping_sub(1), key, value)
        {
            return Ok(value);
        }
        let Lookup { index, found, hash, moving } = self.table_lookup(table, key, |_, slot| slot)?;
        Self::check_table_writable(table)?;
        let (table, stores) = self.table_mut(index);
        table.put(stores, found, key, value, hash, moving);
        Ok(value)
    }
    fn hash_remove(&mut self, table: Value, key: Value) -> Hashed<Value> {
        let Lookup { index, found, .. } = self.table_lookup(table, key, |_, slot| slot)?;
        Self::check_table_writable(table)?;
        if let Some(slot) = found {
            self.table_mut(index).0.remove(slot);
        }
        Ok(Value::NIL)
    }
    /// A hash primitive as the engine calls it. None with neither ERROR nor
    /// SIGNAL asks for the call's Lisp half (`user::half`): the table's test
    /// is Lisp's to run, and nothing has changed.
    pub(super) fn hash_call(
        &mut self,
        p: Primitive,
        start: usize,
        n: usize,
        error: &mut Option<String>,
        signal: &mut Option<(Value, Value)>,
    ) -> Option<Value> {
        match self.hash_primitive(p, start, n) {
            Ok(v) => Some(v),
            Err(fault) => self.hash_call_faulted(p, start, n, fault, error, signal),
        }
    }
    /// The rest of a `hash_call` that met FAULT: the call without Lisp on a
    /// user's table, or the fault's signal.
    #[cold]
    #[inline(never)]
    fn hash_call_faulted(
        &mut self,
        p: Primitive,
        start: usize,
        n: usize,
        fault: HashFault,
        error: &mut Option<String>,
        signal: &mut Option<(Value, Value)>,
    ) -> Option<Value> {
        if matches!(fault, HashFault::UserTest(_)) { return self.user_call(p, start, n); }
        match self.hash_fault_signal(fault) {
            Ok((name, condition, data)) => {
                *error = Some(name.into());
                *signal = Some((condition, data));
            }
            Err(message) => *error = Some(message),
        }
        None
    }
    /// Ordinary `Result` adapter for callers without a signal channel. They
    /// have no Lisp half to go on in either, so a user's table is refused.
    pub(super) fn hash_primitive_result(
        &mut self,
        p: Primitive,
        start: usize,
        n: usize,
    ) -> Result<Value> {
        self.hash_primitive(p, start, n).map_err(|fault| match fault {
            HashFault::UserTest(name) => self.user_test_refused(name),
            fault => self.hash_fault_signal(fault).map_or_else(|message| message, |(name, ..)| name.into()),
        })
    }
    /// The `eq` table TABLE's value for KEY, read without rehashing: a
    /// table a moving collection left stale is scanned instead.
    pub(super) fn eq_hash_get(&self, table: Value, key: Value) -> Option<Value> {
        let t = self.table(table).ok()?;
        if t.state != State::Ready || t.test != Test::Eq {
            return t.entries().find(|(_, k, _)| *k == key).map(|(_, _, v)| v);
        }
        t.identity_slot(key, key.0).map(|slot| t.values[slot])
    }
    pub(super) fn declaration_hash_get(
        &mut self,
        table: Value,
        key: Value,
    ) -> Result<Option<Value>> {
        self.table_lookup(table, key, |t, slot| t.values[slot])
            .map(|found| found.found)
            .map_err(|fault| self.declaration_fault(&fault))
    }
    fn declaration_fault(&self, fault: &HashFault) -> String {
        match fault {
            HashFault::UserTest(name) => self.user_test_refused(*name),
            _ => "hash table required".into(),
        }
    }

    /// The entry of KEY. A table whose test is Lisp's gives none either: what
    /// completion asks of one, it settles by the keys' text.
    pub(crate) fn completion_hash_find(&mut self, table: Value, key: Value) -> std::result::Result<Option<(Value, Value)>, prim::Fault> {
        match self.table_lookup(table, key, |t, slot| (t.keys[slot], t.values[slot])) {
            Ok(lookup) => Ok(lookup.found),
            Err(HashFault::UserTest(_)) => Ok(None),
            Err(HashFault::Wrong(predicate, value)) => Err(prim::Fault::Wrong(predicate, value)),
            Err(HashFault::Error(message, _)) => Err(prim::Fault::Error(message.into())),
            Err(HashFault::Internal(message)) => Err(prim::Fault::Error(message)),
            Err(HashFault::Arity(_, _) | HashFault::Stopped) => unreachable!(),
        }
    }
    pub(super) fn declaration_hash_entries(&self, table: Value) -> Result<Vec<(Value, Value)>> {
        let table = self.table(table).map_err(|_| "hash table required")?;
        Ok(table.entries().map(|(_, key, value)| (key, value)).collect())
    }
    pub(super) fn declaration_hash_remove(&mut self, table: Value, key: Value) -> Result<()> {
        count_declaration_store();
        self.hash_remove(table, key).map(|_| ()).map_err(|fault| self.declaration_fault(&fault))
    }
    pub(super) fn declaration_hash_put(
        &mut self,
        table: Value,
        key: Value,
        value: Value,
    ) -> Result<()> {
        count_declaration_store();
        self.hash_put(table, key, value).map(|_| ()).map_err(|fault| self.declaration_fault(&fault))
    }
    #[inline]
    pub(crate) fn hash_get(&mut self, table: Value, key: Value, default: Value) -> Hashed<Value> {
        let found = self.table_lookup(table, key, |t, slot| t.values[slot])?;
        Ok(found.found.unwrap_or(default))
    }
}
