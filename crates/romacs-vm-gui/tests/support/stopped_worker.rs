//! The worker fixtures/stopped-retired-worker.el leaves: stopped, it takes
//! no bye and no SIGTERM, so not even its parent's death ends it.
use std::path::{Path, PathBuf};
use std::time::Duration;

pub fn fixture() -> PathBuf {
    romacs_infra::crate_root!().join("tests/fixtures/stopped-retired-worker.el")
}

/// The worker of the session run in ROOT, killed when this is dropped if it
/// is still stopped, however the test ends.
pub struct StoppedWorker<'a> { root: &'a Path }

impl<'a> StoppedWorker<'a> {
    pub fn guard(root: &'a Path) -> Self { Self { root } }

    /// The worker's pid, and its line in /proc while it is there.
    fn process(&self) -> Option<(String, String)> {
        let pid = std::fs::read_to_string(self.root.join("worker")).ok()?;
        let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).unwrap_or_default();
        Some((pid, stat))
    }

    /// Its session has ended: so must the worker.
    pub fn assert_ended(&self) {
        let ended = (0..100).any(|_| {
            std::thread::sleep(Duration::from_millis(20));
            let (_, stat) = self.process().expect("the stopped worker's pid");
            stat.is_empty() || stat.contains(") Z ")
        });
        assert!(ended, "the worker outlived its session: {:?}", self.process());
    }
}

impl Drop for StoppedWorker<'_> {
    fn drop(&mut self) {
        if let Some((pid, stat)) = self.process() && stat.contains(") T ") {
            let _ = std::process::Command::new("kill").args(["-KILL", &pid]).status();
        }
    }
}
