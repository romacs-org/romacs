//! `SQLite` storage, parallel indexing, threading, search, show, tag, and notmuch import.

pub mod addresses;
pub mod authors;
pub mod bitset;
pub(crate) mod disjoint_set;
pub mod eval;
pub mod fast_index;
pub mod files;
pub mod hits;
pub mod index;
pub(crate) mod mailbox;
pub mod migrate;
pub mod name;
pub mod notmuch;
pub(crate) mod places;
pub mod schema;
pub mod search;
pub mod show;
pub(crate) mod spelling;
pub mod split;
pub mod tag;
pub mod tags;
pub mod thread_text;
pub mod threads;
pub mod tree;
