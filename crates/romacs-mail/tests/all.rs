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
mod threading_tests;

/// Change the tags of all `query` finds, as the daemon does with an index that
/// is up to date.
fn apply_tags(
    conn: &mut rusqlite::Connection,
    query: &str,
    add: &[String],
    remove: &[String],
    now: i64,
    utc_offset: i64,
    readonly: bool,
) -> Result<romacs_mail::db::tag::TagResult, romacs_mail::model::MailError> {
    let clock = romacs_mail::db::eval::Clock { now, utc_offset };
    let edit = romacs_mail::db::tag::TagEdit { query, shown: false, seen: None, change: false, add, remove, clock, readonly };
    romacs_mail::db::tag::apply_tags(conn, &loaded(conn), &edit)
}

/// The index in memory, up to date with `conn`.
fn loaded(conn: &rusqlite::Connection) -> romacs_mail::db::fast_index::FastIndex {
    romacs_mail::db::fast_index::FastIndex::load(conn).expect("load")
}
