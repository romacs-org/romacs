use super::*;
use std::cell::Cell;

thread_local! {
    /// How far ahead of the host's this test thread's clock is, in seconds.
    // CELL(Plain)
    pub(super) static AHEAD: Cell<i64> = const { Cell::new(0) };
}

/// RUN, with every directory it made long since settled. The wait puts the
/// next change in a later tick than the last, as `SETTLED` does in real use.
pub(crate) fn settled<T>(run: impl FnOnce() -> T) -> T {
    std::thread::sleep(std::time::Duration::from_millis(20));
    AHEAD.set(60);
    let result = run();
    AHEAD.set(0);
    result
}

/// A directory of a file system whose names can answer, where there is one:
/// the temporary directory may be an overlay's.
pub(crate) fn scratch() -> tempfile::TempDir {
    if cfg!(target_os = "linux") { tempfile::tempdir_in("/dev/shm").unwrap() } else { tempfile::tempdir().unwrap() }
}

/// Whether the names of DIR rule NAME out.
pub(super) fn absent(dir: &Path, name: &str) -> bool { !dir_names(dir, name).may_hold(name) }

/// What may be there is never ruled out, on any system.
#[test]
fn a_name_listed_or_not_plain_is_left_to_a_probe() {
    let dir = scratch();
    std::fs::write(dir.path().join("Held.el"), "").unwrap();
    settled(|| for name in ["Held.el", "held.EL", "", "none.", "NONE~1", "sub/none", "n\u{f6}ne", "/none"] {
        assert!(!absent(dir.path(), name), "{name:?}");
    });
    assert!(!absent(Path::new(""), "none.el"), "an empty name joins as the working directory");
}
