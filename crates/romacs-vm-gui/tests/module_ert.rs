//! The Lisp test runner's own suite (`tools/tests/test_module_ert.py`) on the
//! editor Cargo just built: `tools/test-ert` selects, runs and reports ERT
//! suites, and a host that fails, hangs or lies is never a pass.
//! The suite reads `/proc`.
#![cfg(target_os = "linux")]
use std::path::Path;
use std::process::Command;

#[test]
fn the_module_ert_runner_passes_its_suite() {
    let home = Path::new(env!("CARGO_TARGET_TMPDIR")).join("module-ert-home");
    std::fs::create_dir_all(&home).unwrap();
    let output = Command::new("python3")
        .args(["-B", "-m", "unittest", "test_module_ert"])
        .current_dir(Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tools/tests"))
        .env("ROMACS_TEST_BINARY", env!("CARGO_BIN_EXE_romacs-vm-gui"))
        .env("HOME", &home)
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&output.stderr);
    let ran = stderr.lines().any(|line| line.starts_with("Ran ") && !line.starts_with("Ran 0 "));
    assert!(
        output.status.success() && ran && stderr.trim_end().ends_with("\nOK"),
        "MODULE_ERT: {}{stderr}",
        String::from_utf8_lossy(&output.stdout)
    );
}
