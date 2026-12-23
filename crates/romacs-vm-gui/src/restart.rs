//! `romacs --restart-supervise PLAN`: a restart's supervisor, run outside
//! the session it restarts (lisp/session/restart/warm-restart.el `romacs-restart`).
//! The old session wrote its image and the PLAN, a JSON file, and is
//! ending. The supervisor waits for it to end (a PLAN gone by then was
//! taken back: that session goes on, and is left alone), starts the target build
//! as the same server, through that build's own client, restoring the
//! image, then asks the new session, over its socket, until it is the
//! target (its executable), shows a window, has run its init, its restore
//! has not failed, and it answers within a second twice in a row (its
//! restore goes on behind the progress bar), or a deadline passes. A
//! target that fails is asked what it is running (its inspect endpoint, the
//! reply kept beside the record), stopped, and the old build started again
//! with the image kept for it, judged the same way. It ends no process but
//! those it started: where another session serves the name by then (one
//! restarted again, or a launcher's), it stands down. Every phase is written to the plan's record,
//! each change in what a starting session still lacks among them (`-waiting`), a
//! JSON file the session that serves reads back (`romacs_restart_status`),
//! and the serving session is told the verdict (`romacs-restart-verdict`).
mod unit;
use serde_json::{Value as Json, json};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// The form a session answers about itself: what the checks read. Plain
/// Lisp every build has, so an older build being rolled back to answers it.
const HEALTH: &str = r#"(json-serialize
  (list :pid (emacs-pid)
        :exe (expand-file-name invocation-name invocation-directory)
        :init (if after-init-time t :false)
        :window (if (seq-some (lambda (f) (and (frame-visible-p f) (display-graphic-p f))) (frame-list)) t :false)
        :restore (let ((step (and (boundp 'romacs-progress-state) (alist-get 'restore romacs-progress-state))))
                   (cond (step (symbol-name (plist-get step :status)))
                         ((bound-and-true-p warm-restart-last-report)
                          (if (plist-get warm-restart-last-report :error) "failed" "done"))
                         (t "pending")))
        :restoreError (or (plist-get (bound-and-true-p warm-restart-last-report) :error) :null)
        :agents (let ((step (and (boundp 'romacs-progress-state) (alist-get 'agents romacs-progress-state))))
                  (if step (symbol-name (plist-get step :status)) :null))))"#;

/// One side of a restart: the build that starts, and how.
#[derive(Clone, Debug, PartialEq)]
struct Side {
    exe: PathBuf,
    flags: Vec<String>,
    set: Vec<(String, String)>,
    unset: Vec<String>,
}

#[derive(Debug, PartialEq)]
struct Plan {
    server: String,
    image: PathBuf,
    keep: PathBuf,
    record: PathBuf,
    old_pid: u32,
    target: Side,
    old: Side,
    exit: Duration,
    start: Duration,
    ready: Duration,
}

fn side(json: &Json) -> Option<Side> {
    let strings = |key: &str| -> Vec<String> {
        json[key].as_array().map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_owned)).collect()).unwrap_or_default()
    };
    Some(Side {
        exe: PathBuf::from(json["exe"].as_str()?),
        flags: strings("flags"),
        set: json["set"].as_object().map(|o| o.iter().filter_map(|(k, v)| Some((k.clone(), v.as_str()?.to_owned()))).collect())
            .unwrap_or_default(),
        unset: strings("unset"),
    })
}

fn plan(json: &Json) -> Result<Plan, String> {
    let path = |key: &str| json[key].as_str().map(PathBuf::from).ok_or(format!("the plan has no {key}"));
    let seconds = |key: &str, default: u64| Duration::from_secs(json["deadlines"][key].as_u64().unwrap_or(default));
    Ok(Plan {
        server: json["server"].as_str().ok_or("the plan names no server")?.to_owned(),
        image: path("image")?,
        keep: path("keep")?,
        record: path("record")?,
        old_pid: json["old"]["pid"].as_u64().and_then(|p| u32::try_from(p).ok()).ok_or("the plan has no old pid")?,
        target: side(&json["target"]).ok_or("the plan has no target")?,
        old: side(&json["old"]).ok_or("the plan has no old build")?,
        exit: seconds("exit", 60),
        start: seconds("start", 180),
        ready: seconds("ready", 300),
    })
}

/// Whether the session HEALTH is of runs SIDE's program.
fn runs(health: &Json, side: &Side) -> bool {
    let file = |path: &Path| path.canonicalize().ok();
    health["exe"].as_str().and_then(|exe| file(Path::new(exe))).is_some_and(|exe| Some(exe) == file(&side.exe))
}

/// What a session's HEALTH answer says is missing for it to count as up,
/// as SIDE's: None when nothing is.
fn missing(health: &Json, side: &Side) -> Option<String> {
    if !runs(health, side) {
        return Some(format!("identity: it runs {}, not {}", health["exe"].as_str().unwrap_or("?"), side.exe.display()));
    }
    if health["window"] != json!(true) { return Some("window: no window shown".into()); }
    if health["init"] != json!(true) { return Some("init: not done".into()); }
    // A restore still going on is no obstacle: it goes on behind the
    // progress bar while the session answers.
    match health["restore"].as_str() {
        Some("failed") => Some(format!("restore: failed: {}", health["restoreError"].as_str().unwrap_or("?"))),
        _ => None,
    }
}

/// How fast a session must answer to be up, and how many answers in a row.
const ANSWER: Duration = Duration::from_secs(1);
const ANSWERS: u32 = 2;

/// The record: the plan's phases, checks and verdict, rewritten whole at
/// each change so a reader never sees half of it.
struct Record {
    path: PathBuf,
    json: Json,
    begun: Instant,
    /// Why the file lacks what `json` holds: its last write failed.
    unwritten: Option<String>,
    /// The processes this restart was to end and could not (`remains`):
    /// what they answer is no start's.
    left: Vec<u32>,
}

impl Record {
    /// The record of PLAN, written to PATH, begun now: `begun` in epoch
    /// seconds, of which a phase's `at` is seconds past, beside the clocks
    /// the new session's own records keep (its usage log's `t`).
    fn begin(path: PathBuf, plan: Json) -> Self {
        // HOST(SystemTime::now, pure): the record's start as wall time, for a reader to line it up with other logs
        let begun = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0.0, |d| d.as_secs_f64());
        // HOST(Instant::now, pure): the monotonic start each phase's `at' is measured from
        let start = Instant::now();
        let mut json = json!({"phases": [], "state": "begun", "begun": begun});
        json["plan"] = plan;
        Record { path, json, begun: start, unwritten: None, left: Vec::new() }
    }

    fn note(&mut self, phase: &str, detail: Json) {
        let at = (self.begun.elapsed().as_secs_f64() * 100.0).round() / 100.0;
        if let Some(phases) = self.json["phases"].as_array_mut() {
            let mut entry = json!({"phase": phase, "at": at});
            entry["detail"] = detail;
            phases.push(entry);
        }
        self.json["state"] = json!(phase);
        self.save();
    }

    /// As private as the plan, which it holds. A write that fails stops no
    /// restart: the journal says so, once, and the user at the end
    /// (`supervise`).
    fn save(&mut self) {
        let failed = keep_private(&self.path, &format!("{}\n", self.json)).err().map(|e| format!("{}: {e}", self.path.display()));
        if let (Some(why), None) = (&failed, &self.unwritten) { say(&format!("the record is not written: {why}")); }
        self.unwritten = failed;
    }
}

/// Say WHAT in the journal, the supervisor's standard error: one that is
/// gone ends no restart, as `eprintln!` would.
fn say(what: &str) {
    use std::io::Write;
    let _ = writeln!(std::io::stderr(), "romacs: restart: {what}");
}

#[cfg(target_os = "macos")]
fn alive(pid: u32) -> bool {
    let Ok(pid) = i32::try_from(pid) else { return false };
    romacs_vm::host::process_state(pid).map_or_else(
        || romacs_vm::host::process_ids().is_ok_and(|ids| ids.contains(&pid)),
        |(state, _)| state != Some(b'Z'),
    )
}

#[cfg(target_os = "linux")]
fn alive(pid: u32) -> bool {
    std::fs::read_to_string(format!("/proc/{pid}/stat"))
        .is_ok_and(|stat| stat.rsplit_once(')').and_then(|(_, rest)| rest.split_whitespace().next()) != Some("Z"))
}

fn exit_fd(pid: u32) -> Option<std::os::fd::OwnedFd> {
    i32::try_from(pid).ok().and_then(romacs_vm::host::pidfd_open)
}

/// The session belongs to another parent. Its descriptor only wakes us:
/// check liveness even on timeout, and fall back to polling on error.
fn wait_exit(pid: u32, limit: Duration) -> bool {
    let deadline = Instant::now() + limit;
    if !alive(pid) { return true; }
    if let Some(fd) = exit_fd(pid) { ready(&[], Some(&fd), deadline); }
    wait_until(deadline, || !alive(pid))
}

/// How long a killed process has to be gone.
const KILLED: Duration = Duration::from_secs(5);

/// End process PID: TERM, and KILL past GRACE. Whether it is gone, which
/// one the kernel holds in a call is not.
fn end(pid: u32, grace: Duration) -> bool {
    signal(pid, rustix::process::Signal::TERM);
    wait_exit(pid, grace) || {
        signal(pid, rustix::process::Signal::KILL);
        wait_exit(pid, KILLED)
    }
}

fn wait_until(deadline: Instant, mut done: impl FnMut() -> bool) -> bool {
    // Split only the first interval: catch a unit settling just after
    // exit at the cost of one extra systemctl call on a long wait.
    let mut pauses = [50, 150].into_iter();
    while Instant::now() < deadline {
        if done() { return true; }
        let pause = Duration::from_millis(pauses.next().unwrap_or(200));
        std::thread::sleep(pause.min(deadline.saturating_duration_since(Instant::now())));
    }
    done()
}

fn signal(pid: u32, signal: rustix::process::Signal) {
    // A stale number is ESRCH: nothing to end.
    if let Some(pid) = i32::try_from(pid).ok().and_then(rustix::process::Pid::from_raw) {
        let _ = rustix::process::kill_process(pid, signal);
    }
}

/// SIDE's command for server NAME, with ARGS after its launch flags.
fn command(side: &Side, server: &str, args: &[&str]) -> std::process::Command {
    let mut command = romacs_vm::host::child(&side.exe);
    command.args(["--server", server]).args(args);
    for name in &side.unset { command.env_remove(name); }
    for (name, value) in &side.set { command.env(name, value); }
    command.stdin(std::process::Stdio::null());
    command
}

/// The most of a child's stream kept; the rest is read and dropped.
const OUTPUT_KEPT: usize = 8 << 20;
/// The most of a child's stream one turn reads: a default pipe's worth.
const TURN: usize = 64 << 10;
/// How long a wait for a child sleeps at most without a process descriptor
/// to wake it at its exit.
const EXIT_POLL: Duration = Duration::from_millis(20);

/// A child's stream, read without blocking on this thread: what it kept,
/// and whether it is still open.
struct Stream {
    file: std::fs::File,
    kept: Vec<u8>,
    open: bool,
}

impl Stream {
    fn new(fd: impl Into<std::os::fd::OwnedFd>) -> std::io::Result<Self> {
        let fd = fd.into();
        rustix::io::ioctl_fionbio(&fd, true)?;
        Ok(Self { file: fd.into(), kept: Vec::new(), open: true })
    }

    /// One turn's read of what the stream holds now, LIMIT bytes and a
    /// [`TURN`] at most, never waiting for more: a writer that never stops
    /// cannot keep the other stream, the child's end or the deadline from
    /// their turn.  Its first [`OUTPUT_KEPT`] bytes are kept; how many it
    /// read.
    fn take(&mut self, limit: usize) -> usize {
        if !self.open || limit == 0 { return 0; }
        let mut buffer = vec![0; limit.min(TURN)];
        match std::io::Read::read(&mut self.file, &mut buffer) {
            Ok(0) => { self.open = false; 0 }
            Ok(read) => {
                let room = OUTPUT_KEPT.saturating_sub(self.kept.len());
                self.kept.extend_from_slice(&buffer[..read.min(room)]);
                read
            }
            Err(error) if matches!(error.kind(), std::io::ErrorKind::Interrupted | std::io::ErrorKind::WouldBlock) => 0,
            Err(_) => { self.open = false; 0 }
        }
    }

    /// Once the child ended: what the stream holds then, all of it (a pipe
    /// it enlarged holds more than a turn), and none written after by a
    /// descendant writing on.  Where the count cannot be read, a turn.
    fn finish(&mut self) {
        let queued = rustix::io::ioctl_fionread(&self.file).ok().and_then(|n| usize::try_from(n).ok()).unwrap_or(TURN);
        self.finish_to(queued);
    }

    /// Read QUEUED bytes, the stream's count when its child ended, and no
    /// more: fewer at its end, or once nothing more is there.
    fn finish_to(&mut self, queued: usize) {
        let mut left = queued;
        while self.open && left > 0 {
            let read = self.take(left);
            if read == 0 { break; }
            left = left.saturating_sub(read);
        }
    }
}

/// Wait until one of STREAMS holds more, the child's EXITED descriptor
/// says it ended, or DEADLINE ([`EXIT_POLL`] at most without one).
fn ready(streams: &[Stream], exited: Option<&std::os::fd::OwnedFd>, deadline: Instant) {
    use rustix::event::{PollFd, PollFlags};
    let mut fds: Vec<PollFd<'_>> = streams.iter().filter(|stream| stream.open)
        .map(|stream| PollFd::new(&stream.file, PollFlags::IN)).collect();
    fds.extend(exited.map(|fd| PollFd::new(fd, PollFlags::IN)));
    let mut left = deadline.saturating_duration_since(Instant::now());
    if exited.is_none() { left = left.min(EXIT_POLL); }
    let timeout = rustix::event::Timespec::try_from(left).ok();
    let _ = rustix::event::poll(&mut fds, timeout.as_ref());
}

/// Why a command gave no answer.
#[derive(Debug, PartialEq)]
enum Silence {
    /// None within its limit.
    Late(Duration),
    /// It could not be started or waited for.
    Failed(String),
}

impl std::fmt::Display for Silence {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Silence::Late(limit) => write!(f, "no answer within {}s", limit.as_secs()),
            Silence::Failed(why) => f.write_str(why),
        }
    }
}

/// A command's exit status and output, or why it gave none.
type Answer = Result<(i32, String), Silence>;

/// Run COMMAND for at most LIMIT, its output read meanwhile on this thread:
/// its status and its output, or why not.  Once it ends, what its streams
/// hold then is its output (`Stream::finish`): a descendant holding them
/// open or writing on is not waited for.  Past LIMIT it is killed and
/// reaped.
fn run(mut command: std::process::Command, limit: Duration) -> Answer {
    let mut child = command.stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::piped())
        .spawn().map_err(|e| Silence::Failed(e.to_string()))?;
    let streams = [child.stdout.take().map(Stream::new), child.stderr.take().map(Stream::new)];
    let exited = exit_fd(child.id());
    let deadline = Instant::now() + limit;
    let mut streams: Vec<Stream> = match streams.into_iter().flatten().collect() {
        Ok(streams) => streams,
        Err(error) => { let _ = child.kill(); let _ = child.wait(); return Err(Silence::Failed(error.to_string())); }
    };
    loop {
        for stream in &mut streams { stream.take(TURN); }
        match child.try_wait() {
            Ok(Some(status)) => {
                for stream in &mut streams { stream.finish(); }
                let text: String = streams.iter().map(|stream| String::from_utf8_lossy(&stream.kept).into_owned()).collect();
                return Ok((status.code().unwrap_or(-1), text));
            }
            Ok(None) if Instant::now() < deadline => ready(&streams, exited.as_ref(), deadline),
            ended => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(ended.err().map_or(Silence::Late(limit), |e| Silence::Failed(e.to_string())));
            }
        }
    }
}

/// A Lisp string as the client prints it, read back.
fn lisp_string(printed: &str) -> Option<String> {
    let inner = printed.trim().strip_prefix('"')?.strip_suffix('"')?;
    let mut text = String::with_capacity(inner.len());
    let mut chars = inner.chars();
    while let Some(c) = chars.next() {
        if c == '\\' { text.push(match chars.next()? { 'n' => '\n', 't' => '\t', other => other }); } else { text.push(c); }
    }
    Some(text)
}

/// The arguments process PID was started with, a NUL after each.
fn arguments(pid: u32) -> Option<Vec<u8>> {
    #[cfg(target_os = "macos")]
    return romacs_vm::host::process_arguments(i32::try_from(pid).ok()?);
    #[cfg(target_os = "linux")]
    return std::fs::read(format!("/proc/{pid}/cmdline")).ok();
}

/// Whether PID is the process serving SERVER that was started restoring
/// IMAGE, as its command line says: the server an attempt started, known
/// whether or not it answers (a restart's image path names one restart alone).
fn started(pid: u32, server: &str, image: &Path) -> bool {
    arguments(pid).is_some_and(|args| serves_image(&args, server, &image.display().to_string()))
}

/// The process of the attempt that restores IMAGE as SERVER (`started`).
fn server_pid(server: &str, image: &Path) -> Option<u32> {
    #[cfg(target_os = "macos")]
    let mut pids = romacs_vm::host::process_ids().ok()?.into_iter().filter_map(|pid| u32::try_from(pid).ok());
    #[cfg(target_os = "linux")]
    let mut pids = std::fs::read_dir("/proc").ok()?.flatten().filter_map(|entry| entry.file_name().to_str()?.parse().ok());
    pids.find(|&pid| started(pid, server, image))
}

fn serves_image(cmdline: &[u8], server: &str, image: &str) -> bool {
    let args: Vec<_> = cmdline.split(|b| *b == 0).collect();
    args.windows(2).any(|pair| pair == [b"--serve".as_slice(), server.as_bytes()])
        && args.windows(2).any(|pair| pair == [b"--restore".as_slice(), image.as_bytes()])
}

/// How an attempt at starting a server ended.
#[derive(Debug, PartialEq)]
enum Outcome {
    /// Its build serves: in the process this attempt started, or in
    /// another's (OWN false), a launcher's that came first, whose restore of
    /// the image nothing says.
    Up { own: bool },
    /// Why it is not up; no other session serves.
    Failed(String),
    /// What says that another session serves, which this restart did not
    /// start and has no say over.
    Elsewhere(String),
}

/// Start SIDE as the server, restoring IMAGE, and judge it.
fn attempt(plan: &Plan, side: &Side, image: &Path, label: &str, record: &mut Record) -> Outcome {
    let (failed, answered) = judge(plan, side, image, label, record);
    let Some(why) = failed else { return Outcome::Up { own: answered.is_some_and(|pid| started(pid, &plan.server, image)) } };
    // One that answered, or one that does not yet, or no more, in the unit.
    let other = answered.into_iter().chain(unit::main_pid(&plan.server))
        .find(|&pid| alive(pid) && !started(pid, &plan.server, image) && !leftover(pid, plan, image, record));
    match other {
        Some(pid) => Outcome::Elsewhere(format!("process {pid}, which this restart did not start, serves {}: {why}", plan.server)),
        None => Outcome::Failed(why),
    }
}

/// The process whose HEALTH this is.
fn pid_of(health: &Json) -> Option<u32> { health["pid"].as_u64().and_then(|pid| u32::try_from(pid).ok()) }

/// Whether PID is no answer to the attempt restoring IMAGE: one of RECORD's
/// `left`, or, for a rollback, the target, whose start may have been pending
/// as `stop` looked for it. Its image's path is this restart's alone.
fn leftover(pid: u32, plan: &Plan, image: &Path, record: &Record) -> bool {
    record.left.contains(&pid) || image != plan.image && started(pid, &plan.server, &plan.image)
}

/// Whether HEALTH is what another session answers once its init is done: a
/// build other than SIDE's, in a process the attempt restoring IMAGE did not start.
fn another(health: &Json, plan: &Plan, side: &Side, image: &Path) -> bool {
    health["init"] == json!(true) && !runs(health, side) && pid_of(health).is_some_and(|pid| !started(pid, &plan.server, image))
}

/// Have SIDE's own client start it as the server, restoring IMAGE: why it
/// did not serve.
fn start(plan: &Plan, side: &Side, image: &Path, label: &str, record: &mut Record) -> Result<(), String> {
    let path = image.display().to_string();
    let mut args: Vec<&str> = vec!["-n"];
    args.extend(side.flags.iter().map(String::as_str));
    args.extend(["--restore", path.as_str()]);
    let mut start = command(side, &plan.server, &args);
    start.env("ROMACS_SERVER_START_TIMEOUT", plan.start.as_secs().to_string());
    record.note(&format!("{label}-starting"), json!({"exe": side.exe, "image": image}));
    match run(start, plan.start + Duration::from_secs(10)) {
        Ok((0, _)) => record.note(&format!("{label}-serving"), json!({})),
        Ok((code, out)) => return Err(format!("the client ended with {code}: {}", tail(&out))),
        Err(why) => return Err(why.to_string()),
    }
    Ok(())
}

/// What failed of SIDE, started as the server restoring IMAGE, None when it
/// is up; and the process that answered last, which may be another's: that
/// one, once its init is done, or a `leftover`, is waited for no longer.
fn judge(plan: &Plan, side: &Side, image: &Path, label: &str, record: &mut Record) -> (Option<String>, Option<u32>) {
    if let Err(why) = start(plan, side, image, label, record) { return (Some(format!("start: {why}")), None); }
    let deadline = Instant::now() + plan.ready;
    let mut last = String::from("no answer");
    let mut noted: Option<String> = None;
    let mut pid = None;
    // Up: the target's build, its window and init, answering within
    // ANSWER that many times in a row (its restore may go on).
    let mut answered = 0;
    while Instant::now() < deadline {
        let asked = Instant::now();
        let answer = run(command(side, &plan.server, &["--no-start", "-e", HEALTH]), Duration::from_secs(30));
        let took = asked.elapsed();
        let (health, why) = assess(answer, took, side);
        let answering = health.as_ref().and_then(pid_of);
        let left = answering.filter(|&pid| leftover(pid, plan, image, record));
        let why = left.map(|pid| format!("identity: process {pid}, which was to end, still answers")).or(why);
        pid = answering.or(pid);
        match why {
            None => {
                answered += 1;
                if answered >= ANSWERS {
                    let mut health = health.unwrap_or_default();
                    health["answered"] = json!(took.as_secs_f64());
                    record.note(&format!("{label}-up"), health);
                    return (None, pid);
                }
            }
            Some(why) => {
                answered = 0;
                last = why;
                let other = left.is_some() || health.as_ref().is_some_and(|health| another(health, plan, side, image));
                // What up waits for, each time it changes.
                if new_reason(noted.as_deref(), &last) {
                    record.note(&format!("{label}-waiting"), waiting(&last, took, health));
                    noted = Some(last.clone());
                }
                if other { break; }
            }
        }
        std::thread::sleep(Duration::from_millis(if answered > 0 { 500 } else { 1000 }));
    }
    (Some(last), pid)
}

/// One health ANSWER that took TOOK, read as SIDE's: the session's answer
/// when it gave one, and what keeps it from counting as up (None: nothing).
fn assess(answer: Answer, took: Duration, side: &Side) -> (Option<Json>, Option<String>) {
    match answer {
        Ok((0, out)) => match lisp_string(&out).and_then(|text| serde_json::from_str::<Json>(&text).ok()) {
            Some(health) => {
                let slow = (took > ANSWER).then(|| format!("answer: slower than {} s: {:.1} s", ANSWER.as_secs(), took.as_secs_f64()));
                let why = missing(&health, side).or(slow);
                (Some(health), why)
            }
            None => (None, Some(format!("unreadable: {}", tail(&out)))),
        },
        Ok((code, out)) => (None, Some(format!("client: the client ended with {code}: {}", tail(&out)))),
        Err(why) => (None, Some(format!("no answer: {why}"))),
    }
}

/// A `-waiting` phase's detail: WHY the session is not up yet, how long
/// its answer TOOK, and the answer, HEALTH, when it gave one.
fn waiting(why: &str, took: Duration, health: Option<Json>) -> Json {
    let mut detail = json!({"reason": why, "took": took.as_secs_f64()});
    if let Some(health) = health { detail["health"] = health; }
    detail
}

/// Whether WHY, a reason a session is not up yet, is a new one after
/// NOTED, the one noted last: its kind (the words before its first colon:
/// `window`, `init`, `answer`, ...) changed.
fn new_reason(noted: Option<&str>, why: &str) -> bool {
    fn kind(why: &str) -> &str { why.split_once(':').map_or(why, |(kind, _)| kind) }
    noted.map(kind) != Some(kind(why))
}

fn tail(text: &str) -> String {
    let lines: Vec<&str> = text.lines().collect();
    lines[lines.len().saturating_sub(5)..].join(" | ")
}

/// End the server a failed attempt at restoring IMAGE left: its unit
/// stopped (TERM: a stop, not a crash), and its process ended either way,
/// so the next client finds no server answering and starts its own. No
/// other's: the unit's name is any server's of that name. The process that
/// did not end, if so.
fn stop(server: &str, image: &Path) -> Option<u32> {
    let pid = server_pid(server, image);
    if unit::main_pid(server).is_some_and(|pid| started(pid, server, image)) { unit::stop(server); }
    pid.filter(|&pid| alive(pid) && !end(pid, Duration::from_secs(15)))
}

/// How long the supervisor waits for a session's inspect endpoint: its own
/// waits for a safe point and for its client, and a margin.
const INSPECT: Duration = Duration::from_secs(10);

/// What the session serving SERVER is running, asked over its inspect
/// endpoint, off its evaluator, by the client of the supervisor's own build
/// (`romacs-mcp --inspect`, beside it): the reply kept whole at KEEP, and
/// what it says (`inspection`), or why there is none.
fn inspect(server: &str, keep: &Path) -> Json {
    let client = match std::env::current_exe() {
        Ok(exe) => exe.with_file_name("romacs-mcp"),
        Err(error) => return json!({"error": format!("no client: {error}")}),
    };
    let mut command = romacs_vm::host::child(&client);
    command.args(["--inspect", "--server", server]).stdin(std::process::Stdio::null());
    match run(command, INSPECT) {
        Ok((0, out)) => {
            let mut said = inspection(&out);
            match keep_private(keep, &out) {
                Ok(()) => said["file"] = json!(keep),
                Err(error) => said["file_error"] = json!(format!("{}: {error}", keep.display())),
            }
            said
        }
        Ok((code, out)) => json!({"error": format!("the client ended with {code}: {}", tail(&out))}),
        Err(why) => json!({"error": why.to_string()}),
    }
}

/// Write TEXT to PATH whole and private (it holds a session's stack, its
/// arguments and environment too): a new temporary file only this user
/// reads, never through a link, then renamed over PATH. Not synced: each
/// phase is written so, and none may wait for a slow disk.
fn keep_private(path: &Path, text: &str) -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let temporary = path.with_extension("json.tmp");
    // A temporary file a crashed supervisor left, or a link: removed, never followed.
    let _ = std::fs::remove_file(&temporary);
    let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600)
        .custom_flags(libc::O_NOFOLLOW).open(&temporary)?;
    let written = file.write_all(text.as_bytes());
    drop(file);
    written.and_then(|()| std::fs::rename(&temporary, path)).inspect_err(|_| { let _ = std::fs::remove_file(&temporary); })
}

/// The frames an inspect REPLY shows, innermost first, at most this many.
const INSPECT_FRAMES: usize = 16;

/// What an inspect REPLY says: its status (`ok`, or `busy` when the session
/// reached no safe point, its snapshot then an older one), generation and
/// age, and its stack's functions, innermost first.
fn inspection(reply: &str) -> Json {
    let Some(answer) = reply.lines().find_map(|line| serde_json::from_str::<Json>(line).ok()) else {
        return json!({"error": format!("unreadable: {}", tail(reply))});
    };
    let frames: Vec<Json> = answer["snapshot"]["frames"].as_array().map(|frames| {
        frames.iter().take(INSPECT_FRAMES).map(|frame| match &frame["fn"] {
            Json::String(name) => json!(name),
            other => json!(format!("<{}>", other["type"].as_str().unwrap_or("?"))),
        }).collect()
    }).unwrap_or_default();
    json!({"status": answer["status"], "generation": answer["generation"], "age_ms": answer["age_ms"],
           "depth": answer["snapshot"]["depth"], "frames": frames})
}

/// Have the session that serves SERVER read the verdict in RECORD; that it
/// did not, a build without the command among them, is said in the journal
/// and the record.
fn tell(side: &Side, server: &str, record: &mut Record) {
    let form = format!("(when (fboundp 'romacs-restart-verdict) (romacs-restart-verdict {}) t)",
                       romacs_vm_gui::startup::lisp_string(&record.path.display().to_string()));
    let why = match run(command(side, server, &["--no-start", "-e", &form]), Duration::from_secs(30)) {
        Ok((0, out)) if out.lines().any(|line| line == "t") => return,
        Ok((code, out)) => format!("the client ended with {code}: {}", tail(&out)),
        Err(why) => why.to_string(),
    };
    say(&format!("the session was not told the verdict: {why}"));
    record.json["untold"] = json!(why);
    record.save();
}

/// The desktop notice that says TITLE and BODY, in the desktop's own way.
/// The texts are arguments, never part of the script that shows them.
fn notice(title: &str, body: &str) -> std::process::Command {
    if cfg!(target_os = "macos") {
        let script = "on run argv\ndisplay notification (item 2 of argv) with title (item 1 of argv) sound name \"Basso\"\nend run";
        let mut command = romacs_vm::host::child("/usr/bin/osascript");
        command.args(["-e", script, "--", title, body]);
        return command;
    }
    let mut command = romacs_vm::host::child("notify-send");
    command.env_remove("LD_LIBRARY_PATH").args(["-u", "critical", "-a", "Romacs", "--", title, body]);
    command
}

/// Tell the user, and the record how that went: with no session left, a
/// notice that did not show is said nowhere else. The wait is bounded, as
/// macOS can hold the first one for a permission.
fn notify(record: &mut Record, title: &str, body: &str) {
    let shown = match run(notice(title, body), Duration::from_secs(10)) {
        Ok((0, _)) => json!({"shown": true}),
        Ok((code, out)) => json!({"shown": false, "error": format!("exit {code}: {}", tail(&out))}),
        Err(why) => json!({"shown": false, "error": why.to_string()}),
    };
    record.json["notice"] = shown;
    record.save();
}

/// WHO, process PID, did not end: noted and told. The restart goes on, as
/// it is the user's only way back to a session.
fn remains(record: &mut Record, who: &str, pid: u32) {
    let what = format!("{who}, process {pid}, did not end");
    say(&what);
    record.left.push(pid);
    record.note("not-ended", json!({"pid": pid, "why": what}));
    notify(record, "Romacs restart goes on beside a session that did not end", &what);
}

/// The target failed for WHY: noted, asked what it was running before it
/// is stopped, then stopped and its server gone.
fn give_up(plan: &Plan, record: &mut Record, why: &str) {
    record.json["failed"] = json!(why);
    record.note("target-failed", json!({"why": why}));
    record.note("target-inspected", inspect(&plan.server, &plan.record.with_extension("inspect.json")));
    if let Some(pid) = stop(&plan.server, &plan.image) { remains(record, "the target", pid); }
    unit::settle(&plan.server);
}

/// Another session serves, as WHY says: it is left as it is, and told, as
/// the one that serves, how this restart ended.
fn stand_down(plan: &Plan, record: &mut Record, why: &str) -> i32 {
    record.json["failed"] = json!(why);
    record.json["verdict"] = json!("superseded");
    record.note("superseded", json!({"why": why}));
    tell(&plan.old, &plan.server, record);
    0
}

/// Wait for the old session's end, or end it: its hooks may take a while;
/// past the deadline its image is already written. False when the plan at
/// PATH is gone: that session took the restart back while it could, at a C-g
/// as this process started, or a start it took for a failed one.
fn await_end(plan: &Plan, path: &Path, record: &mut Record) -> bool {
    let deadline = Instant::now() + plan.exit;
    // A plan taken back is seen soon: this process's unit is in the way of
    // that session's next restart.
    let ended = loop {
        if wait_exit(plan.old_pid, Duration::from_millis(500)) { break true; }
        if !path.exists() || Instant::now() >= deadline { break false; }
    };
    if !path.exists() {
        record.note("withdrawn", json!({}));
        return false;
    }
    if !ended {
        record.note("old-killed", json!({"after": plan.exit.as_secs()}));
    }
    let gone = ended || end(plan.old_pid, Duration::from_secs(10));
    if !gone { remains(record, "the old session", plan.old_pid); }
    unit::settle(&plan.server);
    if gone { record.note("old-gone", json!({})); }
    true
}

pub fn supervise(argv: &[String]) -> i32 {
    let Some(path) = argv.get(1) else {
        eprintln!("usage: romacs --restart-supervise PLAN");
        return 2;
    };
    let json: Json = match std::fs::read_to_string(path).map_err(|e| e.to_string()).and_then(|t| serde_json::from_str(&t).map_err(|e| e.to_string())) {
        Ok(json) => json,
        Err(error) => { eprintln!("romacs: restart plan {path}: {error}"); return 2; }
    };
    let plan = match plan(&json) {
        Ok(plan) => plan,
        Err(error) => { eprintln!("romacs: restart plan {path}: {error}"); return 2; }
    };
    let mut record = Record::begin(plan.record.clone(), json);
    let code = restart(&plan, Path::new(path), &mut record);
    if let Some(why) = record.unwritten.take() {
        let ended = record.json["state"].as_str().unwrap_or("?").to_owned();
        notify(&mut record, "Romacs restart not recorded", &format!("It ended: {ended}\n{why}"));
    }
    code
}

/// Restart as PLAN, the file at PATH, says, and RECORD it: the exit status.
fn restart(plan: &Plan, path: &Path, record: &mut Record) -> i32 {
    if !await_end(plan, path, record) { return 0; }
    let why = match attempt(plan, &plan.target, &plan.image, "target", record) {
        Outcome::Up { own } => {
            record.json["verdict"] = json!("verified");
            record.note("verified", json!({"seconds": record.begun.elapsed().as_secs_f64()}));
            // Nothing rolls back from here, and the restore reads its own
            // file: no reader is left for a copy of every unsaved text.
            if own { let _ = std::fs::remove_file(&plan.keep); }
            tell(&plan.target, &plan.server, record);
            return 0;
        }
        Outcome::Elsewhere(why) => return stand_down(plan, record, &why),
        Outcome::Failed(why) => why,
    };
    give_up(plan, record, &why);
    match attempt(plan, &plan.old, &plan.keep, "rollback", record) {
        Outcome::Up { .. } => {
            record.json["verdict"] = json!("rolled-back");
            record.note("rolled-back", json!({"seconds": record.begun.elapsed().as_secs_f64()}));
            tell(&plan.old, &plan.server, record);
            notify(record, "Romacs restart rolled back", &format!("{why}\nRecord: {}", plan.record.display()));
            0
        }
        Outcome::Elsewhere(other) => stand_down(plan, record, &format!("{why}; {other}")),
        Outcome::Failed(again) => {
            record.json["verdict"] = json!("rollback-failed");
            record.note("rollback-failed", json!({"why": again}));
            notify(record, "Romacs restart failed", &format!("{why}; the rollback too: {again}\nImage: {}\nRecord: {}",
                                                             plan.keep.display(), plan.record.display()));
            1
        }
    }
}

#[cfg(test)]
mod tests;
