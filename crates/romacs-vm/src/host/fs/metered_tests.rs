//! The evaluator's file calls are metered, each under its own name and the
//! class its HOST comment gives, a stat as much as a read (`host_call`).
use super::super::blocking::Since;
use super::super::{as_evaluator, entries_read, take_blocked_by};
use super::{Ids, Probe, output};
use crate::quit::NativeStop;
use std::path::Path;

/// The calls BODY makes on the evaluator, as (API, CLASS, COUNT), by name.
fn metered(body: impl FnOnce()) -> Vec<(&'static str, &'static str, u64)> {
    let mut calls: Vec<_> = as_evaluator(None, || {
        drop(take_blocked_by(Since::Take));
        body();
        take_blocked_by(Since::Take)
    }).into_iter().map(|tally| (tally.api, tally.class, tally.calls)).collect();
    calls.sort_unstable();
    calls
}

fn c_path(path: &Path) -> std::ffi::CString {
    super::path_c_string(path).unwrap()
}

#[test]
fn queries_are_metered() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("file");
    std::fs::write(&file, "text").unwrap();
    let calls = metered(|| {
        assert!(super::probe(Probe::IsFile, &file));
        super::metadata(&file).unwrap();
        super::symlink_metadata(&file).unwrap();
        super::entry_type(&file).unwrap();
        super::canonicalize(&file).unwrap();
        super::read_link(&file).unwrap_err();
        super::access(&c_path(&file), libc::F_OK, Ids::Effective).unwrap();
        super::statvfs(&c_path(dir.path())).unwrap();
        #[cfg(target_os = "linux")]
        super::filesystem_type(dir.path()).unwrap();
        let input = super::open_input(&file, 0).unwrap();
        input.stat().unwrap();
        input.close().unwrap();
    });
    let mut expected = vec![
        ("access", "pure", 1), ("canonicalize", "pure", 1), ("close", "escape", 1), ("entry-type", "pure", 1),
        ("fstat", "pure", 1), ("lstat", "pure", 1), ("open", "block", 1), ("probe", "pure", 1), ("readlink", "pure", 1),
        ("stat", "pure", 1), ("statvfs", "pure", 1),
    ];
    if cfg!(target_os = "linux") { expected.push(("fs-type", "pure", 1)); }
    expected.sort_unstable();
    assert_eq!(calls, expected);
}

/// A listing waits as it is opened and as it is read on.
#[test]
fn a_listing_is_metered() {
    let dir = tempfile::tempdir().unwrap();
    for name in ["a", "b"] { std::fs::write(dir.path().join(name), "").unwrap(); }
    let calls = metered(|| assert_eq!(super::listing::read_dir(dir.path()).unwrap().count(), 2));
    assert_eq!(calls, [("opendir", "pure", 1), ("readdir", "pure", 3)], "each entry, then the end");
}

/// A caller that stops early waits for no entry it did not take.
#[test]
fn a_listing_reads_no_further_than_its_caller() {
    let dir = tempfile::tempdir().unwrap();
    for n in 0..super::listing::READ_AHEAD + 9 { std::fs::write(dir.path().join(format!("f{n}")), "").unwrap(); }
    let list = || super::listing::read_dir(dir.path()).unwrap();
    assert_eq!(entries_read(|| assert!(list().any(|entry| entry.is_ok()))), 1);
    assert_eq!(entries_read(|| assert_eq!(list().typed().take(5).count(), 5)), 5);
    assert_eq!(entries_read(|| assert_eq!(list().at_least(5, NativeStop::never()).take(6).count(), 6)), 6, "one at a time past those it is sure to take");
}

/// A long listing read whole is timed by the batch and loses no entry; the
/// types its caller asks for all come with them, timed no further.
#[test]
fn a_typed_listing_is_metered_by_the_batch() {
    let dir = tempfile::tempdir().unwrap();
    let mut expected: Vec<_> = (0..super::listing::READ_AHEAD + 9).map(|n| (format!("f{n}"), false)).collect();
    for (name, _) in &expected { std::fs::write(dir.path().join(name), "").unwrap(); }
    std::fs::create_dir(dir.path().join("dir")).unwrap();
    expected.push(("dir".into(), true));
    let mut seen = Vec::new();
    let calls = metered(|| for entry in super::listing::read_dir(dir.path()).unwrap().at_least(usize::MAX, NativeStop::never()).typed() {
        let entry = entry.unwrap();
        seen.push((entry.file_name().into_string().unwrap(), entry.file_type().unwrap().is_dir()));
    });
    seen.sort();
    expected.sort();
    assert_eq!(seen, expected);
    assert_eq!(calls, [("opendir", "pure", 1), ("readdir", "pure", 3)]);
}

#[test]
fn changes_are_metered() {
    let dir = tempfile::tempdir().unwrap();
    let (made, moved) = (dir.path().join("made"), dir.path().join("moved"));
    let calls = metered(|| {
        output::write(&made, "text").unwrap();
        output::rename(&made, &moved).unwrap();
        output::chmod(&c_path(&moved), 0o600, false).unwrap();
        output::set_times(&c_path(&moved), None, false).unwrap();
        output::remove_file(&moved).unwrap();
        output::create_dir(&made, 0o700).unwrap();
        output::sync_dir(&made).unwrap();
        output::remove_dir(&made).unwrap();
    });
    assert_eq!(calls, [
        ("chmod", "escape", 1), ("mkdir", "acquisition", 1), ("remove-dir", "escape", 1), ("remove-file", "escape", 1),
        ("rename", "escape", 1), ("set-times", "escape", 1), ("sync-dir", "escape", 1), ("write", "acquisition", 1),
    ]);
}
