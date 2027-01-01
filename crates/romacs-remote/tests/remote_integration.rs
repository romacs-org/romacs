//! End-to-end integration tests for `romacs-remote`:
//! 1. Native Rust server via `mock` transport (files, cache, inotify, exec, PTY)
//! 2. Zero-dependency Python 3 fallback agent over real pipes
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

use romacs_remote::FALLBACK_PYTHON_AGENT;
use romacs_remote::client::{Launch, RemoteManager};
use romacs_remote::client::conn::RemoteConn;
use romacs_remote::client::link::Link;
use romacs_remote_proto::msg::{Request, Response};
use romacs_remote_proto::path::parse_remote_path;

fn launch(program: &str, args: &[&str], pty: Option<(u16, u16)>) -> Launch {
    let args = args.iter().map(|&arg| arg.to_owned()).collect();
    Launch { program: program.into(), args, cwd: String::new(), env: Vec::new(), pty, separate_stderr: false }
}

#[test]
fn mock_native_fs_cache_exec_and_pty_roundtrip() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let root = tmp.path();
    fs::create_dir_all(root.join(".git")).expect("mkdir .git");
    fs::write(root.join("hello.txt"), b"hello romacs remote\n").expect("write");

    let mgr = RemoteManager::default();
    let base = format!("/mock:local:{}", root.display());
    let file_remote = parse_remote_path(&format!("{base}/hello.txt")).expect("parse file");
    let dir_remote = parse_remote_path(&base).expect("parse dir");

    // 1. Compound open_probe (stat + truename + access + git root in 1 RPC)
    let probe = mgr.open_probe(&file_remote, true, &mut || false).expect("open_probe");
    assert!(probe.attr.is_some());
    assert!(probe.readable);
    assert!(probe.writable);
    assert_eq!(probe.vc_kind.as_deref(), Some("Git"));
    assert!(probe.vc_root.as_deref().is_some());

    // 2. ReadDir with attrs + cache population + inotify watch
    let listing = mgr.read_dir(&dir_remote, true, &mut || false).expect("read_dir");
    assert!(listing.entries.iter().any(|e| e.name == "hello.txt"));
    // macOS's agent has no file watcher (`server/watch_none.rs`).
    assert_eq!(listing.watched, cfg!(target_os = "linux"), "a native Linux agent enables the inotify cache watch");

    // Cache hit for stat
    let stat = mgr.stat(&file_remote, false, &mut || false).expect("cached stat").expect("exists");
    assert_eq!(stat.size, 20);
    let summary = mgr.summaries();
    assert_eq!(summary.len(), 1);
    assert!(summary[0].cache_hits >= 1);

    // 3. ReadFile & atomic WriteFile
    let (bytes, total, _, _) = mgr.read_file(&file_remote, 0, None, &mut || false).expect("read_file");
    assert_eq!(bytes, b"hello romacs remote\n");
    assert_eq!(total, 20);

    let out_remote = parse_remote_path(&format!("{base}/written.txt")).expect("parse out");
    let (written, attr) = mgr
        .write_file(&out_remote, b"atomic content".to_vec(), None, false, true, Some(0o644), &mut || false)
        .expect("write_file");
    assert_eq!(written, 14);
    assert_eq!(attr.expect("written attr").size, 14);
    assert_eq!(fs::read(root.join("written.txt")).expect("read back"), b"atomic content");

    // 4. Synchronous Exec
    let exec = mgr
        .exec_sync(&dir_remote, "echo".into(), vec!["fast-rpc".into()], vec![], None, true, true, &mut || false)
        .expect("exec");
    assert_eq!(exec.exit_code, Some(0));
    assert_eq!(exec.stdout, b"fast-rpc\n");

    // 5. Multiplexed async process over local pipe bridge
    let bridge = mgr
        .spawn_process(&dir_remote, launch("cat", &[], None), &mut || false)
        .expect("spawn cat");
    {
        let mut stdin_f = File::from(bridge.stdin_write);
        stdin_f.write_all(b"multiplexed-data\n").expect("write stdin");
    }
    let mut stdout_f = File::from(bridge.stdout_read);
    let mut got = String::new();
    stdout_f.read_to_string(&mut got).expect("read stdout");
    assert_eq!(got, "multiplexed-data\n");

    // 6. Multiplexed PTY process
    let pty_bridge = mgr
        .spawn_process(&dir_remote, launch("/bin/sh", &["-c", "stty size; echo PTY_OK"], Some((120, 40))), &mut || false)
        .expect("spawn pty");
    assert!(pty_bridge.tty_name.is_some());
    drop(pty_bridge.stdin_write);
    let mut pty_out = String::new();
    File::from(pty_bridge.stdout_read).read_to_string(&mut pty_out).expect("read pty");
    assert!(pty_out.contains("40 120"), "expected PTY winsize 40 120 in {pty_out:?}");
    assert!(pty_out.contains("PTY_OK"), "expected PTY_OK in {pty_out:?}");

    // 7. Native remote grep
    let matches = mgr.grep(&dir_remote, "romacs remote".into(), false, 10, &mut || false).expect("grep");
    assert_eq!(matches.len(), 1);
    assert_eq!(matches[0].line, 1);

    // 8. Push invalidation via external modification on disk: only an
    // agent with a watcher pushes one.
    if !cfg!(target_os = "linux") {
        return;
    }
    fs::write(root.join("hello.txt"), b"externally updated content!\n").expect("external write");
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let s = mgr.stat(&file_remote, false, &mut || false).expect("stat").expect("exists");
        if s.size == 28 {
            break;
        }
        assert!(Instant::now() < deadline, "inotify push invalidation did not arrive in time");
        std::thread::sleep(Duration::from_millis(25));
    }
}

#[test]
fn python3_fallback_agent_speaks_identical_protocol() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let root = tmp.path();
    fs::write(root.join("sample.bin"), (0u8..=255).collect::<Vec<_>>()).expect("write bin");

    let mut child = Command::new("python3")
        .args(["-u", "-c", FALLBACK_PYTHON_AGENT])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .expect("spawn python3");
    let stdin = child.stdin.take().expect("stdin");
    let stdout = child.stdout.take().expect("stdout");

    let conn = RemoteConn::from_streams(
        "py3-test".into(),
        "py3".into(),
        stdout,
        stdin,
        Link::child(child),
        Duration::from_secs(5),
        Arc::new(|_| {}),
    )
    .expect("handshake with python3 agent");
    assert_eq!(conn.hello.backend, "python3-fallback");

    // Binary file integrity through JSON+base64+zlib codec
    let resp = conn
        .call(Request::ReadFile {
            path: root.join("sample.bin").to_string_lossy().into_owned(),
            offset: 0,
            max_bytes: None,
            if_hash_differs: None,
        })
        .expect("read bin");
    match resp {
        Response::FileData { data, total_size, .. } => {
            assert_eq!(total_size, 256);
            assert_eq!(data, (0u8..=255).collect::<Vec<_>>());
        }
        other => panic!("unexpected response: {other:?}"),
    }

    let link = root.join("link");
    let other = root.join("other");
    fs::hard_link(root.join("sample.bin"), &other).unwrap();
    std::os::unix::fs::symlink("sample.bin", &link).unwrap();
    let response = conn.call(Request::WriteFile {
        path: link.to_string_lossy().into_owned(),
        data: b"saved".to_vec(),
        offset: None,
        append: false,
        atomic: true,
        mode: None,
    }).unwrap();
    assert!(matches!(response, Response::WriteOk { written: 5, .. }));
    assert!(link.is_symlink());
    assert_eq!(fs::canonicalize(&link).unwrap(), fs::canonicalize(root.join("sample.bin")).unwrap());
    assert_eq!(fs::read(&link).unwrap(), b"saved");
    assert_eq!(std::os::unix::fs::MetadataExt::nlink(&fs::metadata(&link).unwrap()), 2);
    assert_eq!(fs::read(other).unwrap(), b"saved");

    // Exec via python3 agent
    let exec = conn
        .call(Request::Exec {
            program: "echo".into(),
            args: vec!["py3-ok".into()],
            cwd: root.to_string_lossy().into_owned(),
            env: vec![],
            stdin: None,
            capture_stdout: true,
            capture_stderr: true,
        })
        .expect("exec");
    match exec {
        Response::Exec(res) => {
            assert_eq!(res.exit_code, Some(0));
            assert_eq!(res.stdout, b"py3-ok\n");
        }
        other => panic!("unexpected exec: {other:?}"),
    }

    check_three_streams(&conn, root);
    conn.close();
}

fn check_three_streams(conn: &RemoteConn, root: &std::path::Path) {
    // Each pipe must drain while the other two are still in use.
    let bytes = (0u8..=255).cycle().take(3 * 1024 * 1024).collect::<Vec<_>>();
    let script = "import sys
while data := sys.stdin.buffer.read(16384):
    sys.stdout.buffer.write(data)
    sys.stderr.buffer.write(data.translate(bytes(range(255, -1, -1))))";
    let reply = conn
        .call(Request::Exec {
            program: "python3".into(),
            args: vec!["-c".into(), script.into()],
            cwd: root.to_string_lossy().into_owned(),
            env: vec![],
            stdin: Some(bytes.clone()),
            capture_stdout: true,
            capture_stderr: true,
        })
        .expect("three streams");
    let Response::Exec(result) = reply else { panic!("expected exec reply") };
    assert_eq!(result.exit_code, Some(0));
    assert!(result.stdout == bytes);
    assert!(result.stderr.iter().copied().eq(bytes.into_iter().map(|byte| !byte)));
}

fn python_agent() -> Arc<RemoteConn> {
    let mut child = Command::new("python3")
        .args(["-u", "-c", FALLBACK_PYTHON_AGENT])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("python3");
    let (stdin, stdout) = (child.stdin.take().expect("stdin"), child.stdout.take().expect("stdout"));
    let link = Link::child(child);
    RemoteConn::from_streams("py3".into(), "py3".into(), stdout, stdin, link, Duration::ZERO, Arc::new(|_| {})).expect("greeting")
}

/// What either agent finds of NEEDLE under ROOT: the native one's, then the
/// Python one's. A walk has no order between files.
fn found_by_both(root: &Path, needle: &str, limit: u32) -> [Vec<(String, u32, u32)>; 2] {
    let remote = parse_remote_path(&format!("/mock:grep:{}", root.display())).expect("remote name");
    let native = RemoteManager::default().grep(&remote, needle.into(), false, limit, &mut || false).expect("native grep");
    let agent = python_agent();
    let ask = Request::Grep { root: remote.localname, pattern: needle.into(), case_insensitive: false, max_matches: limit };
    let Response::GrepMatches(python) = agent.call(ask).expect("python grep") else { panic!("no matches") };
    agent.close();
    [native, python].map(|found| {
        let mut found: Vec<_> = found.into_iter().map(|one| (one.path, one.line, one.column)).collect();
        found.sort_by(|a, b| a.0.cmp(&b.0));
        found
    })
}

#[test]
fn a_search_reads_text_up_to_its_limit_and_no_binary_file() {
    const NEEDLE: &str = "βελόνα";
    let dir = tempfile::tempdir().expect("tempdir");
    let after = |before: &[u8]| [before, NEEDLE.as_bytes()].concat();
    let long = 4 * 1024 * 1024 - NEEDLE.len() - 1;
    let long = |more: usize| after(&[&vec![b'x'; long + more][..], b"\n"].concat());
    for (name, holds) in [
        ("empty", Vec::new()),
        ("short", after(b"")),
        ("nul-first", after(b"\0")),
        ("nul-at-511", after(&[&[b'x'; 511][..], b"\0\n"].concat())),
        ("nul-at-512", after(&[&[b'x'; 512][..], b"\0\n"].concat())),
        ("across-512", after(&[b'x'; 511])),
        ("not-utf-8", after(&[&[b'x'; 600][..], b"\xff\n"].concat())),
        ("most", long(0)),
        ("too-long", long(1)),
    ] {
        fs::write(dir.path().join(name), holds).expect("write");
    }
    let [native, python] = found_by_both(dir.path(), NEEDLE, 99);
    let at = |name: &str, line, column| (name.to_owned(), line, column);
    let text = [at("across-512", 1, 512), at("most", 2, 1), at("nul-at-512", 2, 1), at("short", 1, 1)];
    assert_eq!(native, text);
    // It leaves out what is no text, and so finds the rest.
    assert_eq!(python, [&text[..2], &[at("not-utf-8", 2, 1)], &text[2..]].concat());
}

#[test]
fn a_search_tells_the_first_matches_of_a_file_in_order() {
    let dir = tempfile::tempdir().expect("tempdir");
    fs::write(dir.path().join("f"), "needle\n\n needle\nneedle\n").expect("write");
    let first = vec![("f".to_owned(), 1, 1), ("f".to_owned(), 3, 2)];
    assert_eq!(found_by_both(dir.path(), "needle", 2), [first.clone(), first]);
}

/// The twin of `a_file_is_read_as_far_as_it_is_searched` in `server/fs.rs`:
/// files that grew or shrank since they were measured, read in small pieces.
#[test]
fn the_python_agent_reads_a_file_as_far_as_it_searches_it() {
    let script = r#"
import io, sys
agent = {"__name__": "agent"}
exec(sys.argv[1], agent)
class Dribble(io.BytesIO):
    def read(self, n):
        return super().read(min(n, 1 + self.tell() // 2))
MOST = 4 * 1024 * 1024
x = b"x"
for held, found, cost in [
    (b"", True, 0), (x * 700, True, 700), (x * MOST, True, MOST),
    (b"\0" + x * 2000, False, 1), (x * 511 + b"\0" + x * 2000, False, 512),
    (x * 512 + b"\0" + x * 2000, True, 2513),
]:
    f = Dribble(held)
    got = agent["_read_text"](f)
    assert (got == held if found else got is None), (len(held), got and len(got))
    assert f.tell() == cost, (len(held), f.tell())
f = Dribble(x * (2 * MOST))
assert agent["_read_text"](f) is None
assert f.tell() == MOST + 1, f.tell()
"#;
    // With `-I` no `PYTHONOPTIMIZE` drops what it asserts.
    let out = Command::new("python3").args(["-I", "-c", script, FALLBACK_PYTHON_AGENT]).output().expect("python3");
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
}
