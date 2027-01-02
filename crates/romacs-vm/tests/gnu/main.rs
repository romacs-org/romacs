//! Every integration test of this package that boots GNU's Lisp, in one
//! executable whose allocator is the world arena, so each test process
//! restores that boot from a world instead of loading it from source
//! (`support/gnu_lisp.rs`).
//!
//! A file is a module here when it includes `support/gnu_lisp.rs` or a
//! support file built on it, unless it counts allocations (`tests/counting`).
//! Every other file is a module of `all` (`crates/romacs-vm-test-build`). Its tests keep their names, `FILE::NAME`.
//! `cargo nextest run -p romacs-vm --test gnu -E 'test(/^FILE::/)'` runs one
//! file with one process per test (required on Linux by tests such as
//! `buffer_order` that verify world restoration); `cargo test --test gnu --
//! FILE::` boots from source when tests share a process.

// A support file is a module of every test file that uses it.
#![allow(clippy::duplicate_mod)]

use romacs_vm::world::arena::Arena;

#[global_allocator]
static ALLOCATOR: Arena = Arena;

romacs_vm_test_build::gnu_modules!();

mod timer_primitives;
