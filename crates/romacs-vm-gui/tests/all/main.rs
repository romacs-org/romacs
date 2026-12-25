//! Every integration test of this package in one executable.
//!
//! Left to itself Cargo makes each `tests/FILE.rs` a test target of its own,
//! compiled and linked apart from the others. The manifest turns that off:
//! this target holds each of those files as its module `FILE`, and the test
//! `NAME` of `tests/FILE.rs` is `FILE::NAME` here. `cargo test --test all --
//! FILE::` runs one file.
//!
//! The modules are listed when this target builds, from the directory's
//! files (crates/romacs-vm-gui-test-build), so a new test file edits no
//! list. A file that cannot be a module is named in `standalone.txt` with
//! its reason and declared in `Cargo.toml`, and a check runs its target
//! beside this one
//! (`tools/lib/test_modules.py targets romacs-vm-gui`).

// A support file is a module of every test file that uses it.
#![allow(clippy::duplicate_mod)]

romacs_vm_gui_test_build::modules!();
