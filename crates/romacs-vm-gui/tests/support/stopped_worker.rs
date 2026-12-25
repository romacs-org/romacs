//! The worker fixtures/stopped-retired-worker.el leaves: stopped, it takes
//! no bye and no SIGTERM, so not even its parent's death ends it.
use std::path::{Path, PathBuf};
use std::time::Duration;

pub fn fixture() -> PathBuf {
    romacs_infra::crate_root!().join("tests/fixtures/stopped-retired-worker.el")
}

/// Its session, run in ROOT, has ended: so must the worker. One left is
/// killed here.
pub fn assert_ended(root: &Path) {
    let pid = std::fs::read_to_string(root.join("worker")).expect("the stopped worker's pid");
    let runs = || std::fs::read_to_string(format!("/proc/{pid}/stat")).is_ok_and(|stat| !stat.contains(") Z "));
    let ended = (0..100).any(|_| {
        std::thread::sleep(Duration::from_millis(20));
        !runs()
    });
    if !ended { let _ = std::process::Command::new("kill").args(["-KILL", &pid]).status(); }
    assert!(ended, "worker {pid} outlived its session");
}
