//! A compile process ends with the process that started it, and so does the
//! compile it waits for in turn: neither outlives a session that was killed.
#[path = "../../romacs-vm/tests/support/disk_tempdir.rs"]
mod disk_tempdir;
#[path = "support/compiled_store.rs"]
mod compiled_store;
use disk_tempdir::disk_tempdir;
use rustix::process::{Pid, Signal, kill_process};
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

/// Wait at most SECONDS until MET.
fn until(seconds: u64, met: impl Fn() -> bool) -> bool {
    let end = Instant::now() + Duration::from_secs(seconds);
    while Instant::now() < end {
        if met() { return true; }
        std::thread::sleep(Duration::from_millis(50));
    }
    met()
}

/// Whether the process PID, which started at START, still runs.
fn alive(&(pid, start): &(u32, u64)) -> bool { romacs_keeper::process::alive(pid, Some(start)) }

/// The process whose pid the file at PATH holds, once it does, and its start.
fn process(path: &Path) -> Option<(u32, u64)> {
    let pid = std::fs::read_to_string(path).ok()?.trim().parse().ok()?;
    Some((pid, romacs_keeper::process::start(pid)?))
}

/// Let the compiles in ROOT end, whose processes SEEN holds as far as they were
/// found, and wait until they have: ROOT is about to go, and the inner compile
/// waits for a file in it. One that goes on is killed.
fn release(root: &Path, seen: [Option<(u32, u64)>; 2]) {
    std::fs::write(root.join("release"), "").unwrap();
    let left = || ["outer", "inner"].into_iter().zip(seen)
        .filter_map(|(name, seen)| seen.or_else(|| process(&root.join(name))))
        .filter(alive).collect::<Vec<_>>();
    if until(30, || left().is_empty()) { return }
    for (pid, _) in left() {
        // Its start was compared just now, so the pid still names it.
        let _ = kill_process(Pid::from_raw(pid.cast_signed()).unwrap(), Signal::KILL);
    }
    until(10, || left().is_empty());
}

#[test]
fn a_nested_compile_ends_with_the_killed_session() {
    use std::os::unix::fs::DirBuilderExt;
    let temp = disk_tempdir("compile-parent-");
    let root = temp.path().to_path_buf();
    let (store, lib) = (root.join("store"), root.join("lib"));
    compiled_store::seed(&store);
    for dir in ["home", "tmp", "worlds-2"] {
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(store.join(dir)).unwrap();
    }
    std::fs::create_dir_all(&lib).unwrap();
    // The outer compile loads the inner file, whose own compile then waits
    // for the release, or five minutes.
    let inner = format!("(eval-when-compile (with-temp-file {:?} (princ (emacs-pid) (current-buffer)))
  (dotimes (_ 3000) (unless (file-exists-p {:?}) (sleep-for 0.1))))", root.join("inner"), root.join("release"));
    let outer = format!("(eval-when-compile (with-temp-file {:?} (princ (emacs-pid) (current-buffer))) (load {:?}))",
                        root.join("outer"), lib.join("t-parent-inner"));
    for (name, text) in [("t-parent-inner", inner), ("t-parent-outer", outer)] {
        std::fs::write(lib.join(format!("{name}.el")), format!(";;; -*- lexical-binding: t -*-\n{text}\n")).unwrap();
        // Where a compiled file lies beside it, a load asks the store.
        std::fs::write(lib.join(format!("{name}.elc")), "").unwrap();
    }
    let tree = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..").canonicalize().unwrap();
    // A shell stands for the session: the compile is its child.
    let mut session = Command::new("/bin/sh")
        .args(["-c", "ROMACS_COMPILE_PARENT=$$ \"$@\" & wait", "sh", env!("CARGO_BIN_EXE_romacs-vm-gui"), "--world-store"])
        .arg(store.join("worlds-2")).arg("--compile-lisp").arg(lib.join("t-parent-outer.el"))
        .env_clear().env("PATH", "/usr/bin:/bin").env("HOME", store.join("home")).env("TMPDIR", store.join("tmp"))
        .env("LANG", "C.UTF-8").env("ROMACS_RUNTIME_ROOT", tree).env("ROMACS_COMPILED_LISP", "on")
        .env("ROMACS_COMPILED_LISP_STORE", &store)
        .envs(std::env::var_os("LD_LIBRARY_PATH").map(|v| ("LD_LIBRARY_PATH", v)))
        .stdout(Stdio::null()).spawn().unwrap();
    until(240, || process(&root.join("inner")).is_some());
    let compiles = [process(&root.join("outer")), process(&root.join("inner"))];
    session.kill().unwrap();
    session.wait().unwrap();
    let ended = until(10, || !compiles.iter().flatten().any(alive));
    release(&root, compiles);
    let [Some(outer), Some(inner)] = compiles else { panic!("both compiles run: {compiles:?}") };
    assert_ne!(outer, inner, "a compile of its own");
    assert!(ended, "the compiles outlived the session: {compiles:?}");
}
