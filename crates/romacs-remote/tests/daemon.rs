//! Starting the daemons: only in a directory that is the user's own, and
//! one for each socket.
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Barrier};
use std::thread;
use std::time::{Duration, Instant};

use romacs_remote::server::daemon::run_daemon;

/// `romacs-remote ARGS` with RUNTIME as its runtime directory.
fn remote(runtime: &Path, args: &[&str]) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_romacs-remote"));
    command.args(args).env("XDG_RUNTIME_DIR", runtime);
    command.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    command
}

/// Whether `child` ends by itself within LIMIT; it is dead on return.
fn ends(child: &mut Child, limit: Duration) -> bool {
    let start = Instant::now();
    while start.elapsed() < limit {
        if child.try_wait().unwrap().is_some() {
            return true;
        }
        thread::sleep(Duration::from_millis(20));
    }
    child.kill().unwrap();
    child.wait().unwrap();
    false
}

#[test]
fn no_token_goes_into_a_directory_open_to_others() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("romacs");
    fs::create_dir(&dir).unwrap();
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o777)).unwrap();
    let mut child = remote(tmp.path(), &["serve-tailscale", "--bind", "127.0.0.1"]).spawn().unwrap();
    let refused = ends(&mut child, Duration::from_secs(2));
    assert_eq!(fs::read_dir(&dir).unwrap().count(), 0, "nothing is written there");
    assert!(refused, "no listener is left behind");
}

/// How many of eight daemons started at one instant on one socket keep
/// running; the socket is there already, left by a daemon that died.
fn daemons_left_running() -> usize {
    let tmp = tempfile::tempdir().unwrap();
    fs::set_permissions(tmp.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let socket = tmp.path().join("remote.sock");
    drop(UnixListener::bind(&socket).unwrap());
    let together = Arc::new(Barrier::new(8));
    let daemons: Vec<_> = (0..8)
        .map(|_| {
            let (socket, together) = (socket.clone(), Arc::clone(&together));
            thread::spawn(move || {
                together.wait();
                let _ = run_daemon(&socket);
            })
        })
        .collect();
    let running = || daemons.iter().filter(|daemon| !daemon.is_finished()).count();
    let start = Instant::now();
    while running() > 1 && start.elapsed() < Duration::from_secs(2) {
        thread::sleep(Duration::from_millis(5));
    }
    while UnixStream::connect(&socket).is_err() {
        assert!(start.elapsed() < Duration::from_secs(10), "the one left is reached at the socket");
        thread::sleep(Duration::from_millis(5));
    }
    running()
}

#[test]
fn daemons_started_together_leave_one() {
    let left: Vec<usize> = (0..10).map(|_| daemons_left_running()).collect();
    assert_eq!(left, [1; 10], "daemons left running in each round");
}
