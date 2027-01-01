//! A table whose test is two functions of the user's. The engine tries them
//! in place (`in_place.rs`); where that cannot be, the call goes on in its
//! Lisp half (`lisp/vm/hash.el`), which asks `probe.rs` through the
//! primitives below. No other caller gets in (`HashFault::UserTest`).
use super::{HashTable, Rule, in_place::Plan, probe::{Answer, Cursor, Probe}};
use crate::{Primitive, Value, Vm, known::Known, prim::{Fault, Leaf}};

type Faulty<T> = std::result::Result<T, Fault>;

#[derive(romacs_snapshot::Snapshot)]
/// A table with one is never frozen (`frozen.rs`), so always writable.
pub(crate) struct UserTest {
    pub(crate) name: Value,
    /// `(HASH . TEST)`, as `define-hash-table-test` had them when the table
    /// was made.
    pub(crate) functions: Value,
    /// Counts what adds to the chains or reorders them, for a probe Lisp runs
    /// in the middle of. A removal does neither.
    pub(super) changes: u64,
    /// How to run the functions in place. A copy finds that out for itself.
    #[snapshot(fresh)]
    pub(super) plan: Plan,
}
impl UserTest {
    pub(super) fn new(name: Value, functions: Value) -> Self {
        Self { name, functions, changes: 0, plan: Plan::default() }
    }
}
impl Clone for UserTest {
    fn clone(&self) -> Self {
        Self::new(self.name, self.functions)
    }
}

/// The Lisp function that finishes a call of P on a table with a user's
/// test, given the call's own arguments.
pub(crate) fn half(p: Primitive) -> Option<Known> {
    match p {
        Primitive::Gethash => Some(Known::HashGet),
        Primitive::Puthash => Some(Known::HashPut),
        Primitive::Remhash => Some(Known::HashRemove),
        _ => None,
    }
}

/// Which argument of P, one of `half`'s, is the table.
fn table_argument(p: Primitive) -> usize {
    if p == Primitive::Puthash { 2 } else { 1 }
}

/// What a table keeps of CODE, a user's hash. A fixnum is its own; anything
/// else hashes as `sxhash` has it, which reads no address, so none of these
/// hashes ever moves.
pub(super) fn user_hash(vm: &Vm, code: Value) -> u64 {
    if code.tag_is(1) { code.0 } else { vm.public_sxhash::<false>(code).unwrap_or_default() }
}

impl Vm {
    /// What a caller that runs no Lisp says of a table whose test, NAME, is
    /// Lisp's.
    #[cold]
    pub(crate) fn user_test_refused(&self, name: Value) -> String {
        let name = name.index_if(7).and_then(|slot| self.symbol_names.get(slot.checked_sub(1)?));
        format!("Hash table test `{}' is a Lisp function, which cannot run here", name.map_or("", |name| name.as_str()))
    }
    fn user_table(&mut self, table: Value) -> Faulty<&HashTable> {
        self.freshen_table(table);
        self.table(table).ok().filter(|t| t.user.is_some()).ok_or_else(|| Fault::Wrong("hash-table-p", table))
    }
    /// Store VALUE for KEY in a user's TABLE, in the slot a lookup FOUND.
    fn user_put(&mut self, table: Value, found: Option<usize>, key: Value, value: Value, hash: u64) {
        let (t, stores) = self.table_mut(table.payload() - 1);
        t.put(stores, found, key, value, hash, false);
        if found.is_none() { t.chains_changed(); }
    }
    fn user_remove(&mut self, table: Value, found: Option<usize>) {
        if let Some(slot) = found { self.table_mut(table.payload() - 1).0.remove(slot); }
    }

    /// A call of P that `table_lookup` refused, its table fresh, tried without
    /// Lisp: None, and nothing changed, where it needs its Lisp half.
    pub(super) fn user_call(&mut self, p: Primitive, start: usize, n: usize) -> Option<Value> {
        let arg = |vm: &Self, at: usize| vm.mutator.stack[start + at];
        let (key, table) = (arg(self, 0), arg(self, table_argument(p)));
        let (found, hash) = self.find_in_place(table, key)?;
        Some(match p {
            Primitive::Puthash => {
                let value = arg(self, 1);
                self.user_put(table, found, key, value, hash);
                value
            }
            Primitive::Remhash => {
                self.user_remove(table, found);
                Value::NIL
            }
            _ => match found {
                Some(slot) => self.table(table).ok()?.values[slot],
                None if n == 3 => arg(self, 2),
                None => Value::NIL,
            },
        })
    }

    /// The next step of Lisp's lookup of KEY in a user's TABLE: CODE is what
    /// the hash function gave, ASKED the last step's `(STORED PLACE . CHANGES)`,
    /// nil at the start, and SAME what the test said of STORED. Ask holds the
    /// question for the test, in the same form.
    fn user_step(&mut self, table: Value, key: Value, code: Value, asked: Value, same: Value) -> Faulty<Step> {
        let hash = user_hash(self, code);
        let answer = match self.cons_pair_if(asked) {
            None => None,
            Some((stored, cursor)) => {
                let (place, changes) = self.cons_pair_if(cursor).ok_or_else(|| Fault::Wrong("consp", cursor))?;
                let word = |v: Value| v.integer_value().map(i64::cast_unsigned).ok_or_else(|| Fault::Wrong("fixnump", v));
                Some(Answer { cursor: Cursor::new(word(place)?, word(changes)?), asked: stored, same: same != Value::NIL })
            }
        };
        let t = self.user_table(table)?;
        Ok(match t.probe(key, hash, answer) {
            Probe::Found(slot) => Step::Done(Some(slot), hash),
            Probe::Missing => Step::Done(None, hash),
            Probe::Ask(slot, cursor) => {
                let stored = t.keys[slot];
                let cursor = self.alloc_cons(Value::expect_fixnum(cursor.place()), Value::expect_fixnum(cursor.changes));
                Step::Ask(self.alloc_cons(stored, cursor))
            }
            Probe::Unsettled => return Err(Fault::Error("Hash table test keeps changing its table".into())),
        })
    }
}

/// A step of a lookup Lisp runs: the question to put to the test, or the slot
/// found, if any, and the key's hash.
enum Step {
    Ask(Value),
    Done(Option<usize>, u64),
}

/// The primitives of `prims/hash_probe.rs`, which says what they answer. What
/// a step finds and what it writes are one step: no Lisp runs in between.
impl Leaf<'_> {
    pub(crate) fn hash_functions(&mut self, table: Value) -> Faulty<Value> {
        match self.vm_mut().user_table(table)?.rule() {
            Rule::User(user) => Ok(user.functions),
            Rule::Native(_) => Err(Fault::Wrong("hash-table-p", table)),
        }
    }
    pub(crate) fn hash_find(&mut self, table: Value, key: Value, code: Value, asked: Value, same: Value) -> Faulty<Value> {
        let vm = self.vm_mut();
        Ok(match vm.user_step(table, key, code, asked, same)? {
            Step::Ask(question) => question,
            Step::Done(None, _) => Value::NIL,
            Step::Done(Some(slot), _) => {
                let value = vm.user_table(table)?.values[slot];
                vm.alloc_cons(value, Value::NIL)
            }
        })
    }
    pub(crate) fn hash_store(&mut self, table: Value, key: Value, value: Value, code: Value, asked: Value, same: Value) -> Faulty<Value> {
        let vm = self.vm_mut();
        Ok(match vm.user_step(table, key, code, asked, same)? {
            Step::Ask(question) => question,
            Step::Done(found, hash) => {
                vm.user_put(table, found, key, value, hash);
                Value::NIL
            }
        })
    }
    pub(crate) fn hash_drop(&mut self, table: Value, key: Value, code: Value, asked: Value, same: Value) -> Faulty<Value> {
        let vm = self.vm_mut();
        Ok(match vm.user_step(table, key, code, asked, same)? {
            Step::Ask(question) => question,
            Step::Done(found, _) => {
                vm.user_remove(table, found);
                Value::NIL
            }
        })
    }
}
