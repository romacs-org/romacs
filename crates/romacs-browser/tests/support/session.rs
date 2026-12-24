//! The test's side of a helper: staged and spawned as a session does it,
//! and the control socket it is driven over.

use std::io::{Read, Write};
use std::os::fd::AsFd;
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use romacs_browser_proto::stage::{self, Runtime};
use romacs_browser_proto::{Ask, PageEvent, Push, Request, Viewport};
use romacs_record::{Decoder, Hello};

/// Bound on any one wait: CEF starts in about a second, and much later on a
/// loaded host.
pub(crate) const BOUND: Duration = Duration::from_mins(1);

pub(crate) fn helper() -> &'static Path { Path::new(env!("CARGO_BIN_EXE_romacs-browser")) }

/// A fresh directory for TEST under the target's scratch space, emptied of
/// the last run's.
pub(crate) fn scratch(test: &str) -> PathBuf {
    let dir = Path::new(env!("CARGO_TARGET_TMPDIR")).join("romacs-browser").join(test);
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("scratch directory");
    dir
}

/// Children spawned, and helpers staged, one at a time. The session's end
/// of a socket pair is inheritable only while its helper is being spawned,
/// so no other child keeps it open; and a helper being copied into its
/// staged directory is open for writing, so a child forked meanwhile holds
/// it open and its exec fails with ETXTBSY.
pub(crate) static SPAWN: Mutex<()> = Mutex::new(());

pub(crate) fn staged(runtime: &Runtime, root: &Path) -> PathBuf {
    let _guard = SPAWN.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    stage::stage(runtime, helper(), root).expect("staged").to_path_buf()
}

/// How a test starts the helper: headless by default.
#[derive(Default)]
pub(crate) struct Launch {
    /// Framed, with a frame socket the test plays the display on.
    pub(crate) frames: bool,
    /// The environment of a display to leave it beside, as a session on that
    /// display would; an empty value removes the name.
    pub(crate) display: Vec<(String, String)>,
    /// Chromium's own switches besides.
    pub(crate) switches: Vec<String>,
}

/// The helper staged in DIR, run on PROFILE with a control socket, headless,
/// in a process group of its own, away from any display.
pub(crate) fn spawn(dir: &Path, profile: &Path) -> (Child, Session) {
    let (child, session, _) = spawn_with(dir, profile, &Launch::default());
    (child, session)
}

/// The session's end of a new socket pair, and the helper's, inheritable
/// as a number. Call it holding [`SPAWN`].
fn inheritable_pair() -> (UnixStream, UnixStream, String) {
    let (ours, theirs) = UnixStream::pair().expect("socket pair");
    rustix::io::fcntl_setfd(theirs.as_fd(), rustix::io::FdFlags::empty()).expect("inheritable");
    let fd = std::os::fd::AsRawFd::as_raw_fd(&theirs).to_string();
    (ours, theirs, fd)
}

/// As [`spawn`], as LAUNCH says; and the test's end of the frame socket.
pub(crate) fn spawn_with(dir: &Path, profile: &Path, launch: &Launch) -> (Child, Session, Option<UnixStream>) {
    let guard = SPAWN.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let (ours, theirs, fd) = inheritable_pair();
    let mut command = Command::new(dir.join(stage::HELPER));
    // As a session starts a temporary profile (`helper_argv` in romacs-vm-gui).
    command.args(["--control-fd", &fd, "--disable-extensions", "--use-mock-keychain", "--profile"]).arg(profile).args(&launch.switches);
    for name in ["DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "XDG_SESSION_TYPE"] {
        command.env_remove(name);
    }
    for (name, value) in &launch.display {
        if value.is_empty() {
            command.env_remove(name);
        } else {
            command.env(name, value);
        }
    }
    let frames = launch.frames.then(inheritable_pair);
    match &frames {
        Some((_, _, frames_fd)) => command.args(["--frames-fd", frames_fd]),
        None => command.arg("--headless"),
    };
    let child = command.process_group(0).stdout(Stdio::null()).stderr(Stdio::piped()).spawn().expect("spawn the helper");
    // The helper's ends close here, before another child can inherit them.
    let display = frames.map(|(display, _, _)| display);
    drop((theirs, guard));
    (child, Session::new(ours), display)
}

/// The test's side of the control socket.
pub(crate) struct Session {
    stream: UnixStream,
    decoder: Decoder,
    seq: u64,
}

impl Session {
    pub(crate) fn new(stream: UnixStream) -> Self {
        let mut bytes = Vec::new();
        Hello { epoch: 0, pid: std::process::id(), classes: vec![romacs_browser_proto::control_class()] }.record().encode_into(&mut bytes);
        let mut session = Self { stream, decoder: Decoder::default(), seq: 0 };
        // The loader may already have exited. Let the test check its status.
        if let Err(error) = session.stream.write_all(&bytes) {
            assert_eq!(error.kind(), std::io::ErrorKind::BrokenPipe, "send the hello: {error}");
        }
        session
    }

    pub(crate) fn send(&mut self, request: &Request) {
        let (kind, payload) = request.encode();
        self.seq += 1;
        let mut bytes = Vec::new();
        romacs_record::record::encode(self.seq, romacs_browser_proto::CLASS, kind, &payload, &mut bytes);
        self.stream.write_all(&bytes).expect("send a request");
    }

    /// The next record, the helper's hello included; `None` at EOF.
    pub(crate) fn record(&mut self, deadline: Instant) -> Option<romacs_record::Record> {
        let mut buffer = [0u8; 16 << 10];
        loop {
            if let Some(record) = self.decoder.pop().expect("well-formed records") {
                return Some(record);
            }
            let left = deadline.checked_duration_since(Instant::now()).expect("the helper answered within the bound");
            self.stream.set_read_timeout(Some(left)).expect("timeout");
            match self.stream.read(&mut buffer) {
                Ok(0) => return None,
                Ok(count) => self.decoder.push(&buffer[..count]),
                Err(error) => panic!("reading the control socket: {error}"),
            }
        }
    }

    /// The value of EXPRESSION, evaluated in page 1 as call REQUEST; `None`
    /// if it failed (a page between documents, say) or the helper is gone.
    pub(crate) fn evaluate(&mut self, request: u64, expression: &str) -> Option<serde_json::Value> {
        let params = serde_json::json!({ "expression": expression, "returnByValue": true, "userGesture": true }).to_string();
        self.send(&Request::Call { page: 1, request, method: "Runtime.evaluate".into(), params });
        let deadline = Instant::now() + BOUND;
        loop {
            let record = self.record(deadline)?;
            let Ok(Some(Push::Reply { request: answered, ok, result })) = Push::decode(record.kind, &record.payload) else { continue };
            if answered == request {
                if !ok {
                    return None;
                }
                return serde_json::from_str::<serde_json::Value>(&result).ok().map(|value| value["result"]["value"].clone());
            }
        }
    }

    /// A frame can arrive before we read the previous navigation's end.
    pub(crate) fn wait_for_load(&mut self, page: u64, load: u32) {
        let end = self.until(&format!("page {page} load {load}"), |push| {
            matches!(push, Push::Event { page: p, load: n, .. } if (*p, *n) == (page, load))
        });
        assert!(matches!(end, Push::Event { event: PageEvent::LoadFinished, .. }), "{end:?}");
    }

    /// Pushes until one that FOUND accepts, which is returned.
    pub(crate) fn until(&mut self, what: &str, mut found: impl FnMut(&Push) -> bool) -> Push {
        let deadline = Instant::now() + BOUND;
        loop {
            let record = self.record(deadline).unwrap_or_else(|| panic!("the helper closed the socket waiting for {what}"));
            if record.class != romacs_browser_proto::CLASS {
                assert!(Hello::read(&record).is_ok(), "a record of another class: {record:?}");
                continue;
            }
            let push = Push::decode(record.kind, &record.payload).expect("a push").expect("a known push");
            println!("push {push:?}");
            if found(&push) {
                return push;
            }
        }
    }
}

/// CHILD's status, within the bound; its stderr when it ends.
pub(crate) fn wait(child: &mut Child) -> (Option<i32>, String) {
    let deadline = Instant::now() + BOUND;
    let status = loop {
        if let Some(status) = child.try_wait().expect("wait") {
            break status;
        }
        assert!(Instant::now() < deadline, "the helper did not end within {BOUND:?}");
        std::thread::sleep(Duration::from_millis(20));
    };
    let mut stderr = String::new();
    child.stderr.take().map(|mut pipe| pipe.read_to_string(&mut stderr));
    (status.code(), stderr)
}

pub(crate) fn fixture(dir: &Path, name: &str, title: &str) -> String {
    let path = dir.join(name);
    std::fs::write(&path, format!("<!doctype html><title>{title}</title><p>{title}</p>")).expect("fixture");
    format!("file://{}", path.display())
}

pub(crate) fn viewport() -> Viewport { Viewport { width: 800, height: 600, scale: 1.0 } }

/// Page 1 of a fresh helper in DIR, open at a document with BODY, loaded.
pub(crate) fn page_with(dir: &Path, runtime: &Runtime, body: &str) -> (Child, Session) {
    page_launched(dir, runtime, body, &Launch::default())
}

/// As [`page_with`], its helper started as LAUNCH says.
pub(crate) fn page_launched(dir: &Path, runtime: &Runtime, body: &str, launch: &Launch) -> (Child, Session) {
    let staged = staged(runtime, &dir.join("staged"));
    let (child, mut session, _) = spawn_with(&staged, &dir.join("profile"), launch);
    session.until("Ready", |push| matches!(push, Push::Ready { .. }));
    let path = dir.join("page.html");
    std::fs::write(&path, format!("<!doctype html><title>Asks</title>{body}")).expect("fixture");
    session.send(&Request::Open { page: 1, url: format!("file://{}", path.display()), viewport: viewport(), hidden: false, load: 1 });
    session.wait_for_load(1, 1);
    (child, session)
}

pub(crate) fn evaluate_call(session: &mut Session, request: u64, expression: &str) { evaluate_on(session, 1, request, expression); }

/// Evaluate EXPRESSION in PAGE as call REQUEST, as a user's gesture.
pub(crate) fn evaluate_on(session: &mut Session, page: u64, request: u64, expression: &str) {
    let params = serde_json::json!({ "expression": expression, "returnByValue": true, "userGesture": true }).to_string();
    session.send(&Request::Call { page, request, method: "Runtime.evaluate".into(), params });
}

/// The value of call REQUEST, which must succeed.
pub(crate) fn value_of(session: &mut Session, request: u64) -> serde_json::Value {
    let Push::Reply { ok, result, .. } = session.until("the reply", |push| matches!(push, Push::Reply { request: r, .. } if *r == request)) else { unreachable!() };
    assert!(ok, "{result}");
    serde_json::from_str::<serde_json::Value>(&result).expect("JSON")["result"]["value"].clone()
}

/// The next prompt of page 1: its id and what it asks.
pub(crate) fn next_prompt(session: &mut Session) -> (u64, Ask) {
    let Push::Prompt { prompt, ask, .. } = session.until("a prompt", |push| matches!(push, Push::Prompt { page: 1, .. })) else { unreachable!() };
    (prompt, ask)
}

/// EXPRESSION's value as call REQUEST, its one prompt answered OK with VALUES;
/// what the prompt asked, and the value.
pub(crate) fn answered(session: &mut Session, request: u64, expression: &str, ok: bool, values: &[&str]) -> (Ask, serde_json::Value) {
    evaluate_call(session, request, expression);
    let (prompt, ask) = next_prompt(session);
    session.send(&Request::PromptReply { prompt, ok, values: values.iter().map(|v| (*v).to_owned()).collect() });
    let Push::Reply { ok, result, .. } = session.until("the reply", |push| matches!(push, Push::Reply { request: r, .. } if *r == request)) else { unreachable!() };
    assert!(ok, "{result}");
    let value: serde_json::Value = serde_json::from_str(&result).expect("JSON");
    (ask, value["result"]["value"].clone())
}

pub(crate) fn shut(mut child: Child, mut session: Session) {
    session.send(&Request::Shutdown);
    let (code, stderr) = wait(&mut child);
    assert_eq!(code, Some(0), "{stderr}");
}
