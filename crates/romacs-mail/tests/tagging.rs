//! The index in memory and the tag edits that several files' tests share.

/// Change the tags of all `query` finds, as the daemon does with an index that
/// is up to date.
pub fn apply_tags(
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
pub fn loaded(conn: &rusqlite::Connection) -> romacs_mail::db::fast_index::FastIndex {
    romacs_mail::db::fast_index::FastIndex::load(conn).expect("load")
}
