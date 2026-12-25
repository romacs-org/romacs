//! GNU's `emacs_wd` keeps a symlinked PWD's spelling when PWD names the same
//! directory as "." (glibc `get_current_dir_name`), and expand-file-name
//! joins a relative or empty HOME to it (fileio.c `get_homedir`). The
//! VM starts in the real directory with PWD naming it through a symlink.
use std::path::Path;
use std::process::Command;

/// The same from the romacs-vm binary.
fn romacs(cwd: &Path, pwd: &Path, expression: &str) -> String {
    let request = format!("{}\n", serde_json::json!({ "source": format!("(prin1-to-string {expression})") }));
    let mut child = Command::new(env!("CARGO_BIN_EXE_romacs-vm"));
    child.arg("--eval-stream").current_dir(cwd).env("PWD", pwd)
        .stdin(std::process::Stdio::piped()).stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::piped());
    let mut child = child.spawn().unwrap();
    std::io::Write::write_all(child.stdin.as_mut().unwrap(), request.as_bytes()).unwrap();
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    let reply: serde_json::Value = serde_json::from_slice(output.stdout.split(|&b| b == b'\n').next().unwrap()).unwrap();
    reply["result"]["value"].as_str().unwrap_or_else(|| panic!("{reply}")).to_owned()
}

/// `emacs_wd` is the startup pathname: renaming the directory afterwards does
/// not change it. A directory spelled with a leading `(` is unreachable.
#[test]
fn startup_directory_is_taken_at_startup_and_unreachable_is_rejected() {
    let base = std::env::temp_dir().join(format!("rt-startup-snapshot-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let real = base.join("real");
    std::fs::create_dir_all(&real).unwrap();
    let moved = base.join("moved");
    let rename = format!(r#"(progn (rename-file {:?} {:?}) (let ((process-environment (cons "HOME=rel" process-environment))) (expand-file-name "~/y")))"#, real.to_str().unwrap(), moved.to_str().unwrap());
    let actual = romacs(&real, &real, &rename);
    std::fs::rename(&moved, &real).unwrap();
    assert!(actual.contains("/real/rel/y"), "the startup pathname: {actual}");
    std::os::unix::fs::symlink(".", real.join("(unreachable)")).unwrap();
    let unreachable = r#"(condition-case e (let ((process-environment (cons "HOME=rel" process-environment))) (expand-file-name "~/y")) (error e))"#;
    let pwd = Path::new("(unreachable)");
    let actual = romacs(&real, pwd, unreachable);
    let _ = std::fs::remove_dir_all(&base);
    assert!(actual.contains("relative to unknown directory"), "{actual}");
}

const EXPRESSION: &str = r#"(list (let ((process-environment (cons "HOME=" process-environment))) (list (expand-file-name "~/x") (expand-file-name "~"))) (let ((process-environment (cons "HOME=rel/h" process-environment))) (expand-file-name "~/y")))"#;

#[test]
fn relative_home_joins_the_startup_directory_spelled_as_pwd() {
    let base = std::env::temp_dir().join(format!("rt-startup-directory-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let real = base.join("real");
    std::fs::create_dir_all(&real).unwrap();
    let alias = base.join("alias");
    std::os::unix::fs::symlink(&real, &alias).unwrap();
    let request = format!("{}\n", serde_json::json!({ "source": format!("(prin1-to-string {EXPRESSION})") }));
    let mut child = Command::new(env!("CARGO_BIN_EXE_romacs-vm"));
    child.arg("--eval-stream").current_dir(&real).env("PWD", &alias)
        .stdin(std::process::Stdio::piped()).stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::piped());
    let mut child = child.spawn().unwrap();
    std::io::Write::write_all(child.stdin.as_mut().unwrap(), request.as_bytes()).unwrap();
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    let reply: serde_json::Value = serde_json::from_slice(output.stdout.split(|&b| b == b'\n').next().unwrap()).unwrap();
    let actual = reply["result"]["value"].as_str().unwrap_or_else(|| panic!("{reply}")).to_owned();
    let _ = std::fs::remove_dir_all(&base);
    assert!(actual.contains("/alias/"), "the PWD spelling: {actual}");
}
