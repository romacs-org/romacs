//! The lookup of a hash table whose test is Lisp's to call, one native step at
//! a time (`lisp/vm/hash.el`, over `hash/probe.rs`). CODE is what the table's
//! hash function gave for KEY. A step answers with the next question,
//! (STORED PLACE . CHANGES), when the test must say whether KEY is STORED; the next
//! step takes that cons as ASKED and the test's answer as SAME.
use super::Value;

// TABLE's functions, (HASH . TEST).
defsubr! { name = "romacs--hash-functions", gnu = "romacs:hash", effect = Reads,
fn romacs_hash_functions(cx, table: Value) {
    cx.hash_functions(table)
}}
// The next question, or (VALUE) for KEY's value in TABLE, or nil without one.
defsubr! { name = "romacs--hash-find", gnu = "romacs:hash", effect = Reads,
fn romacs_hash_find(cx, table: Value, key: Value, code: Value, asked: Value, same: Value) {
    cx.hash_find(table, key, code, asked, same)
}}
// The next question, or nil once VALUE is KEY's in TABLE.
defsubr! { name = "romacs--hash-store", gnu = "romacs:hash", effect = MutatesArgs,
fn romacs_hash_store(cx, table: Value, key: Value, value: Value, code: Value, asked: Value, same: Value) {
    cx.hash_store(table, key, value, code, asked, same)
}}
// The next question, or nil once KEY is not in TABLE.
defsubr! { name = "romacs--hash-drop", gnu = "romacs:hash", effect = MutatesArgs,
fn romacs_hash_drop(cx, table: Value, key: Value, code: Value, asked: Value, same: Value) {
    cx.hash_drop(table, key, code, asked, same)
}}
