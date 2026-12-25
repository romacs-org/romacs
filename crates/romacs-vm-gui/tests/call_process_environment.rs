//! callproc.c `make_environment_block` and `emacs_spawn` in
//! a `--batch` session: a child sees each name's first `process-environment`
//! entry, a lone name hides the later definitions of its name and is left
//! out, and the child runs in a session of its own with no signal blocked
//! and SIGINT, SIGQUIT, SIGPIPE, SIGXFSZ and SIGPROF at their defaults,
//! whatever Romacs itself was started with.
#[path = "../../romacs-vm/tests/support/fast_tempdir.rs"]
mod fast_tempdir;
#[path = "support/installed.rs"]
mod installed;
use fast_tempdir::fast_tempdir;

const ENVIRONMENT: &str = r#"(let ((process-environment '("RA=1" "RB" "RA=2" "RB=3" "RC=4" "RC=5" "RD=" "PATH=/usr/bin:/bin")))
  (princ (with-temp-buffer (call-process "/usr/bin/env" nil t) (buffer-string))))"#;
const CHILD: &str = r#"(princ (with-temp-buffer
  (call-process "/bin/sh" nil t nil "-c" "grep -E '^Sig(Ign|Blk)' /proc/self/status; test \"$(ps -o sid= -p $$ | tr -d ' ')\" = $$ && echo own-session")
  (buffer-string)))"#;

/// Runs its arguments with every signal a child of Romacs must get back ignored.
const IGNORING: &str = r#"trap '' INT QUIT PIPE XFSZ PROF; exec "$@""#;
/// Those signals in a /proc/PID/status mask, where signal N is bit N - 1.
#[cfg(target_os = "linux")]
const RESET: u64 = 1 << 1 | 1 << 2 | 1 << 12 | 1 << 24 | 1 << 26;

fn romacs(source: &str) -> String {
    let temp = fast_tempdir("call-process-env-");
    let home = temp.path().to_path_buf();
    let output = std::process::Command::new("/bin/sh").args(["-c", IGNORING, "sh", installed::romacs(), "--batch", "--eval", source])
        .env("HOME", &home).output().unwrap();
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8(output.stdout).unwrap()
}

/// The lines of TEXT that name a test variable, sorted.
fn variables(text: &str) -> Vec<String> {
    let mut lines: Vec<String> = text.lines().filter(|l| l.starts_with('R') && l.as_bytes().get(2) == Some(&b'=')).map(str::to_owned).collect();
    lines.sort();
    lines
}

/// The mask on TEXT's NAME line, a line of /proc/PID/status.
#[cfg(target_os = "linux")]
fn mask(text: &str, name: &str) -> u64 {
    let line = text.lines().find_map(|l| l.strip_prefix(name)?.strip_prefix(':'));
    u64::from_str_radix(line.unwrap_or_else(|| panic!("no {name}: {text}")).trim(), 16).unwrap()
}

#[test]
fn a_child_sees_the_environment_and_session_it_is_given() {
    let ours = variables(&romacs(ENVIRONMENT));
    assert_eq!(ours, ["RA=1", "RC=4", "RD="]);
    let child = romacs(CHILD);
    assert!(child.contains("own-session"), "{child}");
    #[cfg(target_os = "linux")]
    assert_eq!((mask(&child, "SigBlk"), mask(&child, "SigIgn") & RESET), (0, 0), "{child}");
}
