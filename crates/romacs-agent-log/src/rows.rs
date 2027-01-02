//! Session summary rows read directly from session directories on disk
//! (`manifest.json`, `status.json`, `host.json`, `journal.jsonl`, and
//! stop/cancel markers), without `SQLite`.
//!
//! Single keyed resolver rule (`read_one`): `status.json` is authoritative when
//! `host.json` exists, is not `notesOnly`, has a non-empty `hostRun` matching
//! `status.json`, and `status.json`'s `harness` matches `manifest.json`
//! (regardless of `ring`). Any pre-ring or stale directory derives its row
//! directly from `manifest.json`, markers, and `journal.jsonl` mtime.

use rustix::fd::OwnedFd;
use serde_json::Value as Json;
use std::fs::File;
use std::io::{self, Read};
use std::path::Path;

use super::Stop;

fn stopped() -> io::Error {
    io::Error::new(io::ErrorKind::Interrupted, "scan given up")
}

/// A nanosecond wall-clock timestamp `(seconds, nanoseconds)`.
pub type Stamp = (i64, i64);

mod ids;
pub mod index;
pub use ids::{IdQuery, Prefixes, list_ids};

/// What a session is at.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SessionState {
    Unstarted,
    Starting,
    Running,
    WaitingApproval,
    Idle,
    Ended,
    Cancelled,
    Detached,
}

impl SessionState {
    /// What a host's `status.json` calls RAW.
    fn of_host(raw: &str) -> Self {
        match raw {
            "ask" | "waiting-approval" => Self::WaitingApproval,
            "exited" | "ended" => Self::Ended,
            "starting" => Self::Starting,
            "running" => Self::Running,
            "idle" => Self::Idle,
            "unstarted" => Self::Unstarted,
            _ => Self::Detached,
        }
    }

    /// Its name in Lisp.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Unstarted => "unstarted",
            Self::Starting => "starting",
            Self::Running => "running",
            Self::WaitingApproval => "waiting-approval",
            Self::Idle => "idle",
            Self::Ended => "ended",
            Self::Cancelled => "cancelled",
            Self::Detached => "detached",
        }
    }
}

/// A session's summary row, read from `manifest.json`, validated `status.json`,
/// markers, and `journal.jsonl`, plus `request` for idempotency lookups.
// SMELL(wide-struct): SessionRow projects manifest and validated host status fields for the disk index
#[derive(Clone, Debug, PartialEq)]
pub struct SessionRow {
    pub id: String,
    pub dir: String,
    pub harness: String,
    pub provider: String,
    pub model: Option<String>,
    pub title: Option<String>,
    pub cwd: Option<String>,
    pub parent: Option<String>,
    pub state: SessionState,
    pub last_time: Option<f64>,
    pub cost: Option<f64>,
    pub input_seq: Option<i64>,
    pub done_seq: i64,
    pub seen_seq: Option<i64>,
    pub settled_seq: Option<i64>,
    pub effort: Option<String>,
    pub plan: bool,
    pub permission_mode: Option<String>,
    pub context_used: Option<i64>,
    pub context_window: Option<i64>,
    pub resume_time: Option<f64>,
    pub failed: bool,
    pub plan_offer: Option<i64>,
    pub request: Option<String>,
    pub config_dir: Option<String>,
    pub harness_session: Option<String>,
    pub imported_path: Option<String>,
    /// A turn's end is still to be given to its parent (`marks/ID.owed`).
    pub owed: bool,
    /// The turns its host counted, or `None` when no status says (an older host's).
    pub turns: Option<i64>,
    /// When it was started and when its last turn ended, as its editor kept them.
    pub created: Option<f64>,
    pub ended_at: Option<f64>,
    /// The highest record `seq` reported by validated `status.json`, or `None`.
    pub status_seq: Option<i64>,
    /// Whether validated `status.json` reports pending attention (`attention != 0` or `asksBytes != 0`).
    pub attention: bool,
}

/// The process whose life a busy row's state depends on: its pid and start time.
pub(crate) type Host = (u32, Option<u64>);

/// Whether the process PID runs and is the one that started at START, when
/// that was recorded.
pub type Alive = fn(u32, Option<u64>) -> bool;

/// Open `root` as a directory fd, or `None` when `root` does not exist.
fn open_root(root: &Path) -> io::Result<Option<OwnedFd>> {
    // HOST(rustix::file, acquisition): open agent state root directory for relative statx and reads
    match rustix::fs::open(root, super::stat::ROOT, rustix::fs::Mode::empty()) {
        Ok(fd) => Ok(Some(fd)),
        Err(rustix::io::Errno::NOENT | rustix::io::Errno::NOTDIR) => Ok(None),
        Err(err) => Err(io::Error::from(err)),
    }
}

/// Read the `mtime` of `rel` under `root_fd` using `statx`, or `None` if absent.
fn statx_mtime(root_fd: &OwnedFd, rel: &str) -> Option<Stamp> {
    super::stat::at(root_fd, rel, super::stat::Want::Mtime).map(|st| st.mtime)
}

/// Whether `rel` exists under `root_fd`.
fn statx_exists(root_fd: &OwnedFd, rel: &str) -> bool {
    super::stat::at(root_fd, rel, super::stat::Want::Type).is_some()
}

/// Read raw bytes of `rel` under `root_fd` into `buf`, returning true on success.
fn read_bytes_at(root_fd: &OwnedFd, rel: &str, buf: &mut Vec<u8>) -> bool {
    read_file_at(root_fd, rel, buf).is_ok()
}

fn read_file_at(root_fd: &OwnedFd, rel: &str, buf: &mut Vec<u8>) -> io::Result<()> {
    let flags = rustix::fs::OFlags::RDONLY | rustix::fs::OFlags::CLOEXEC | rustix::fs::OFlags::NONBLOCK;
    // HOST(rustix::file, acquisition): open session metadata file non-blocking relative to root fd
    let fd = rustix::fs::openat(root_fd, rel, flags, rustix::fs::Mode::empty())?;
    buf.clear();
    File::from(fd).read_to_end(buf)?;
    Ok(())
}

/// Read `rel` under `root_fd` into `buf` as parsed JSON, or `None` if missing/invalid.
fn read_json_at(root_fd: &OwnedFd, rel: &str, buf: &mut Vec<u8>) -> Option<Json> {
    read_bytes_at(root_fd, rel, buf).then(|| serde_json::from_slice(buf).ok()).flatten()
}

/// Whether a directory name in the state root can be a session directory.
fn is_candidate_name(name: &str) -> bool {
    !name.is_empty() && !name.starts_with('.') && name != "marks"
}

/// The names of the session directories in `root`, using `d_type` when
/// available. A listing cut short is an error, never fewer sessions.
fn dir_names(root: &Path) -> io::Result<Vec<String>> {
    // HOST(std::fs, read_dir, pure): list session directories under the agent state root
    match std::fs::read_dir(root) {
        Ok(entries) => entries.filter_map(|entry| candidate_name(entry).transpose()).collect(),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(err) => Err(err),
    }
}

fn candidate_name(entry: io::Result<std::fs::DirEntry>) -> io::Result<Option<String>> {
    let entry = entry?;
    let ft = entry.file_type()?;
    // HOST(Path::is_dir, Path::is_symlink, pure): inspect DirEntry d_type without extra stat
    if !ft.is_dir() && !ft.is_symlink() {
        return Ok(None);
    }
    Ok(entry.file_name().into_string().ok().filter(|name| is_candidate_name(name)))
}

fn rel_path<'a>(rel: &'a mut String, id: &str, suffix: &str) -> &'a str {
    rel.clear();
    rel.push_str(id);
    rel.push_str(suffix);
    rel.as_str()
}

fn host_pid(host: &Json) -> Option<u32> {
    if let Some(pid) = host.get("pid").and_then(Json::as_u64).and_then(|p| u32::try_from(p).ok()) {
        return Some(pid);
    }
    host.get("hostRun")
        .and_then(Json::as_str)
        .and_then(|run| run.split_once('-'))
        .and_then(|(pid, _)| pid.parse::<u32>().ok())
}
/// One liveness rule for every harness: a host with a PID in `host.json` or
/// `hostRun` is alive iff that process runs and started at `host.json`'s
/// `startTime` when recorded (`Alive`).
fn host_process(host: &Json) -> Option<Host> {
    host_pid(host).map(|pid| (pid, host.get("startTime").and_then(Json::as_u64)))
}

fn runs(host: Option<Host>, alive: Alive) -> bool {
    host.is_none_or(|(pid, start)| alive(pid, start))
}

fn read_valid_status(
    root_fd: &OwnedFd,
    id: &str,
    manifest: &Json,
    rel: &mut String,
    buf: &mut Vec<u8>,
) -> Option<(Json, Json)> {
    let status = read_json_at(root_fd, rel_path(rel, id, "/status.json"), buf)?;
    let host = read_json_at(root_fd, rel_path(rel, id, "/host.json"), buf)?;
    status_matches(manifest, &status, &host).then_some((status, host))
}
impl SessionRow {
    /// Settled until brought back, or through its last turn.
    pub(crate) fn settled(&self) -> bool {
        self.settled_seq.is_some_and(|settled| settled == -1 || settled >= self.input_seq.unwrap_or(0).max(self.done_seq))
    }

    /// At its turn's work: its state holds only while its host runs.
    pub(crate) fn busy(&self) -> bool {
        matches!(self.state, SessionState::Starting | SessionState::Running | SessionState::WaitingApproval)
    }

    /// At work, or asking its user something, settled or not.
    pub(crate) fn active(&self) -> bool { self.busy() || self.plan_offer.is_some() }

    /// Whether its user is to see it wherever it is listed.
    pub(crate) fn wants_attention(&self) -> bool {
        self.state != SessionState::Cancelled && self.settled_seq != Some(-1) && (self.failed || self.active())
    }

    /// Whether nothing is left to see to, under a parent where nothing is
    /// when SETTLED: what ended well is settled with it, its end once given.
    /// One settled through its last turn alone may have more to say since.
    pub(crate) fn done(&self, settled: bool) -> bool {
        let ended = settled && !self.owed && !self.failed
            && matches!(self.state, SessionState::Idle | SessionState::Ended | SessionState::Cancelled);
        !self.wants_attention() && (self.settled() || ended)
    }
}

fn row_display_time(
    root_fd: &OwnedFd,
    id: &str,
    manifest: &Json,
    status: Option<&Json>,
    journal_stamp: Option<Stamp>,
    rel: &mut String,
) -> Option<f64> {
    if let Some(st) = status {
        json_f64(st, "updated")
            .or_else(|| statx_mtime(root_fd, rel_path(rel, id, "/status.json")).map(stamp_secs))
            .or_else(|| json_f64(manifest, "created"))
    } else {
        journal_stamp
            .map(stamp_secs)
            .or_else(|| json_f64(manifest, "created"))
            .or_else(|| statx_mtime(root_fd, rel_path(rel, id, "/manifest.json")).map(stamp_secs))
    }
}

/// Convert a `(sec, nsec)` stamp to floating-point Unix seconds.
fn stamp_secs(stamp: Stamp) -> f64 {
    stamp.0 as f64 + (stamp.1 as f64) * 1e-9
}

/// Extract an optional non-null string field from a JSON object.
fn json_str(obj: &Json, key: &str) -> Option<String> {
    obj.get(key).and_then(Json::as_str).map(str::to_owned)
}

/// Extract an optional integer field from a JSON object.
fn json_i64(obj: &Json, key: &str) -> Option<i64> {
    obj.get(key).and_then(Json::as_i64)
}

/// Extract an optional finite floating-point field from a JSON object.
fn json_f64(obj: &Json, key: &str) -> Option<f64> {
    obj.get(key).and_then(Json::as_f64).filter(|v| v.is_finite())
}

/// Status authority check: `host.json` must not be `notesOnly`, its non-empty
/// `hostRun` must match `status.json`, and `status.json`'s `harness` must match
/// `manifest.json` (regardless of whether `ring` is set).
fn status_matches(manifest: &Json, status: &Json, host: &Json) -> bool {
    if host.get("notesOnly").and_then(Json::as_bool) == Some(true) {
        return false;
    }
    let Some(host_run) = host.get("hostRun").and_then(Json::as_str).filter(|s| !s.is_empty()) else {
        return false;
    };
    if status.get("hostRun").and_then(Json::as_str) != Some(host_run) {
        return false;
    }
    let Some(m_harness) = manifest.get("harness").and_then(Json::as_str).filter(|s| !s.is_empty()) else {
        return false;
    };
    status.get("harness").and_then(Json::as_str) == Some(m_harness)
}

/// What the marker files of a session say of its host, whatever its status does.
fn read_marker(root_fd: &OwnedFd, id: &str, rel: &mut String, buf: &mut Vec<u8>) -> Option<SessionState> {
    if statx_exists(root_fd, rel_path(rel, id, "/cancelled")) {
        return Some(SessionState::Cancelled);
    }
    let path = rel_path(rel, id, "/stopped");
    statx_exists(root_fd, path).then(|| {
        if read_bytes_at(root_fd, path, buf) && buf.as_slice() == b"reaped" { SessionState::Idle } else { SessionState::Ended }
    })
}

/// A session's state: its marker's, else its valid STATUS's, else by whether it was USED.
fn state_of(marker: Option<SessionState>, status: Option<&Json>, used: bool) -> SessionState {
    match (marker, status) {
        (Some(state), _) => state,
        (None, Some(status)) => status.get("state").and_then(Json::as_str).map_or(SessionState::Detached, SessionState::of_host),
        (None, None) => if used { SessionState::Idle } else { SessionState::Unstarted },
    }
}

/// Whether validated `status.json` reports pending user or automatic attention.
fn status_attention(status: &Json) -> bool {
    json_i64(status, "attention").is_some_and(|n| n != 0)
        || json_i64(status, "asksBytes").is_some_and(|n| n != 0)
}

/// Build a `SessionRow` from `manifest.json` plus optional validated `status.json`.
fn build_row(
    fallback_id: &str, dir: String, manifest: &Json, status: Option<&Json>, state: SessionState, last_time: Option<f64>,
) -> Option<SessionRow> {
    if !manifest.is_object() { return None; }
    let harness = json_str(manifest, "harness").unwrap_or_else(|| "claude".to_owned());
    let options = manifest.get("options").filter(|v| v.is_object());
    let seen_seq = json_i64(manifest, "seenSeq");
    Some(SessionRow {
        id: json_str(manifest, "id").unwrap_or_else(|| fallback_id.to_owned()),
        dir,
        provider: json_str(manifest, "provider").unwrap_or_else(|| harness.clone()),
        harness,
        model: status.and_then(|s| json_str(s, "model")).or_else(|| options.and_then(|o| json_str(o, "model"))),
        title: json_str(manifest, "title"),
        cwd: json_str(manifest, "cwd"),
        parent: manifest_parent(manifest).map(str::to_owned),
        state,
        last_time,
        cost: status.and_then(|s| json_f64(s, "cost")),
        input_seq: status.and_then(|s| json_i64(s, "turnSeq")),
        done_seq: status.and_then(|s| json_i64(s, "doneSeq")).or(seen_seq).unwrap_or(0),
        seen_seq,
        settled_seq: json_i64(manifest, "settledSeq"),
        effort: options.and_then(|o| json_str(o, "effort")),
        plan: options.and_then(|o| o.get("plan")).and_then(Json::as_bool).unwrap_or(false),
        permission_mode: status.and_then(|s| json_str(s, "permissionMode")),
        context_used: status.and_then(|s| json_i64(s, "contextUsed")),
        context_window: status.and_then(|s| json_i64(s, "contextWindow")),
        resume_time: json_f64(manifest, "resumeAt"),
        failed: status.is_some_and(|s| matches!(s.get("failed"), Some(Json::String(_) | Json::Bool(true)))),
        plan_offer: status.and_then(|s| json_i64(s, "planOffer")),
        request: manifest_request(manifest).map(str::to_owned),
        config_dir: json_str(manifest, "configDir"),
        harness_session: json_str(manifest, "harnessSession"),
        imported_path: manifest.get("imported").and_then(|v| v.get("path")).and_then(Json::as_str).map(str::to_owned),
        owed: false,
        turns: status.and_then(|s| json_i64(s, "turns")),
        created: json_f64(manifest, "created"),
        ended_at: json_f64(manifest, "endedAt"),
        status_seq: status.and_then(|s| json_i64(s, "seq")),
        attention: status.is_some_and(status_attention),
    })
}

/// The session writer names the request `clientRequestId`. Accept the
/// legacy `request` only when that key is absent, never when malformed.
fn manifest_request(manifest: &Json) -> Option<&str> {
    let options = manifest.get("options")?;
    options.get("clientRequestId").or_else(|| options.get("request"))?.as_str()
}

/// The decoded `options.parent` of a session manifest.
fn manifest_parent(manifest: &Json) -> Option<&str> {
    manifest.get("options")?.get("parent")?.as_str()
}

/// A session as its files say it.
pub(crate) struct Session {
    pub row: SessionRow,
    /// The host a busy state depends on.
    pub host: Option<Host>,
    /// Whether its host's status says its state, not its journal's age.
    pub status: bool,
}

/// Read one session directory (using validated `status.json` when
/// `host.json` matches and the supervisor PID is live, else deriving
/// legacy/ended state from `manifest.json`, markers, and `journal.jsonl`).
/// A busy session whose host runs no more by ALIVE ended with it.
fn read_session(root: &Path, root_fd: &OwnedFd, id: &str, alive: Alive, rel: &mut String, buf: &mut Vec<u8>) -> Option<Session> {
    let manifest = read_json_at(root_fd, rel_path(rel, id, "/manifest.json"), buf)?;
    let valid = read_valid_status(root_fd, id, &manifest, rel, buf);
    let journal_stamp = if valid.is_none() {
        statx_mtime(root_fd, rel_path(rel, id, "/journal.jsonl"))
    } else {
        None
    };
    let status = valid.as_ref().map(|(status, _)| status);
    let used = journal_stamp.is_some() || json_i64(&manifest, "seenSeq").is_some();
    let marker = read_marker(root_fd, id, rel, buf);
    let state = state_of(marker, status, used);
    let last_time = row_display_time(root_fd, id, &manifest, status, journal_stamp, rel);
    let dir = root.join(id).to_string_lossy().into_owned();
    let mut row = build_row(id, dir, &manifest, status, state, last_time)?;
    if marker.is_some() {
        row.status_seq = None;
    }
    row.owed = statx_exists(root_fd, &format!("marks/{id}.owed"));
    let mut host = valid.as_ref().filter(|_| row.busy()).and_then(|(_, host)| host_process(host));
    if !runs(host, alive) {
        (row.state, host) = (SessionState::Ended, None);
        row.status_seq = None;
    }
    Some(Session { row, host, status: valid.is_some() })
}

/// Read a single session row by `id` from disk, or `None` if absent.
///
/// # Errors
/// Returns an I/O error if `root` exists but cannot be opened.
fn read_one(root: &Path, id: &str, alive: Alive) -> io::Result<Option<SessionRow>> {
    if !is_candidate_name(id) || id.contains('/') {
        return Ok(None);
    }
    let Some(root_fd) = open_root(root)? else {
        return Ok(None);
    };
    let (mut rel, mut buf) = (String::with_capacity(id.len() + 16), Vec::with_capacity(4096));
    Ok(read_session(root, &root_fd, id, alive, &mut rel, &mut buf).map(|session| session.row))
}

/// Acquire a non-blocking exclusive `flock` on `root/owner.lock` (`0o600`).
/// Returns `Ok(Some(file))` when acquired, or `Ok(None)` when another process holds it.
///
/// # Errors
/// Returns an I/O error if `root` cannot be created or `owner.lock` cannot be opened.
pub fn try_lock_owner(root: &Path) -> io::Result<Option<File>> {
    // HOST(std::fs, escape): ensure agents state root exists before opening owner.lock
    std::fs::create_dir_all(root)?;
    let lock_path = root.join("owner.lock");
    let flags = rustix::fs::OFlags::RDWR | rustix::fs::OFlags::CREATE | rustix::fs::OFlags::CLOEXEC;
    let mode = rustix::fs::Mode::RUSR | rustix::fs::Mode::WUSR;
    // HOST(rustix::file, acquisition): open agents state root owner.lock for exclusive flock
    let fd = rustix::fs::open(&lock_path, flags, mode).map_err(io::Error::from)?;
    match rustix::fs::flock(&fd, rustix::fs::FlockOperation::NonBlockingLockExclusive) {
        Ok(()) => Ok(Some(File::from(fd))),
        Err(rustix::io::Errno::WOULDBLOCK) => Ok(None),
        Err(err) => Err(io::Error::from(err)),
    }
}

#[cfg(test)]
mod tests;
