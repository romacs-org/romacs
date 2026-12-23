//! What a directory's names rule out, where they can answer.
use super::*;
use super::tests::{absent, scratch, settled};
use std::os::unix::fs::symlink;

fn tree() -> tempfile::TempDir {
    let dir = scratch();
    std::fs::write(dir.path().join("Held.el"), "").unwrap();
    dir
}

/// How many times CALL was made in RUN.
fn calls(call: &str, run: impl FnOnce()) -> u64 {
    let count = || crate::host_calls::counts().iter().find(|(name, ..)| *name == call).map_or(0, |(.., n)| *n);
    let before = count();
    run();
    count() - before
}

#[test]
fn a_name_not_listed_is_ruled_out() {
    let dir = tree();
    settled(|| {
        assert!(absent(dir.path(), "none.el"));
        assert!(dir_names(dir.path(), "none").may_hold("none/x"), "a suffix that leaves the directory");
        assert!(absent(&dir.path().join("gone"), "none.el"), "nor does a directory that is not there hold any");
    });
}

#[test]
fn a_directory_is_read_once_until_it_changes() {
    let dir = tree();
    settled(|| {
        let twice = || for _ in 0..2 { assert!(absent(dir.path(), "new.el")); };
        assert_eq!(calls("readdir", twice), 1, "its one batch");
        assert_eq!(calls("stat", twice), 2);
        assert_eq!(calls("opendir", twice), 0);
    });
    std::fs::write(dir.path().join("new.el"), "").unwrap();
    settled(|| assert!(!absent(dir.path(), "new.el")));
}

/// Whatever brings a name back is seen: each case warms the names first.
#[test]
fn a_change_the_modification_time_hides_is_seen() {
    let root = scratch();
    let [one, two] = ["one", "two"].map(|name| root.path().join(name));
    for dir in [&one, &two] { std::fs::create_dir(dir).unwrap(); }
    std::fs::write(two.join("lib.el"), "").unwrap();
    let link = root.path().join("link");
    symlink(&one, &link).unwrap();
    settled(|| assert!(absent(&one, "lib.el") && absent(&link, "lib.el")));
    // The link leads elsewhere: neither directory changed.
    std::fs::remove_file(&link).unwrap();
    symlink(&two, &link).unwrap();
    settled(|| assert!(!absent(&link, "lib.el") && absent(&one, "lib.el")));
    // An entry comes by rename and the directory's time is set back.
    let then = std::fs::metadata(&one).unwrap().modified().unwrap();
    std::fs::rename(two.join("lib.el"), one.join("lib.el")).unwrap();
    File::open(&one).unwrap().set_modified(then).unwrap();
    settled(|| assert!(!absent(&one, "lib.el") && absent(&two, "lib.el")));
}

/// A dangling link is a name: its target may be made with no change here.
#[test]
fn a_dangling_link_is_listed() {
    let dir = tree();
    symlink("/nonexistent/lib.el", dir.path().join("lib.el")).unwrap();
    settled(|| assert!(!absent(dir.path(), "lib.el")));
}

/// Until a directory has stood unchanged its names are read for no one, and
/// one whose names cannot answer is not read again.
#[test]
fn a_directory_that_cannot_answer_leaves_it_to_a_probe() {
    let fresh = tree();
    assert_eq!(calls("opendir", || assert!(!absent(fresh.path(), "none.el"))), 0);
    let odd = tree();
    std::fs::write(odd.path().join("\u{212a}.el"), "").unwrap();
    settled(|| for dir in [odd.path(), Path::new("/proc/sys/kernel")] {
        assert!(!absent(dir, "none.el"));
        assert_eq!(calls("opendir", || assert!(!absent(dir, "none.el"))), 0, "{}", dir.display());
    });
}

/// What is read is bounded by the entries, however few names they fold to.
#[test]
fn a_directory_of_too_many_entries_is_left_to_a_probe() {
    let full = scratch();
    let cased = |n: usize| -> String { (0..11).map(|bit| if n >> bit & 1 == 1 { 'A' } else { 'a' }).collect() };
    for n in 0..=ENTRIES + READ_AHEAD { File::create(full.path().join(cased(n))).unwrap(); }
    settled(|| {
        let reads = calls("readdir", || assert!(!absent(full.path(), "none.el")));
        assert_eq!(reads, (ENTRIES / READ_AHEAD) as u64);
    });
}

/// A build or a compile names every file it looks for in its record.
#[test]
fn a_compile_probes_for_each_name() {
    let dir = tree();
    settled(|| {
        assert!(absent(dir.path(), "none.el"));
        crate::host::enter_record();
        let ruled_out = absent(dir.path(), "none.el");
        let _ = crate::host::leave_record();
        assert!(!ruled_out);
    });
}
