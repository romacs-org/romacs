//! lisp/session/romacs-usage-log.el's ERT tests (fixtures/usage-log-test.el) in
//! Romacs's `--batch` session: every test runs and passes.
#[path = "../../romacs-vm/tests/support/disk_tempdir.rs"]
mod disk_tempdir;
#[path = "support/installed.rs"]
mod installed;
use disk_tempdir::disk_tempdir;
use std::process::Command;

fn run(binary: &str, dir: &std::path::Path) -> (Option<i32>, String) {
    let root = concat!(env!("CARGO_MANIFEST_DIR"), "/../..");
    let output = Command::new(binary)
        .args(["-Q", "--batch", "-l", &format!("{root}/lisp/session/romacs-usage-log.el"),
               "-l", concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/usage-log-test.el"),
               "-f", "ert-run-tests-batch-and-exit"])
        .current_dir(dir).env("HOME", dir).env("TMPDIR", dir).env("XDG_CACHE_HOME", dir.join("cache"))
        .env_remove("ROMACS_USAGE_LOG").output().unwrap();
    let text = String::from_utf8_lossy(&output.stdout).into_owned() + &String::from_utf8_lossy(&output.stderr);
    let summary = text.lines().find(|line| line.starts_with("Ran ")).unwrap_or("no ERT summary").to_owned();
    // "Ran N tests, N results as expected, 0 unexpected (DATE, SECONDS)"
    (output.status.code(), summary.split(" (").next().unwrap().to_owned())
}

#[test]
fn usage_log_tests_pass() {
    let temp = disk_tempdir("usage-log-");
    let dir = temp.path().to_path_buf();
    let actual = run(installed::romacs(), &dir);
    assert_eq!(actual, (Some(0), "Ran 11 tests, 11 results as expected, 0 unexpected".to_owned()));
}
