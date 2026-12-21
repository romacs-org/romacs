//! A compile process ends with the process that started it, and so does the
//! compile it waits for in turn: neither outlives a session that was killed.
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

/// The pid the file at PATH holds, once it does.
fn pid(path: &Path) -> Option<u32> { std::fs::read_to_string(path).ok()?.trim().parse().ok() }

#[test]
fn a_nested_compile_ends_with_the_killed_session() {
    use std::os::unix::fs::DirBuilderExt;
    let root = std::env::temp_dir().canonicalize().unwrap().join(format!("romacs-compile-parent-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let (store, lib) = (root.join("store"), root.join("lib"));
    for dir in ["home", "tmp", "worlds"] {
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(store.join(dir)).unwrap();
    }
    std::fs::create_dir_all(&lib).unwrap();
    // The outer compile loads the inner file, whose own compile then waits.
    let inner = format!("(eval-when-compile (with-temp-file {:?} (princ (emacs-pid) (current-buffer))) (sleep-for 300))", root.join("inner"));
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
        .arg(store.join("worlds")).arg("--compile-lisp").arg(lib.join("t-parent-outer.el"))
        .env_clear().env("PATH", "/usr/bin:/bin").env("HOME", store.join("home")).env("TMPDIR", store.join("tmp"))
        .env("LANG", "C.UTF-8").env("ROMACS_RUNTIME_ROOT", tree).env("ROMACS_COMPILED_LISP", "on")
        .env("ROMACS_COMPILED_LISP_STORE", &store)
        .envs(std::env::var_os("LD_LIBRARY_PATH").map(|v| ("LD_LIBRARY_PATH", v)))
        .stdout(Stdio::null()).spawn().unwrap();
    let started = until(240, || pid(&root.join("inner")).is_some());
    let compiles = [pid(&root.join("outer")), pid(&root.join("inner"))];
    session.kill().unwrap();
    session.wait().unwrap();
    assert!(started, "the inner compile runs: {compiles:?}");
    let [Some(outer), Some(inner)] = compiles else { panic!("{compiles:?}") };
    assert_ne!(outer, inner, "a compile of its own");
    let ended = until(10, || ![outer, inner].iter().any(|&pid| romacs_vm::host::process_alive(pid, None)));
    for pid in [outer, inner] {
        if !ended { let _ = romacs_vm::host::kill(pid.cast_signed(), libc::SIGKILL); }
    }
    assert!(ended, "the compiles outlived the session: {outer} {inner}");
    let _ = std::fs::remove_dir_all(&root);
}
