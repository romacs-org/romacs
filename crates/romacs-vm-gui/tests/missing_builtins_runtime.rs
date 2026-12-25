//! GNU DEFUNs whose Romacs definitions need the whole runtime (Lisp ones
//! among them) or read what it loads, in `romacs-vm-gui -Q --batch' against
//! pinned GNU's `emacs -Q --batch': one form a line, each printed.
#[path = "../../romacs-vm/tests/support/fast_tempdir.rs"]
mod fast_tempdir;
#[path = "support/installed.rs"]
mod installed;
use fast_tempdir::fast_tempdir;
use std::process::Command;

/// `suspend-emacs` stops the process group, between its two hooks, as
/// keyboard.c does. No oracle: GNU reads its terminal's size here and has
/// none in batch.
#[test]
fn suspend_emacs_stops_between_its_hooks() {
    use std::os::unix::process::CommandExt;
    let temp = fast_tempdir("suspend-");
    let dir = temp.path().to_path_buf();
    let form = "(progn (add-hook 'suspend-hook (lambda () (princ \"before\\n\")))
                       (add-hook 'suspend-resume-hook (lambda () (princ \"after\\n\")))
                       (prin1 (suspend-emacs)))";
    let run = |binary: &str| {
        let child = Command::new(binary).args(["-Q", "--batch", "--eval", form]).current_dir(&dir).env("HOME", &dir)
            .stdout(std::process::Stdio::piped()).process_group(0).spawn().unwrap();
        let started = std::time::Instant::now();
        while !stopped(child.id()) {
            assert!(started.elapsed().as_secs() < 30, "{binary} did not stop");
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        assert!(Command::new("kill").args(["-CONT", &child.id().to_string()]).status().unwrap().success());
        let output = child.wait_with_output().unwrap();
        assert!(output.status.success());
        String::from_utf8(output.stdout).unwrap()
    };
    assert_eq!(run(installed::romacs()), "before\nafter\nnil");
}

/// Whether process PID is stopped, by its /proc state.
#[cfg(target_os = "linux")]
fn stopped(pid: u32) -> bool {
    std::fs::read_to_string(format!("/proc/{pid}/stat")).is_ok_and(|text| text.rsplit(") ").next().unwrap_or("").starts_with('T'))
}

/// Whether process PID is stopped, by ps(1)'s state: macOS has no /proc.
#[cfg(target_os = "macos")]
fn stopped(pid: u32) -> bool {
    Command::new("ps").args(["-o", "stat=", "-p", &pid.to_string()]).output()
        .is_ok_and(|out| String::from_utf8_lossy(&out.stdout).trim_start().starts_with('T'))
}
