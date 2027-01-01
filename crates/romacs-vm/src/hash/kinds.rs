//! A hash table's test and weakness (`hash.rs`).
use super::user::UserTest;
use crate::Value;

/// Who compares a table's keys (`HashTable::rule`).
#[derive(Clone, Copy)]
pub(crate) enum Rule<'a> {
    Native(Test),
    /// Functions of the user's: a caller that cannot run Lisp refuses the
    /// table (`HashFault::UserTest`).
    User(&'a UserTest),
}
impl Rule<'_> {
    /// The rule as one byte, for content hashes.
    pub(crate) fn code(self) -> u8 {
        match self {
            Self::Native(test) => test.code(),
            Self::User(_) => 5,
        }
    }
    /// The symbol `define-hash-table-test` gave the test, if it did.
    pub(crate) fn name(self) -> Option<Value> {
        match self {
            Self::Native(Test::User(name, _)) => Some(name),
            Self::Native(_) => None,
            Self::User(user) => Some(user.name),
        }
    }
}
// CELL(Plain): which way a lookup goes, no Lisp value.
/// Whether a lookup may go straight to the buckets and `HashTable::test`,
/// the one thing the hot paths ask of a table. What else it may be is for the
/// cold side of that branch.
#[derive(Clone, Copy, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub(super) enum State {
    Ready,
    /// The buckets are to be rebuilt first (`Vm::freshen_table`).
    Stale,
    /// Only Lisp can compare the keys (`HashTable::user`).
    Lisp,
    LispStale,
}
impl State {
    pub(super) fn is_stale(self) -> bool {
        matches!(self, Self::Stale | Self::LispStale)
    }
    pub(super) fn spoiled(self) -> Self {
        match self {
            Self::Ready | Self::Stale => Self::Stale,
            Self::Lisp | Self::LispStale => Self::LispStale,
        }
    }
    pub(super) fn rebuilt(self) -> Self {
        match self {
            Self::Ready | Self::Stale => Self::Ready,
            Self::Lisp | Self::LispStale => Self::Lisp,
        }
    }
}
/// A test Rust runs itself.
#[derive(Clone, Copy, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub(crate) enum Test {
    Eq,
    Eql,
    Equal,
    /// A `define-hash-table-test` name and its native predicate and hash.
    User(Value, Native),
}
/// The pairs of functions Rust has whole, a fast path past `Rule::User`:
/// `equal-including-properties` costs less so, and profiler.el's own hash
/// function never runs.
#[derive(Clone, Copy, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub(crate) enum Native {
    /// profiler.el's `profiler-function-equal`: closures by their code.
    FunctionEqual,
    /// tab-bar.el's `equal-including-properties' test, hashed as `equal'
    /// hashes, which agrees with it.
    EqualIncludingProperties,
}
impl Test {
    /// The test as one byte, for content hashes.
    pub(crate) fn code(self) -> u8 {
        match self {
            Test::Eq => 0,
            Test::Eql => 1,
            Test::Equal => 2,
            Test::User(_, Native::EqualIncludingProperties) => 3,
            Test::User(_, Native::FunctionEqual) => 4,
        }
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub(crate) enum Weakness {
    None,
    Key,
    Value,
    KeyOrValue,
    KeyAndValue,
}
impl Weakness {
    /// GNU `keep_entry_p`.
    pub(crate) fn keep(self, key: bool, value: bool) -> bool {
        match self {
            Self::None => true,
            Self::Key => key,
            Self::Value => value,
            Self::KeyOrValue => key || value,
            Self::KeyAndValue => key && value,
        }
    }
    pub(super) fn name(self) -> &'static str {
        match self {
            Self::None => "nil",
            Self::Key => "key",
            Self::Value => "value",
            Self::KeyOrValue => "key-or-value",
            Self::KeyAndValue => "key-and-value",
        }
    }
}
