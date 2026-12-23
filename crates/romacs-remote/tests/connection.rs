//! One connection to one agent: what a failed message costs it, and how it
//! ends. A `RemoteManager` would hide a lost connection by opening another,
//! so these hold a single `RemoteConn`, to the native agent over a socket
//! pair and to the Python one over a child's standard streams.
use std::io::{Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};
use std::{fs, thread};

use romacs_remote::FALLBACK_PYTHON_AGENT;
use romacs_remote::client::conn::{MAYBE_DONE, RemoteConn};
use romacs_remote::client::link::Link;
use romacs_remote::client::{Exit, Launch, RemoteProcess};
use romacs_remote::server::serve_stream;
use romacs_remote_proto::frame::{MAX_FRAME_LEN, read_frame, read_handshake, write_frame, write_handshake};
use romacs_remote_proto::msg::{ErrorCode, Event, Frame, PROC_WINDOW, Request, Response, RpcError};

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
    let (stdout, stdin, child) = python_streams();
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

fn launch(program: &str, args: &[&str]) -> Launch {
    let args = args.iter().map(|&arg| arg.to_owned()).collect();
    Launch { program: program.into(), args, cwd: "/".into(), env: Vec::new(), pty: None, separate_stderr: false }
}

fn exit_of(process: &RemoteProcess) -> Exit {
    let end = Instant::now() + PROMPT;
    loop {
        if let Some(exit) = process.exit() {
            return exit;
        }
        assert!(Instant::now() < end, "the process never ended");
        thread::sleep(Duration::from_millis(5));
    }
}

/// A process whose output nobody reads delays no call, and none of its
/// output is lost once somebody does. BSD seq prints a million as 1e+06, so
/// the count stops short of it.
fn unread_output_delays_nobody(conn: &Arc<RemoteConn>) {
    let bridge = conn.spawn_process(launch("seq", &["1", "999999"]), &mut || false).expect("seq");
    thread::sleep(Duration::from_millis(300));
    let start = Instant::now();
    assert_eq!(conn.call(Request::Ping), Ok(Response::Pong));
    assert!(start.elapsed() < PROMPT);
    assert_eq!(bridge.process.exit(), None, "its output is still to come");
    let mut text = String::new();
    fs::File::from(bridge.stdout_read).read_to_string(&mut text).expect("output");
    assert!(text.lines().map(|line| line.parse().ok()).eq((1..=999_999).map(Some)), "each line once, in order");
    assert_eq!(bridge.process.exit(), Some(Exit::Code(0)));
}

/// A process that reads no input delays no call, and a signal reaches it.
fn unread_input_delays_nobody(conn: &Arc<RemoteConn>) {
    let bridge = conn.spawn_process(launch("sleep", &["100"]), &mut || false).expect("sleep");
    let mut stdin = fs::File::from(bridge.stdin_write);
    let writer = thread::spawn(move || while stdin.write_all(&vec![b'x'; 64 * 1024]).is_ok() {});
    thread::sleep(Duration::from_millis(300));
    assert_eq!(conn.call(Request::Ping), Ok(Response::Pong));
    assert!(!writer.is_finished(), "the input waits instead of being dropped");
    bridge.process.signal(9).expect("signal");
    assert_eq!(exit_of(&bridge.process), Exit::Signal(9));
    writer.join().expect("a dead process closes its input");
}

/// More than both windows, there and back.
fn input_and_output_beyond_their_windows_arrive_whole(conn: &Arc<RemoteConn>) {
    let sent: Vec<u8> = (0..=250).cycle().take(3 * PROC_WINDOW).collect();
    let bridge = conn.spawn_process(launch("cat", &[]), &mut || false).expect("cat");
    let (mut stdin, input) = (fs::File::from(bridge.stdin_write), sent.clone());
    thread::spawn(move || stdin.write_all(&input));
    let mut got = Vec::new();
    fs::File::from(bridge.stdout_read).read_to_end(&mut got).expect("output");
    assert!(got == sent, "{} of {} bytes", got.len(), sent.len());
    assert_eq!(bridge.process.exit(), Some(Exit::Code(0)));
}

#[test]
fn a_process_holds_up_only_itself() {
    let conn = native();
    unread_output_delays_nobody(&conn);
    unread_input_delays_nobody(&conn);
    input_and_output_beyond_their_windows_arrive_whole(&conn);
}

#[test]
fn a_process_of_the_python_agent_holds_up_only_itself() {
    let conn = python();
    unread_output_delays_nobody(&conn);
    unread_input_delays_nobody(&conn);
    input_and_output_beyond_their_windows_arrive_whole(&conn);
}

/// Each connection counts its calls from 1, so only the connection tells an
/// old one from a new.
#[test]
fn a_lost_connection_fails_its_processes_and_spares_later_ones() {
    let (first, second) = (native(), native());
    let old = first.spawn_process(launch("cat", &[]), &mut || false).expect("cat");
    first.close();
    let mut text = String::new();
    fs::File::from(old.stdout_read).read_to_string(&mut text).expect("end of file");
    assert_eq!(old.process.exit(), Some(Exit::Lost));
    let new = second.spawn_process(launch("cat", &[]), &mut || false).expect("cat");
    assert!(old.process.signal(9).is_err());
    fs::File::from(new.stdin_write).write_all(b"alive").expect("input");
    fs::File::from(new.stdout_read).read_to_string(&mut text).expect("output");
    assert_eq!(text, "alive");
    assert_eq!(new.process.exit(), Some(Exit::Code(0)));
}

/// Whether process PID, which wrote its number to FILE, has ended.
fn ended(file: &Path) -> bool {
    let pid = fs::read_to_string(file).expect("pid");
    !Command::new("kill").args(["-0", pid.trim()]).stderr(Stdio::null()).status().expect("kill").success()
}

fn soon(what: &str, mut holds: impl FnMut() -> bool) {
    let end = Instant::now() + PROMPT;
    while !holds() {
        assert!(Instant::now() < end, "{what}");
        thread::sleep(Duration::from_millis(10));
    }
}

/// A call its caller quits ends at once, and what it ran ends too.
fn a_quit_ends_the_command(conn: &RemoteConn) {
    let dir = tempfile::tempdir().expect("tempdir");
    let file = dir.path().join("pid");
    let command = Request::Exec {
        program: "sh".into(),
        args: vec!["-c".into(), "echo $$ > pid; exec sleep 60".into()],
        cwd: dir.path().to_string_lossy().into_owned(),
        env: Vec::new(),
        stdin: None,
        capture_stdout: true,
        capture_stderr: true,
    };
    let started = || fs::read_to_string(&file).is_ok_and(|pid| pid.ends_with('\n'));
    let answer = conn.ask(command, &mut || started());
    assert_eq!(answer.map_err(|e| e.code), Err(ErrorCode::Cancelled));
    soon("the command outlives its caller", || ended(&file));
    assert_eq!(conn.call(Request::Ping), Ok(Response::Pong));
}

#[test]
fn a_quit_ends_the_command_on_either_agent() {
    a_quit_ends_the_command(&native());
    a_quit_ends_the_command(&python());
}

/// Only the host knows whether a change that got no answer was made.
#[test]
fn an_unanswered_change_says_that_it_may_be_done() {
    let dir = tempfile::tempdir().expect("tempdir");
    // Nobody opens the other end of either, so the agent never gets them open.
    let [read, write] = ["read", "write"].map(|name| {
        let fifo = dir.path().join(name);
        assert!(Command::new("mkfifo").arg(&fifo).status().expect("mkfifo").success());
        fifo.to_string_lossy().into_owned()
    });
    let read = Request::ReadFile { path: read, offset: 0, max_bytes: None, if_hash_differs: None };
    let write = Request::WriteFile { path: write, data: vec![b'x'], offset: None, append: false, atomic: false, mode: None };
    let conn = native();
    let says = |op: Request, quit: bool| {
        let error = conn.ask_within(op, Duration::from_millis(50), &mut || quit).expect_err("no answer");
        error.message.ends_with(MAYBE_DONE)
    };
    assert!(says(write.clone(), false) && says(write, true));
    assert!(!says(read, false));
}

/// The client gave up on a spawn whose answer was already on its way, and
/// takes none of the output that fills the process's window.
fn a_process_nobody_knows_is_killed(mut reader: impl Read + Send + 'static, mut writer: impl Write) {
    let (_, codec) = read_handshake(&mut reader).expect("greeting");
    write_handshake(&mut writer, codec).expect("greeting");
    let Launch { program, args, cwd, env, pty, separate_stderr } = launch("yes", &[]);
    let spawn = Request::ProcSpawn { program, args, cwd, env, pty, separate_stderr };
    write_frame(&mut writer, &Frame::Request { id: 5, op: spawn }, codec).expect("spawn");
    writer.flush().expect("flush");
    let mut unread = 0;
    while unread < PROC_WINDOW {
        if let Frame::Event(Event::ProcOutput { proc_id: 5, data, .. }) = read_frame(&mut reader, codec).expect("frame") {
            unread += data.len();
        }
    }
    write_frame(&mut writer, &Frame::Cancel { id: 5 }, codec).expect("cancel");
    writer.flush().expect("flush");
    let (done, exit) = std::sync::mpsc::channel();
    thread::spawn(move || {
        while let Ok(frame) = read_frame(&mut reader, codec) {
            if let Frame::Event(Event::ProcExit { proc_id: 5, signal, .. }) = frame {
                let _ = done.send(signal);
            }
        }
    });
    assert_eq!(exit.recv_timeout(PROMPT), Ok(Some(9)));
}

/// The streams of a native agent.
fn native_streams() -> (UnixStream, UnixStream) {
    let (ours, theirs) = UnixStream::pair().expect("socket pair");
    let reader = theirs.try_clone().expect("clone");
    thread::spawn(move || serve_stream(reader, theirs, 1));
    (ours.try_clone().expect("clone"), ours)
}

/// The streams of a Python agent, and the agent.
fn python_streams() -> (ChildStdout, ChildStdin, Child) {
    let mut child = Command::new("python3")
        .args(["-u", "-c", FALLBACK_PYTHON_AGENT])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("python3");
    (child.stdout.take().expect("stdout"), child.stdin.take().expect("stdin"), child)
}

#[test]
fn a_process_nobody_knows_is_killed_on_either_agent() {
    let (reader, writer) = native_streams();
    a_process_nobody_knows_is_killed(reader, writer);
    let (reader, writer, mut child) = python_streams();
    a_process_nobody_knows_is_killed(reader, writer);
    child.wait().expect("the agent ends with its input");
}

/// What runs for a client ends once its streams do.
fn a_lost_client_ends_its_commands(mut reader: impl Read, mut writer: impl Write) {
    let (_, codec) = read_handshake(&mut reader).expect("greeting");
    write_handshake(&mut writer, codec).expect("greeting");
    let dir = tempfile::tempdir().expect("tempdir");
    let cwd = dir.path().to_string_lossy().into_owned();
    let sleep = |file: &str| launch("sh", &["-c", &format!("echo $$ > {file}; exec sleep 60")]);
    let Launch { program, args, env, pty, separate_stderr, .. } = sleep("spawned");
    let spawn = Request::ProcSpawn { program, args, cwd: cwd.clone(), env, pty, separate_stderr };
    let Launch { program, args, env, .. } = sleep("called");
    let call = Request::Exec { program, args, cwd, env, stdin: None, capture_stdout: true, capture_stderr: true };
    for (id, op) in [(5, spawn), (6, call)] {
        write_frame(&mut writer, &Frame::Request { id, op }, codec).expect("request");
    }
    writer.flush().expect("flush");
    let files = ["spawned", "called"].map(|name| dir.path().join(name));
    for file in &files {
        soon("the command starts", || fs::read_to_string(file).is_ok_and(|pid| pid.ends_with('\n')));
    }
    drop((reader, writer));
    for file in &files {
        soon("the command outlives its client", || ended(file));
    }
}

#[test]
fn a_lost_client_ends_its_commands_on_either_agent() {
    let (reader, writer) = native_streams();
    a_lost_client_ends_its_commands(reader, writer);
    let (reader, writer, mut child) = python_streams();
    a_lost_client_ends_its_commands(reader, writer);
    child.wait().expect("the agent ends with its input");
}

/// What a visit and a save ask of the files in DIR, answered by CONN.
fn a_visit_is_answered(conn: &RemoteConn, dir: &Path) {
    let name = |file: &str| dir.join(file).to_string_lossy().into_owned();
    let access = |file: &str| match conn.call(Request::Access { path: name(file), mode: 2 }) {
        Ok(Response::Bool(writable)) => writable,
        other => panic!("access: {other:?}"),
    };
    let mode = |file: &str| match conn.call(Request::Stat { path: name(file), follow_links: true }) {
        Ok(Response::Stat { attr, .. }) => attr.map(|attr| attr.mode & 0o7777),
        other => panic!("stat: {other:?}"),
    };
    let write = |file: &str| {
        let (path, data) = (name(file), b"new".to_vec());
        conn.call(Request::WriteFile { path, data, offset: None, append: false, atomic: true, mode: None })
    };
    assert_eq!(["mine", "locked", "missing", "none/f", "mine/f"].map(mode), [Some(0o640), Some(0o444), None, None, None]);
    assert!(access("mine") && !access("missing") && !access("none"));
    // Root may write what nobody has the permission to.
    assert_eq!(access("locked"), rustix::process::geteuid().is_root());
    let refused = |answer: Result<Response, RpcError>| answer.expect_err("refused").code;
    let reads = ["missing", "none/f", "mine/f"].map(|file| refused(read_whole(conn, &dir.join(file))));
    assert_eq!(reads, [ErrorCode::NotFound, ErrorCode::NotFound, ErrorCode::NotDirectory]);
    assert_eq!(["none/f", "mine/f"].map(|file| refused(write(file))), [ErrorCode::NotFound, ErrorCode::NotDirectory]);
    assert!(matches!(write("missing"), Ok(Response::WriteOk { written: 3, attr: Some(_) })));
    fs::remove_file(dir.join("missing")).expect("the save made it");
    // Writing to a file clears the bits that run it as its owner or group.
    for kept in [0o4755, 0o2755, 0o6711, 0o640] {
        fs::set_permissions(dir.join("mine"), fs::Permissions::from_mode(kept)).expect("chmod");
        write("mine").expect("saved");
        assert_eq!(mode("mine"), Some(kept), "a save keeps the mode {kept:o}");
    }
}

#[test]
fn a_visit_is_answered_alike_by_either_agent() {
    let dir = tempfile::tempdir().expect("tempdir");
    for (file, mode) in [("mine", 0o640), ("locked", 0o444)] {
        fs::write(dir.path().join(file), "text").expect("write");
        fs::set_permissions(dir.path().join(file), fs::Permissions::from_mode(mode)).expect("chmod");
    }
    for conn in [native(), python()] {
        a_visit_is_answered(&conn, dir.path());
        conn.close();
    }
}

/// A copy onto the same file, by whichever name, is refused and spares it.
fn a_copy_onto_itself_is_refused(conn: &RemoteConn, dir: &Path) {
    let name = |file: &str| dir.join(file).to_string_lossy().into_owned();
    for to in ["file", "symbolic", "hard"] {
        let copy = Request::Copy { from: name("file"), to: name(to), replace: true, preserve_time: false };
        assert_eq!(conn.call(copy).map_err(|e| e.code), Err(ErrorCode::Io), "{to}");
        assert_eq!(fs::read_to_string(dir.join("file")).expect("read"), "text", "{to}");
    }
}

#[test]
fn a_copy_onto_itself_is_refused_by_either_agent() {
    let dir = tempfile::tempdir().expect("tempdir");
    fs::write(dir.path().join("file"), "text").expect("write");
    std::os::unix::fs::symlink("file", dir.path().join("symbolic")).expect("symlink");
    fs::hard_link(dir.path().join("file"), dir.path().join("hard")).expect("link");
    for conn in [native(), python()] {
        a_copy_onto_itself_is_refused(&conn, dir.path());
        conn.close();
    }
}

/// A search opens files alone: nobody would write to the FIFO it met.
#[test]
fn a_search_passes_over_a_fifo_on_either_agent() {
    let dir = tempfile::tempdir().expect("tempdir");
    fs::write(dir.path().join("file"), "a needle\n").expect("write");
    assert!(Command::new("mkfifo").arg(dir.path().join("fifo")).status().expect("mkfifo").success());
    let root = dir.path().to_string_lossy().into_owned();
    let search = Request::Grep { root, pattern: "needle".into(), case_insensitive: false, max_matches: 10 };
    for conn in [native(), python()] {
        let answer = conn.ask_within(search.clone(), PROMPT, &mut || false);
        let Ok(Response::GrepMatches(found)) = answer else { panic!("{answer:?}") };
        assert_eq!(found.iter().map(|at| at.path.as_str()).collect::<Vec<_>>(), ["file"]);
        conn.close();
    }
}
