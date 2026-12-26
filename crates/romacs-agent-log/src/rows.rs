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
            Self::Detached => "detached",
        }
    }
}

/// A session's summary row, matching the columns of
/// `romacs-agent-store--row-columns` plus `request` for idempotency lookups.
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
        self.settled_seq != Some(-1) && (self.failed || self.active())
    }

    /// Whether nothing is left to see to, under a parent where nothing is
    /// when SETTLED: what ended well is settled with it, its end once given.
    /// One settled through its last turn alone may have more to say since.
    pub(crate) fn done(&self, settled: bool) -> bool {
        let ended = settled && !self.owed && matches!(self.state, SessionState::Idle | SessionState::Ended);
        self.settled_seq == Some(-1) || (!self.failed && !self.active() && (self.settled() || ended))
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
#[derive(Clone, Copy)]
enum Marker {
    /// Cancelled or stopped by its user.
    Over,
    /// Its idle host was reaped: the session goes on with the next.
    Reaped,
}

fn read_marker(root_fd: &OwnedFd, id: &str, rel: &mut String, buf: &mut Vec<u8>) -> Option<Marker> {
    if statx_exists(root_fd, rel_path(rel, id, "/cancelled")) {
        return Some(Marker::Over);
    }
    let path = rel_path(rel, id, "/stopped");
    statx_exists(root_fd, path).then(|| {
        if read_bytes_at(root_fd, path, buf) && buf.as_slice() == b"reaped" { Marker::Reaped } else { Marker::Over }
    })
}

/// A session's state: its marker's, else its valid STATUS's, else by whether it was USED.
fn state_of(marker: Option<Marker>, status: Option<&Json>, used: bool) -> SessionState {
    match (marker, status) {
        (Some(Marker::Over), _) => SessionState::Ended,
        (Some(Marker::Reaped), _) => SessionState::Idle,
        (None, Some(status)) => status.get("state").and_then(Json::as_str).map_or(SessionState::Detached, SessionState::of_host),
        (None, None) => if used { SessionState::Idle } else { SessionState::Unstarted },
    }
}

/// Build a `SessionRow` from `manifest.json` plus optional validated `status.json`.
fn build_row(
    fallback_id: &str,
    dir: String,
    manifest: &Json,
    status: Option<&Json>,
    state: SessionState,
    last_time: Option<f64>,
) -> Option<SessionRow> {
    if !manifest.is_object() {
        return None;
    }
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
    let state = state_of(read_marker(root_fd, id, rel, buf), status, used);
    let last_time = row_display_time(root_fd, id, &manifest, status, journal_stamp, rel);
    let dir = root.join(id).to_string_lossy().into_owned();
    let mut row = build_row(id, dir, &manifest, status, state, last_time)?;
    row.owed = statx_exists(root_fd, &format!("marks/{id}.owed"));
    let mut host = valid.as_ref().filter(|_| row.busy()).and_then(|(_, host)| host_process(host));
    if !runs(host, alive) { (row.state, host) = (SessionState::Ended, None); }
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
mod tests {
    use super::*;
    use rustix::fs::{Timespec, Timestamps};
    use serde_json::json;
    use tempfile::TempDir;

    fn read_one(root: &Path, id: &str) -> io::Result<Option<SessionRow>> {
        super::read_one(root, id, romacs_keeper::process::alive)
    }

    fn set_mtime(path: &Path, secs: i64, nsec: i64) {
        let ts = Timespec { tv_sec: secs, tv_nsec: nsec };
        let times = Timestamps { last_access: ts, last_modification: ts };
        rustix::fs::utimensat(rustix::fs::CWD, path, &times, rustix::fs::AtFlags::empty()).unwrap();
    }

    fn write_session(
        root: &Path,
        id: &str,
        harness: &str,
        parent: Option<&str>,
        settled: Option<i64>,
        status: Option<Json>,
        mtime: i64,
    ) {
        let dir = root.join(id);
        std::fs::create_dir_all(&dir).unwrap();
        let mut options = json!({"model": format!("{harness}-model"), "effort": "high", "plan": false});
        if let Some(p) = parent {
            options["parent"] = json!(p);
        }
        let manifest = json!({
            "id": id,
            "harness": harness,
            "provider": harness,
            "cwd": "/work/proj",
            "title": format!("Title {id}"),
            "created": stamp_secs((mtime - 10, 0)),
            "options": options,
            "seenSeq": 3,
            "settledSeq": settled,
        });
        let mpath = dir.join("manifest.json");
        std::fs::write(&mpath, manifest.to_string()).unwrap();
        set_mtime(&mpath, mtime, 0);
        if let Some(st) = status {
            let spath = dir.join("status.json");
            std::fs::write(&spath, st.to_string()).unwrap();
            set_mtime(&spath, mtime, 0);
        }
    }

    #[test]
    fn status_validation_accepts_all_harnesses_and_derives_legacy_fallback() {
        let tmp = TempDir::new().unwrap();
        // Valid Claude ring host.
        write_session(
            tmp.path(),
            "s-claude",
            "claude",
            None,
            Some(6),
            Some(json!({"harness": "claude", "hostRun": "r1", "state": "idle", "seq": 12, "turnSeq": 5, "doneSeq": 6, "turns": 3, "failed": null, "updated": 1_700_000_100.5})),
            1_700_000_100,
        );
        std::fs::write(tmp.path().join("s-claude/host.json"), json!({"ring": true, "hostRun": "r1"}).to_string()).unwrap();

        // Valid non-ring Codex and agy hosts (no `ring: true`).
        write_session(
            tmp.path(),
            "s-codex",
            "codex",
            None,
            None,
            Some(json!({"harness": "codex", "hostRun": "rc", "state": "ask", "seq": 7, "turnSeq": 6, "doneSeq": 4, "attention": 1, "updated": 1_700_000_200.0})),
            1_700_000_200,
        );
        std::fs::write(tmp.path().join("s-codex/host.json"), json!({"hostRun": "rc"}).to_string()).unwrap();
        write_session(
            tmp.path(),
            "s-agy",
            "agy",
            None,
            None,
            Some(json!({"harness": "agy", "hostRun": "ra", "state": "running", "seq": 9, "turnSeq": 8, "doneSeq": 4, "updated": 1_700_000_210.0})),
            1_700_000_210,
        );
        std::fs::write(tmp.path().join("s-agy/host.json"), json!({"hostRun": "ra"}).to_string()).unwrap();

        // Pre-ring legacy dir without status.json -> derived from manifest + journal/markers.
        write_session(tmp.path(), "s-legacy", "codex", None, None, None, 1_700_000_050);
        let jpath = tmp.path().join("s-legacy/journal.jsonl");
        std::fs::write(&jpath, "{\"seq\":1}\n").unwrap();
        set_mtime(&jpath, 1_700_000_055, 0);

        // Notes-only host invalidates stale status.json -> falls back to derived idle (not ask).
        write_session(
            tmp.path(),
            "s-notes",
            "claude",
            None,
            None,
            Some(json!({"harness": "claude", "hostRun": "r3", "state": "ask", "seq": 4, "doneSeq": 4})),
            1_700_000_090,
        );
        std::fs::write(tmp.path().join("s-notes/host.json"), json!({"notesOnly": true}).to_string()).unwrap();

        // Mismatched harness or hostRun -> falls back to derived state (not stale status).
        write_session(
            tmp.path(),
            "s-stale",
            "codex",
            None,
            None,
            Some(json!({"harness": "claude", "hostRun": "old", "state": "ask", "seq": 4, "doneSeq": 4})),
            1_700_000_070,
        );
        std::fs::write(tmp.path().join("s-stale/host.json"), json!({"hostRun": "new"}).to_string()).unwrap();

        let claude = read_one(tmp.path(), "s-claude").unwrap().unwrap();
        assert_eq!(claude.input_seq, Some(5));
        assert_eq!(claude.done_seq, 6);
        assert_eq!(claude.settled_seq, Some(6));
        assert_eq!(claude.turns, Some(3));
        let codex = read_one(tmp.path(), "s-codex").unwrap().unwrap();
        assert_eq!(codex.state, SessionState::WaitingApproval);
        assert_eq!(codex.harness, "codex");
        assert_eq!(codex.turns, None, "a status with no count says none");
        let agy = read_one(tmp.path(), "s-agy").unwrap().unwrap();
        assert_eq!(agy.state, SessionState::Running);
        assert_eq!(agy.harness, "agy");
        let legacy = read_one(tmp.path(), "s-legacy").unwrap().unwrap();
        assert_eq!(legacy.state, SessionState::Idle);
        assert_eq!(legacy.last_time, Some(1_700_000_055.0));
        assert_eq!(read_one(tmp.path(), "s-notes").unwrap().unwrap().state, SessionState::Idle);
        assert_eq!(read_one(tmp.path(), "s-stale").unwrap().unwrap().state, SessionState::Idle);
    }

    #[test]
    fn dead_and_reused_host_pid_resolves_to_ended() {
        let tmp = TempDir::new().unwrap();
        // Dead PID -> ended.
        write_session(
            tmp.path(),
            "s-dead",
            "codex",
            None,
            None,
            Some(json!({"harness": "codex", "hostRun": "999999999-1", "state": "running", "seq": 5, "doneSeq": 0})),
            1_700_000_100,
        );
        std::fs::write(tmp.path().join("s-dead/host.json"), json!({"pid": 999_999_999_u32, "hostRun": "999999999-1"}).to_string()).unwrap();
        assert_eq!(read_one(tmp.path(), "s-dead").unwrap().unwrap().state, SessionState::Ended);

        // Reused PID (our own PID, wrong startTime) -> ended.
        let pid = std::process::id();
        write_session(
            tmp.path(),
            "s-reused",
            "agy",
            None,
            None,
            Some(json!({"harness": "agy", "hostRun": format!("{pid}-1"), "state": "ask", "seq": 5, "doneSeq": 0})),
            1_700_000_100,
        );
        std::fs::write(tmp.path().join("s-reused/host.json"), json!({"pid": pid, "startTime": u64::MAX, "hostRun": format!("{pid}-1")}).to_string()).unwrap();
        assert_eq!(read_one(tmp.path(), "s-reused").unwrap().unwrap().state, SessionState::Ended);

        // Live PID with matching startTime -> running.
        let started_at = romacs_keeper::process::start(pid).unwrap();
        write_session(
            tmp.path(),
            "s-live",
            "claude",
            None,
            None,
            Some(json!({"harness": "claude", "hostRun": format!("{pid}-1"), "state": "running", "seq": 5, "doneSeq": 0})),
            1_700_000_100,
        );
        std::fs::write(tmp.path().join("s-live/host.json"), json!({"pid": pid, "startTime": started_at, "hostRun": format!("{pid}-1")}).to_string()).unwrap();
        assert_eq!(read_one(tmp.path(), "s-live").unwrap().unwrap().state, SessionState::Running);
    }

    #[test]
    fn row_projects_native_identity_and_owner_lock_excludes_second_open() {
        let tmp = TempDir::new().unwrap();
        let d1 = tmp.path().join("aa000001");
        std::fs::create_dir_all(&d1).unwrap();
        std::fs::write(
            d1.join("manifest.json"),
            json!({"id": "aa000001", "harness": "claude", "configDir": "/c", "harnessSession": "nat-1", "imported": {"path": "/p/1.jsonl"}}).to_string(),
        ).unwrap();
        let row = read_one(tmp.path(), "aa000001").unwrap().unwrap();
        assert_eq!(row.config_dir.as_deref(), Some("/c"));
        assert_eq!(row.harness_session.as_deref(), Some("nat-1"));
        assert_eq!(row.imported_path.as_deref(), Some("/p/1.jsonl"));

        let lock1 = try_lock_owner(tmp.path()).unwrap();
        assert!(lock1.is_some());
        assert!(try_lock_owner(tmp.path()).unwrap().is_none());
        drop(lock1);
        assert!(try_lock_owner(tmp.path()).unwrap().is_some());
    }

}
