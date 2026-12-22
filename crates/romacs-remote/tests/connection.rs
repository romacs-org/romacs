//! One connection to one agent: what a failed message costs it, and how it
//! ends. A `RemoteManager` would hide a lost connection by opening another,
//! so these hold a single `RemoteConn`, to the native agent over a socket
//! pair and to the Python one over a child's standard streams.
use std::io::Read;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};
use std::{fs, thread};

use romacs_remote::FALLBACK_PYTHON_AGENT;
use romacs_remote::client::conn::RemoteConn;
use romacs_remote::client::link::Link;
use romacs_remote::server::serve_stream;
use romacs_remote_proto::frame::MAX_FRAME_LEN;
use romacs_remote_proto::msg::{Request, Response, RpcError};

const TTL: Duration = Duration::from_secs(5);
/// Well under the 30 s a call waits for an answer that never comes.
const PROMPT: Duration = Duration::from_secs(10);

fn native() -> Arc<RemoteConn> {
    let (ours, theirs) = UnixStream::pair().expect("socket pair");
    let (reader, writer) = (theirs.try_clone().expect("clone"), theirs);
    thread::spawn(move || serve_stream(reader, writer, 1));
    let (reader, link) = (ours.try_clone().expect("clone"), Link::socket(&ours).expect("link"));
    RemoteConn::from_streams("native".into(), "pair".into(), reader, ours, link, TTL, Arc::new(|_| {})).expect("greeting")
}

fn python() -> Arc<RemoteConn> {
    let mut child = Command::new("python3")
        .args(["-u", "-c", FALLBACK_PYTHON_AGENT])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("python3");
    let (stdin, stdout) = (child.stdin.take().expect("stdin"), child.stdout.take().expect("stdout"));
    let link = Link::child(child);
    RemoteConn::from_streams("python".into(), "py3".into(), stdout, stdin, link, TTL, Arc::new(|_| {})).expect("greeting")
}

fn read_whole(conn: &RemoteConn, path: &Path) -> Result<Response, RpcError> {
    let path = path.to_string_lossy().into_owned();
    conn.call(Request::ReadFile { path, offset: 0, max_bytes: None, if_hash_differs: None })
}

/// One message over the limit, each way, fails its own call at once and
/// leaves the same connection answering.
fn oversized_messages_fail_alone(conn: &RemoteConn) {
    let dir = tempfile::tempdir().expect("tempdir");
    let big = dir.path().join("big");
    fs::File::create(&big).and_then(|f| f.set_len(MAX_FRAME_LEN as u64 + 1)).expect("sparse file");
    let start = Instant::now();
    assert!(read_whole(conn, &big).is_err(), "a reply over the limit");
    let write = Request::WriteFile {
        path: dir.path().join("new").to_string_lossy().into_owned(),
        data: vec![b'x'; MAX_FRAME_LEN + 1],
        offset: None,
        append: false,
        atomic: true,
        mode: None,
    };
    assert!(conn.call(write).is_err(), "a request over the limit");
    assert!(!dir.path().join("new").exists());
    assert_eq!(conn.call(Request::Ping), Ok(Response::Pong));
    assert!(conn.is_alive());
    assert!(start.elapsed() < PROMPT, "no call waited out its timeout");
}

#[test]
fn an_oversized_message_fails_only_its_own_call() {
    oversized_messages_fail_alone(&native());
}

#[test]
fn the_python_agent_refuses_an_oversized_reply_too() {
    oversized_messages_fail_alone(&python());
}

#[test]
fn closing_a_socket_connection_ends_the_agents_session() {
    let (ours, theirs) = UnixStream::pair().expect("socket pair");
    let mut watched = theirs.try_clone().expect("clone");
    let (reader, writer) = (theirs.try_clone().expect("clone"), theirs);
    let session = thread::spawn(move || serve_stream(reader, writer, 1));
    let (reader, link) = (ours.try_clone().expect("clone"), Link::socket(&ours).expect("link"));
    let conn =
        RemoteConn::from_streams("native".into(), "pair".into(), reader, ours, link, TTL, Arc::new(|_| {})).expect("greeting");
    conn.close();
    let end = Instant::now() + PROMPT;
    while !session.is_finished() {
        assert!(Instant::now() < end, "the agent still serves a closed connection");
        thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(watched.read(&mut [0]).ok(), Some(0), "the client's end is shut");
    assert!(!conn.is_alive());
    assert!(conn.call(Request::Ping).is_err());
}

#[test]
fn a_call_made_as_the_agent_dies_fails_at_once() {
    let (ours, theirs) = UnixStream::pair().expect("socket pair");
    let (reader, writer) = (theirs.try_clone().expect("clone"), theirs.try_clone().expect("clone"));
    thread::spawn(move || serve_stream(reader, writer, 1));
    let (reader, link) = (ours.try_clone().expect("clone"), Link::socket(&ours).expect("link"));
    let conn =
        RemoteConn::from_streams("native".into(), "pair".into(), reader, ours, link, TTL, Arc::new(|_| {})).expect("greeting");
    let start = Instant::now();
    thread::spawn(move || {
        thread::sleep(Duration::from_millis(100));
        let _ = theirs.shutdown(std::net::Shutdown::Both);
    });
    let sleep = Request::Exec {
        program: "sleep".into(),
        args: vec!["20".into()],
        cwd: "/".into(),
        env: Vec::new(),
        stdin: None,
        capture_stdout: false,
        capture_stderr: false,
    };
    assert!(conn.call(sleep).is_err());
    assert!(conn.call(Request::Ping).is_err());
    assert!(start.elapsed() < PROMPT);
}
