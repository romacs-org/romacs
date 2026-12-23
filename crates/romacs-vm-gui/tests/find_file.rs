#[test]
fn find_file_live_observer_controls() {
    let output = std::process::Command::new("python3")
        .args(["-m", "unittest", "-v", "test_find_file_live"])
        .current_dir(std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("harness"))
        .env("PYTHONDONTWRITEBYTECODE", "1")
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success() && stderr.contains("Ran 4 tests") && !stderr.contains("skipped"),
        "FIND_FILE_OBSERVER_CONTROLS: {}{}",
        String::from_utf8_lossy(&output.stdout),
        stderr
    );
}
