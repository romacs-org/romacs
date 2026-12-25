//! Exercise the real supervisor with a socket outside its session directory.
#![forbid(unsafe_code)]

use serde_json::{Value as Json, json};
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::fd::OwnedFd;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

const DEADLINE: Duration = Duration::from_secs(5);

struct Host {
    root: PathBuf,
    child: Child,
    errors: BufReader<UnixStream>,
}

impl Drop for Host {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = fs::remove_dir_all(&self.root);
    }
}

impl Host {
    fn start(name: &str) -> Self {
        let root = std::env::temp_dir().join(format!("rh-{name}-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let (errors, stderr) = UnixStream::pair().unwrap();
        errors.set_read_timeout(Some(DEADLINE)).unwrap();
        let child = Command::new(env!("CARGO_BIN_EXE_romacs-agent-host"))
            .arg("--dir")
            .arg(root.join("session"))
            .arg("--socket")
            .arg(root.join("s"))
            .args(["--ring", "--", "cat"])
            .stderr(Stdio::from(OwnedFd::from(stderr)))
            .spawn()
            .unwrap();
        Self {
            root,
            child,
            errors: BufReader::new(errors),
        }
    }

    fn attach(&mut self) -> BufReader<UnixStream> {
        let until = Instant::now() + DEADLINE;
        let mut socket = loop {
            match UnixStream::connect(self.root.join("s")) {
                Ok(stream) => break stream,
                Err(err) => {
                    assert!(
                        Instant::now() < until && self.child.try_wait().unwrap().is_none(),
                        "{err}"
                    );
                    std::thread::yield_now();
                }
            }
        };
        socket.set_read_timeout(Some(DEADLINE)).unwrap();
        writeln!(socket, "{}", json!({"attach":{"from":0}})).unwrap();
        let mut peer = BufReader::new(socket);
        assert_eq!(receive(&mut peer)["ring"], true);
        peer
    }

    fn expect_shutdown(&mut self, mut peer: BufReader<UnixStream>) {
        assert!(peer.fill_buf().unwrap().is_empty(), "sent an unkept record");
        let until = Instant::now() + DEADLINE;
        loop {
            if let Some(status) = self.child.try_wait().unwrap() {
                assert!(status.success(), "{status}");
                break;
            }
            assert!(
                Instant::now() < until,
                "supervisor still running after session removal"
            );
            std::thread::yield_now();
        }
        assert!(!self.root.join("session").try_exists().unwrap());
        assert!(!self.root.join("s").try_exists().unwrap());
    }

    fn fail_status(&mut self, peer: &mut BufReader<UnixStream>, line: &Json) {
        // ENOENT on the temporary file, with the session itself still present.
        std::os::unix::fs::symlink("missing/file", self.root.join("session/status.tmp")).unwrap();
        writeln!(peer.get_mut(), "{}", json!({"write":line.to_string()})).unwrap();
        let mut diagnostic = String::new();
        self.errors.read_line(&mut diagnostic).unwrap();
        assert!(diagnostic.contains("status.json"), "{diagnostic}");
    }
}

fn receive(peer: &mut BufReader<UnixStream>) -> Json {
    let mut line = String::new();
    peer.read_line(&mut line).unwrap();
    serde_json::from_str(&line).unwrap()
}

#[test]
fn removed_session_ends_supervisor_and_closes_socket() {
    let mut host = Host::start("idle");
    let peer = host.attach();
    fs::remove_dir_all(host.root.join("session")).unwrap();
    host.expect_shutdown(peer);
}

#[test]
fn removal_during_input_retry_never_sends_unkept_input() {
    let mut host = Host::start("input");
    let mut peer = host.attach();
    host.fail_status(&mut peer, &json!({"type":"user"}));
    // Remove the directory entry atomically so the retry never sees an
    // intact session with the obstruction already removed.
    fs::rename(host.root.join("session"), host.root.join("gone")).unwrap();
    host.expect_shutdown(peer);
}

#[test]
fn transient_status_failure_publishes_the_turn_once() {
    let mut host = Host::start("retry");
    let mut peer = host.attach();
    let result = json!({"type":"result","subtype":"success"});
    host.fail_status(&mut peer, &result);
    fs::remove_file(host.root.join("session/status.tmp")).unwrap();
    // The echo can race the written acknowledgement.
    let records = [receive(&mut peer), receive(&mut peer), receive(&mut peer)];
    assert_eq!(records[0]["in"], result);
    let output = records.iter().find(|r| r["out"] == result).unwrap();
    let status: Json =
        serde_json::from_slice(&fs::read(host.root.join("session/status.json")).unwrap()).unwrap();
    assert_eq!(status["doneSeq"], output["seq"]);
    assert_eq!(status["turns"], 1);
    fs::remove_dir_all(host.root.join("session")).unwrap();
    host.expect_shutdown(peer);
}
