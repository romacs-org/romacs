//! Every integration test of this package in one executable, linked once: the
//! test `NAME` of `tests/FILE.rs` is `FILE::NAME`, and `cargo test --test all
//! -- FILE::` runs one file. A new file adds its line here, which
//! `tools/lib/test_modules.py` holds to the directory.

mod find_tests;
mod identity_tests;
mod index_recovery_tests;
mod mail_tests;
mod names_tests;
mod refusal_tests;
mod retire_tests;
mod safety_tests;
mod sync_clash_tests;
mod tagging;
mod threading_tests;
