//! Every integration test of this package that counts allocations, in one
//! executable whose allocator is `support/counting_alloc.rs`.
//!
//! A file is a module here when it uses `crate::counting_alloc`
//! (`crates/romacs-vm-test-build`), the one copy whose counters the allocator
//! writes. Its tests keep their names, `FILE::NAME`. Tests share this process
//! under `cargo test`, so one that reads the whole process's counts runs
//! alone (`support/own_test.rs`). A thread's own counts need no such guard.

// A support file is a module of every test file that uses it.
#![allow(clippy::duplicate_mod)]

#[path = "../support/counting_alloc.rs"]
mod counting_alloc;

#[global_allocator]
static ALLOC: counting_alloc::Counting = counting_alloc::Counting;

romacs_vm_test_build::counting_modules!();
