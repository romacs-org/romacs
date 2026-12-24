//! A daemon gives way to another: one at a time has the index, and what it
//! took is answered.  Each runs as the process editors start.

use romacs_mail::client::MailClient;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::{Child, Command};
use std::time::{Duration, Instant};
use tempfile::TempDir;

const PROGRAM: &str = env!("CARGO_BIN_EXE_romacs-mail");

struct Home {
    dir: TempDir,
    daemons: Vec<Child>,
}

impl Home {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        std::fs::create_dir_all(dir.path().join("Mail/Inbox/cur")).expect("maildir");
        Self { dir, daemons: Vec::new() }
    }

    fn at(&self, name: &str) -> PathBuf {
        self.dir.path().join(name)
    }

    fn command(&self, args: &[&str]) -> Command {
        let mut command = Command::new(PROGRAM);
        command
            .args(args)
            .env("HOME", self.dir.path())
            .env("PASSWORD_STORE_DIR", self.at("no-passwords"))
            .env("XDG_RUNTIME_DIR", self.dir.path())
            .env("XDG_DATA_HOME", self.dir.path())
            .env("ROMACS_MAIL_ALLOW_RCPT", "allowed@example.org");
        command
    }

    /// Start a daemon, as an editor does that finds none: nobody reads what
    /// it prints.  Its place here.
    fn serve(&mut self) -> usize {
        let mut daemon = self.command(&["serve"]).stderr(std::process::Stdio::piped()).spawn().expect("serve");
        drop(daemon.stderr.take());
        self.daemons.push(daemon);
        self.daemons.len() - 1
    }

    fn connect(&self) -> MailClient {
        let socket = self.at("romacs/services/mail.sock");
        within("a daemon answers", || MailClient::connect(&socket).ok())
    }

    fn runs(&mut self, daemon: usize) -> bool {
        self.daemons[daemon].try_wait().expect("status").is_none()
    }
}

impl Drop for Home {
    fn drop(&mut self) {
        for daemon in &mut self.daemons {
            let _ = daemon.kill();
            let _ = daemon.wait();
        }
    }
}

fn within<T>(what: &str, mut done: impl FnMut() -> Option<T>) -> T {
    let end = Instant::now() + Duration::from_secs(20);
    loop {
        if let Some(value) = done() {
            return value;
        }
        assert!(Instant::now() < end, "never: {what}");
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn a_client_of_the_same_program_keeps_the_daemon() {
    let mut home = Home::new();
    let daemon = home.serve();
    let mut client = home.connect();
    for program in [PROGRAM, "/no/such/program"] {
        assert_eq!(client.call("client", &json!({"program": program})).expect("client"), json!({"retiring": false}));
    }
    assert!(client.call("status", &json!({})).is_ok());
    assert!(home.runs(daemon));
}

#[test]
fn an_installed_program_replaces_the_one_that_runs() {
    let mut home = Home::new();
    let installed = home.at("romacs-mail");
    std::fs::write(&installed, "another file").expect("install");
    let old = home.serve();
    let mut client = home.connect();
    assert_eq!(client.call("client", &json!({"program": installed})).expect("client"), json!({"retiring": true}));
    within("the old one ends", || (!home.runs(old)).then_some(()));
    let new = home.serve();
    home.connect().call("status", &json!({})).expect("status");
    assert!(home.runs(new));
}

#[test]
fn a_second_daemon_leaves_the_first_alone() {
    let mut home = Home::new();
    let first = home.serve();
    let mut client = home.connect();
    let second = home.serve();
    within("the second ends", || (!home.runs(second)).then_some(()));
    assert!(client.call("status", &json!({})).is_ok());
    assert!(home.runs(first));
}

/// The index as a build from before names left it, held so that its upgrade
/// cannot go on until this is dropped.
fn held_index_of_before(home: &mut Home) -> rusqlite::Connection {
    std::fs::write(home.at("Mail/Inbox/cur/1:2,"), "Message-ID: <one@x>\r\nFrom: ann@example.org\r\n\r\nText\r\n").expect("deliver");
    let first = home.serve();
    let mut client = home.connect();
    client.call("configure", &json!({"root": home.at("Mail")})).expect("configure");
    within("the mail is read", || (client.call("count", &json!({"query": "*"})).expect("count")["count"] == 1).then_some(()));
    assert!(home.command(&["stop"]).output().expect("stop").status.success());
    within("it ends", || (!home.runs(first)).then_some(()));
    let held = rusqlite::Connection::open(home.at("romacs/mail/index.sqlite")).expect("open");
    held.execute_batch("UPDATE messages SET name = NULL; BEGIN IMMEDIATE").expect("hold");
    held
}

fn unnamed(index: &rusqlite::Connection) -> i64 {
    index.query_row("SELECT COUNT(*) FROM messages WHERE name IS NULL", [], |r| r.get(0)).expect("count")
}

/// Whoever comes meanwhile is told, and answered when it is done.
#[test]
fn an_upgrade_is_told_and_waited_for() {
    let mut home = Home::new();
    let held = held_index_of_before(&mut home);
    let daemon = home.serve();
    let socket = home.at("romacs/services/mail.sock");
    for _ in 0..2 {
        let mut stream = BufReader::new(within("its socket is there", || UnixStream::connect(&socket).ok()));
        let mut line = String::new();
        stream.read_line(&mut line).expect("read");
        assert_eq!(serde_json::from_str::<Value>(&line).expect("json")["method"], "upgrading");
    }
    let second = home.serve();
    within("no second one stays", || (!home.runs(second)).then_some(()));
    let mut asked = home.command(&["count", "*"]).stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::piped()).spawn().expect("count");
    // Only once it is told is it one that waits.
    let mut told = String::new();
    BufReader::new(asked.stderr.take().expect("stderr")).read_line(&mut told).expect("told");
    assert!(told.contains("being upgraded"), "{told}");
    assert_eq!(unnamed(&held), 1);
    held.execute_batch("ROLLBACK").expect("let go");
    let output = asked.wait_with_output().expect("answer");
    assert!(output.status.success(), "{output:?}");
    assert_eq!(unnamed(&held), 0);
    assert!(home.runs(daemon));
}

/// It ends, says why, and leaves the index as it was.
#[test]
fn an_upgrade_that_fails_is_told() {
    let mut home = Home::new();
    let held = held_index_of_before(&mut home);
    let daemon = home.serve();
    let socket = home.at("romacs/services/mail.sock");
    let mut stream = within("its socket is there", || UnixStream::connect(&socket).ok());
    let mut said = String::new();
    stream.read_to_string(&mut said).expect("read");
    let last: Value = serde_json::from_str(said.lines().last().expect("a line")).expect("json");
    assert_eq!((&last["method"], &last["params"]["op"]), (&json!("error"), &json!("index upgrade")));
    assert!(last["params"]["message"].as_str().expect("message").contains("The index is whole"));
    within("it ends", || (!home.runs(daemon)).then_some(()));
    assert_eq!(unnamed(&held), 1);
    assert!(!socket.exists());
}

/// Sends `spool` through the server at `port`; the request is not waited for.
fn ask_to_send(home: &Home, port: u16) -> BufReader<UnixStream> {
    let account = json!({"name": "Me", "address": "me@example.org", "maildir": "Me",
        "smtp": {"host": "127.0.0.1", "port": port, "user": "me", "tls": "starttls"}});
    std::fs::write(home.at(".netrc"), format!("machine 127.0.0.1 login me port {port} password dummy\n")).expect("netrc");
    let mut client = home.connect();
    client.call("client", &json!({})).expect("client");
    client.call("configure", &json!({"root": home.at("Mail"), "accounts": [account]})).expect("configure");
    let spool = home.at("spool.eml");
    std::fs::write(&spool, "From: me@example.org\nTo: allowed@example.org\nSubject: S\n\nHi\n").expect("spool");
    let mut stream = UnixStream::connect(home.at("romacs/services/mail.sock")).expect("connect");
    let send = json!({"jsonrpc": "2.0", "id": 7, "method": "send", "params": {"path": spool, "from": "me@example.org"}});
    writeln!(stream, "{send}").expect("ask");
    BufReader::new(stream)
}

fn answer(stream: &mut BufReader<UnixStream>, id: u64) -> Value {
    loop {
        let mut line = String::new();
        assert_ne!(stream.read_line(&mut line).expect("read"), 0, "closed with no answer");
        let message: Value = serde_json::from_str(&line).expect("json");
        if message["id"] == id {
            return message;
        }
    }
}

/// The server takes the message's connection and holds it, as a slow one
/// does, while the daemon is replaced.
#[test]
fn a_message_being_sent_is_answered_before_the_next_daemon_starts() {
    let mut home = Home::new();
    let server = TcpListener::bind("127.0.0.1:0").expect("sink");
    let old = home.serve();
    let mut sending = ask_to_send(&home, server.local_addr().expect("address").port());
    server.set_nonblocking(true).expect("poll");
    let (mut mail, _) = within("the send begins", || server.accept().ok());

    let mut other = home.connect();
    assert_eq!(other.call("client", &json!({"retire": true})).expect("client"), json!({"retiring": true}));
    within("it takes no more", || other.call("status", &json!({})).err());
    let new = home.serve();
    std::thread::sleep(Duration::from_millis(300));
    assert!(home.runs(old) && home.runs(new), "the new one waits for the old one");
    assert!(MailClient::connect(&home.at("romacs/services/mail.sock")).is_err(), "neither serves");

    mail.write_all(b"554 not today\r\n").expect("refuse");
    let reply = answer(&mut sending, 7);
    assert!(reply["error"]["message"].as_str().is_some_and(|m| m.contains("554")), "{reply}");
    assert_eq!(sending.read(&mut [0; 1]).expect("read"), 0, "then it closes");
    within("the old one ends", || (!home.runs(old)).then_some(()));
    home.connect().call("status", &json!({})).expect("the new one serves");
    assert!(home.runs(new));
    assert!(server.accept().is_err(), "sent once");
}

/// Requests written before it closed are all answered, in number.
#[test]
fn requests_it_has_are_answered_as_it_goes() {
    let mut home = Home::new();
    home.serve();
    home.connect();
    let mut stream = UnixStream::connect(home.at("romacs/services/mail.sock")).expect("connect");
    let mut lines: String = (1..=50).map(|id| json!({"id": id, "method": "tags", "params": {}}).to_string() + "\n").collect();
    lines += &(json!({"id": 51, "method": "client", "params": {"retire": true}}).to_string() + "\n");
    lines += &(json!({"id": 52, "method": "status", "params": {}}).to_string() + "\n");
    stream.write_all(lines.as_bytes()).expect("ask");
    let mut stream = BufReader::new(stream);
    for id in 1..=52 {
        assert!(answer(&mut stream, id)["result"].is_object(), "{id}");
    }
}

#[test]
fn stop_ends_the_daemon_at_its_socket() {
    let mut home = Home::new();
    let status = home.command(&["stop"]).output().expect("stop").status;
    assert!(!status.success(), "none runs");
    let daemon = home.serve();
    home.connect();
    assert!(home.command(&["stop"]).output().expect("stop").status.success());
    within("it ends", || (!home.runs(daemon)).then_some(()));
    // Also one whose socket is not where this command's would be.
    let daemon = home.serve();
    home.connect();
    let socket = home.at("romacs/services/mail.sock");
    let stopped = home.command(&["stop", "--socket", &socket.to_string_lossy()]).env("XDG_RUNTIME_DIR", home.at("none")).output().expect("stop");
    assert!(stopped.status.success(), "{stopped:?}");
    within("it ends", || (!home.runs(daemon)).then_some(()));
}

/// What an earlier daemon took out of a mail is still open somewhere, and
/// the next one deals out its numbers anew.
#[test]
fn a_file_taken_out_of_a_mail_stays_as_it_is() {
    let mut home = Home::new();
    let mut taken = Vec::new();
    for who in ["ann", "eve"] {
        let mail = home.at("Mail/Inbox/cur/1:2,");
        std::fs::write(&mail, format!(
            "Message-ID: <{who}@example.org>\r\nFrom: {who}@example.org\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=B\r\n\r\n--B\r\nContent-Type: text/plain\r\n\r\n{}\r\n--B\r\nContent-Type: text/x-mine\r\nContent-Disposition: attachment; filename=\"a.txt\"\r\n\r\nof {who}\r\n--B--\r\n",
            format!("Text of {who}.\r\n").repeat(20_000)
        )).expect("deliver");
        let daemon = home.serve();
        let mut client = home.connect();
        client.call("configure", &json!({"root": home.at("Mail")})).expect("configure");
        let name = json!({"message": format!("{who}@example.org")});
        let shown = within("it is indexed", || client.call("show", &name).ok());
        let part = client.call("part", &json!({"message": name["message"], "part": 1})).expect("part");
        for path in [&shown["messages"][0]["body_file"], &part["path"]] {
            let path = PathBuf::from(path.as_str().expect("a file"));
            taken.push((std::fs::read(&path).expect("read"), path));
        }
        drop(client);
        home.daemons[daemon].kill().expect("end");
        within("it ends", || (!home.runs(daemon)).then_some(()));
        for name in ["index.sqlite", "index.sqlite-wal", "index.sqlite-shm"] {
            let _ = std::fs::remove_file(home.at("romacs/mail").join(name));
        }
    }
    for (bytes, path) in taken {
        assert!(std::fs::read(&path).expect("still there") == bytes, "{} is another mail's now", path.display());
    }
}
