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
use std::collections::HashSet;
use std::fs::File;
use std::hash::BuildHasher;
use std::io::{self, Read};
use std::path::Path;

use crate::worker_jobs::Stop;

fn stopped() -> io::Error {
    io::Error::new(io::ErrorKind::Interrupted, "scan given up")
}

/// A nanosecond wall-clock timestamp `(seconds, nanoseconds)`.
pub type Stamp = (i64, i64);

mod changes;
mod window;
pub use changes::rows_since;
pub use window::{Query, Term, Window, read_window};

/// A change cursor. At the floor, keys distinguish same-tick renames
/// and appends. Keys above it also encode the exact time, for writes
/// overlapping a scan (see `changes`).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SincePlace {
    pub stamp: Stamp,
    pub at_floor: Vec<String>,
}

/// A session's summary row, matching the 23 columns of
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
    pub state: String,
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
}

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

/// List candidate subdirectory names in `root` using `d_type` when available.
fn dir_names(root: &Path) -> io::Result<Vec<String>> {
    match dir_entries(root) {
        Ok(entries) => Ok(entries.flatten().collect()),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(err) => Err(err),
    }
}

// Request lookups must reject partial listings. Other board scans have
// historically skipped individual unreadable entries.
fn dir_entries(root: &Path) -> io::Result<impl Iterator<Item = io::Result<String>> + use<>> {
    // HOST(std::fs, read_dir, pure): list session directories under the agent state root
    Ok(std::fs::read_dir(root)?.filter_map(|entry| candidate_name(entry).transpose()))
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

/// List session directory names under `root`, optionally matching `prefix`,
/// checking `manifest.json` presence via `statx` with zero file reads.
///
/// # Errors
/// Returns an I/O error if `root` exists but cannot be opened or listed.
pub fn list_ids(root: &Path, prefix: Option<&str>) -> io::Result<Vec<String>> {
    let Some(root_fd) = open_root(root)? else {
        return Ok(Vec::new());
    };
    let mut ids = Vec::new();
    let mut rel = String::with_capacity(64);
    for id in dir_names(root)? {
        if prefix.is_none_or(|p| id.starts_with(p)) && statx_exists(&root_fd, rel_path(&mut rel, &id, "/manifest.json")) {
            ids.push(id);
        }
    }
    ids.sort();
    Ok(ids)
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
/// `startTime` when recorded (`stat::process_alive`).
fn host_pid_alive(host: &Json) -> bool {
    let Some(pid) = host_pid(host) else {
        return true;
    };
    super::stat::process_alive(pid, host.get("startTime").and_then(Json::as_u64))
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
#[expect(clippy::cast_precision_loss, reason = "Unix epoch timestamps fit in f64 with sub-microsecond precision")]
fn stamp_secs(stamp: Stamp) -> f64 {
    stamp.0 as f64 + (stamp.1 as f64) * 1e-9
}

/// Map a ring host `status.json` state string to the board/row state name.
fn map_host_state(raw: &str) -> &'static str {
    match raw {
        "ask" | "waiting-approval" => "waiting-approval",
        "exited" | "ended" => "ended",
        "starting" => "starting",
        "running" => "running",
        "idle" => "idle",
        "unstarted" => "unstarted",
        _ => "detached",
    }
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

fn read_stopped_state(root_fd: &OwnedFd, id: &str, rel: &mut String, buf: &mut Vec<u8>) -> Option<&'static str> {
    let path = rel_path(rel, id, "/stopped");
    statx_exists(root_fd, path).then(|| {
        if read_bytes_at(root_fd, path, buf) && buf.as_slice() == b"reaped" { "idle" } else { "ended" }
    })
}

fn derive_state(
    root_fd: &OwnedFd,
    id: &str,
    manifest: &Json,
    valid: Option<&(Json, Json)>,
    has_journal: bool,
    rel: &mut String,
    buf: &mut Vec<u8>,
) -> &'static str {
    if statx_exists(root_fd, rel_path(rel, id, "/cancelled")) {
        "ended"
    } else if let Some(st) = read_stopped_state(root_fd, id, rel, buf) {
        st
    } else if let Some((st, host)) = valid {
        let mapped = map_host_state(st.get("state").and_then(Json::as_str).unwrap_or("detached"));
        if matches!(mapped, "starting" | "running" | "waiting-approval") && !host_pid_alive(host) {
            "ended"
        } else {
            mapped
        }
    } else if has_journal || json_i64(manifest, "seenSeq").is_some() {
        "idle"
    } else {
        "unstarted"
    }
}

/// Build a `SessionRow` from `manifest.json` plus optional validated `status.json`.
fn build_row(
    fallback_id: &str,
    dir: String,
    manifest: &Json,
    status: Option<&Json>,
    state: String,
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
    })
}

/// Whether JSON text `buf` may hold the string `needle` as a value: its
/// bytes appear raw, or `buf` has an escape, which only decoding can judge.
/// Cheap rejection before a parse, never a match on its own.
fn may_hold(buf: &[u8], needle: &str) -> bool {
    memchr::memmem::find(buf, needle.as_bytes()).is_some() || memchr::memchr(b'\\', buf).is_some()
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

/// Read one session directory into `SessionRow` (using validated `status.json`
/// when `host.json` matches and the supervisor PID is live, else deriving
/// legacy/ended state from `manifest.json`, markers, and `journal.jsonl`),
/// and whether `status.json` said it.
fn read_dir(
    root: &Path,
    root_fd: &OwnedFd,
    id: &str,
    parent_filter: Option<&str>,
    rel: &mut String,
    buf: &mut Vec<u8>,
) -> Option<(SessionRow, bool)> {
    if !read_bytes_at(root_fd, rel_path(rel, id, "/manifest.json"), buf) {
        return None;
    }
    if parent_filter.is_some_and(|p| !may_hold(buf, p)) {
        return None;
    }
    let manifest: Json = serde_json::from_slice(buf).ok()?;
    if parent_filter.is_some_and(|p| manifest_parent(&manifest) != Some(p)) {
        return None;
    }
    let valid = read_valid_status(root_fd, id, &manifest, rel, buf);
    let journal_stamp = if valid.is_none() {
        statx_mtime(root_fd, rel_path(rel, id, "/journal.jsonl"))
    } else {
        None
    };
    let state = derive_state(root_fd, id, &manifest, valid.as_ref(), journal_stamp.is_some(), rel, buf);
    let last_time = row_display_time(root_fd, id, &manifest, valid.as_ref().map(|(s, _)| s), journal_stamp, rel);
    let dir = root.join(id).to_string_lossy().into_owned();
    let row = build_row(id, dir, &manifest, valid.as_ref().map(|(s, _)| s), state.to_owned(), last_time)?;
    Some((row, valid.is_some()))
}

fn sort_rows_desc(rows: &mut [SessionRow]) {
    rows.sort_by(|a, b| b.last_time.unwrap_or(0.0).total_cmp(&a.last_time.unwrap_or(0.0)).then_with(|| b.id.cmp(&a.id)));
}

/// Read a single session row by `id` from disk, or `None` if absent.
///
/// # Errors
/// Returns an I/O error if `root` exists but cannot be opened.
pub fn read_one(root: &Path, id: &str) -> io::Result<Option<SessionRow>> {
    if !is_candidate_name(id) || id.contains('/') {
        return Ok(None);
    }
    let Some(root_fd) = open_root(root)? else {
        return Ok(None);
    };
    let mut rel = String::with_capacity(id.len() + 16);
    let mut buf = Vec::with_capacity(4096);
    Ok(read_dir(root, &root_fd, id, None, &mut rel, &mut buf).map(|(row, _)| row))
}

/// Read every non-excluded session row in `root` (optionally filtered to
/// direct children of `parent`), sorted newest first.
///
/// # Errors
/// Returns an I/O error if `root` exists but cannot be opened or listed,
/// or `Interrupted` once STOP holds.
pub fn read_all<S: BuildHasher + Sync>(
    root: &Path, parent: Option<&str>, exclude: &HashSet<String, S>, stop: Stop<'_>,
) -> io::Result<Vec<SessionRow>> {
    let Some(root_fd) = open_root(root)? else { return Ok(Vec::new()) };
    let names = dir_names(root)?;
    let mut rows: Vec<SessionRow> = super::par_map_chunks(&names, 256, |chunk| {
        let (mut out, mut rel, mut buf) = (Vec::new(), String::with_capacity(64), Vec::with_capacity(4096));
        for id in chunk {
            if stop() { break; }
            if !exclude.contains(id)
                && let Some((row, _)) = read_dir(root, &root_fd, id, parent, &mut rel, &mut buf)
            {
                out.push(row);
            }
        }
        out
    }).into_iter().flatten().collect();
    if stop() { return Err(stopped()); }
    sort_rows_desc(&mut rows);
    Ok(rows)
}

mod requests;
pub use requests::find_requested;
pub(crate) use requests::{Matches, requested};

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

    /// Two writes made between rows of a single scan. It has already
    /// passed the first directory but will see the second directory's
    /// later write. Moving straight to the latter's stamp loses the first.
    #[test]
    fn rows_since_does_not_skip_a_peer_write_in_an_earlier_directory() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let tmp = TempDir::new().unwrap();
        let root = tmp.path();
        for id in ["aa000001", "bb000002"] {
            std::fs::create_dir(root.join(id)).unwrap();
            let manifest = root.join(id).join("manifest.json");
            std::fs::write(&manifest, "{}").unwrap();
            set_mtime(&manifest, 1_700_000_000, 0);
        }
        let ids = dir_names(root).unwrap();
        let (_, before) = rows_since(root, None, &|| false).unwrap();
        let visits = AtomicUsize::new(0);
        let write_between = || {
            if visits.fetch_add(1, Ordering::Relaxed) == 1 {
                // Both stamps are later than the start of this scan.
                let now = crate::host::clock().duration_since(std::time::UNIX_EPOCH).unwrap();
                for (n, id) in ids.iter().enumerate() {
                    set_mtime(&root.join(id).join("manifest.json"), now.as_secs().cast_signed() + 2, i64::try_from(n).unwrap());
                }
            }
            false
        };
        let (first, next) = rows_since(root, Some(&before), &write_between).unwrap();
        assert_eq!(first, ids[1..]);
        let (later, end) = rows_since(root, Some(&next), &|| false).unwrap();
        assert_eq!(later, ids[..1], "the already visited directory must be reported on the next scan");
        assert!(rows_since(root, Some(&end), &|| false).unwrap().0.is_empty());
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
            Some(json!({"harness": "claude", "hostRun": "r1", "state": "idle", "seq": 12, "turnSeq": 5, "doneSeq": 6, "failed": null, "updated": 1_700_000_100.5})),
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
        let codex = read_one(tmp.path(), "s-codex").unwrap().unwrap();
        assert_eq!(codex.state, "waiting-approval");
        assert_eq!(codex.harness, "codex");
        let agy = read_one(tmp.path(), "s-agy").unwrap().unwrap();
        assert_eq!(agy.state, "running");
        assert_eq!(agy.harness, "agy");
        let legacy = read_one(tmp.path(), "s-legacy").unwrap().unwrap();
        assert_eq!(legacy.state, "idle");
        assert_eq!(legacy.last_time, Some(1_700_000_055.0));
        assert_eq!(read_one(tmp.path(), "s-notes").unwrap().unwrap().state, "idle");
        assert_eq!(read_one(tmp.path(), "s-stale").unwrap().unwrap().state, "idle");
    }

    /// Linux's: it reads the test's own start time from /proc.
    #[cfg(target_os = "linux")]
    #[test]
    fn dead_and_reused_host_pid_resolves_to_ended() {
        use super::super::stat::parse_proc_stat;
        assert_eq!(
            parse_proc_stat("42 (romacs (agent)) S 1 42 42 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 123456 0"),
            Some((b'S', 123_456))
        );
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
        assert_eq!(read_one(tmp.path(), "s-dead").unwrap().unwrap().state, "ended");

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
        assert_eq!(read_one(tmp.path(), "s-reused").unwrap().unwrap().state, "ended");

        // Live PID with matching startTime -> running.
        let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).unwrap();
        let (_, started_at) = parse_proc_stat(&stat).unwrap();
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
        assert_eq!(read_one(tmp.path(), "s-live").unwrap().unwrap().state, "running");
    }

    #[test]
    fn rows_since_detects_stopped_marker_host_json_and_tied_mtimes() {
        let tmp = TempDir::new().unwrap();
        write_session(
            tmp.path(),
            "aa000001",
            "claude",
            None,
            None,
            Some(json!({"state": "idle", "seq": 2, "doneSeq": 2, "updated": 1_700_000_010.0})),
            1_700_000_010,
        );
        let (_, place) = rows_since(tmp.path(), None, &|| false).unwrap();
        let stopped = tmp.path().join("aa000001/stopped");
        std::fs::write(&stopped, "").unwrap();
        set_mtime(&stopped, 1_700_000_020, 5);
        let (changed, next) = rows_since(tmp.path(), Some(&place), &|| false).unwrap();
        assert_eq!(changed, vec!["aa000001"]);
        assert_eq!(next.stamp, (1_700_000_020, 5));

        // Write host.json at t=30, poll, then write status.json at the EXACT same mtime t=30.
        let host_json = tmp.path().join("aa000001/host.json");
        std::fs::write(&host_json, json!({"hostRun": "r-tie"}).to_string()).unwrap();
        set_mtime(&host_json, 1_700_000_030, 7);
        let (changed2, next2) = rows_since(tmp.path(), Some(&next), &|| false).unwrap();
        assert_eq!(changed2, vec!["aa000001"]);
        assert_eq!(next2.stamp, (1_700_000_030, 7));

        let status_json = tmp.path().join("aa000001/status.json");
        let status_tmp = tmp.path().join("aa000001/status.tmp");
        std::fs::write(&status_tmp, json!({"hostRun": "r-tie", "state": "starting"}).to_string()).unwrap();
        std::fs::rename(&status_tmp, &status_json).unwrap();
        set_mtime(&status_json, 1_700_000_030, 7);
        let (changed3, next3) = rows_since(tmp.path(), Some(&next2), &|| false).unwrap();
        assert_eq!(changed3, vec!["aa000001"]);
        assert_eq!(next3.stamp, (1_700_000_030, 7));

        // Unchanged poll at the same floor reports nothing.
        let (changed4, _) = rows_since(tmp.path(), Some(&next3), &|| false).unwrap();
        assert!(changed4.is_empty());

        // Atomic rename of status.json itself at the same mtime (new inode) still reports changed.
        std::fs::write(&status_tmp, json!({"hostRun": "r-tie", "state": "idle"}).to_string()).unwrap();
        std::fs::rename(&status_tmp, &status_json).unwrap();
        set_mtime(&status_json, 1_700_000_030, 7);
        let (changed5, _) = rows_since(tmp.path(), Some(&next3), &|| false).unwrap();
        assert_eq!(changed5, vec!["aa000001"]);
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

    #[test]
    fn rows_and_retries_agree_on_the_client_request() {
        let tmp = TempDir::new().unwrap();
        let id = "bb000001";
        let dir = tmp.path().join(id);
        std::fs::create_dir(&dir).unwrap();
        let none = HashSet::new();
        for (mut options, expected) in [
            (json!({"clientRequestId": "new"}), Some("new")),
            (json!({"request": "old"}), Some("old")),
            (json!({"clientRequestId": "new", "request": "old"}), Some("new")),
            (json!({"clientRequestId": null, "request": "old"}), None),
            (json!({"clientRequestId": 5, "request": "old"}), None),
        ] {
            options["parent"] = json!("lead");
            let manifest = json!({"id": id, "options": options});
            std::fs::write(dir.join("manifest.json"), manifest.to_string()).unwrap();
            let row = read_one(tmp.path(), id).unwrap().unwrap();
            assert_eq!(row.request.as_deref(), expected);
            for name in ["new", "old"] {
                let found = find_requested(tmp.path(), Some("lead"), name, &none).unwrap();
                assert_eq!(found.as_deref(), (expected == Some(name)).then_some(id));
                assert_eq!(find_requested(tmp.path(), None, name, &none).unwrap(), None);
            }
        }
    }

    #[test]
    fn parent_and_request_filters_decode_escaped_manifests() {
        let tmp = TempDir::new().unwrap();
        let parent = "aa000000-0000-4000-8000-000000000000";
        write_session(tmp.path(), "bb000001", "claude", Some(parent), None, None, 1_700_000_001);
        write_session(tmp.path(), "bb000002", "claude", Some("cc000000-0000-4000-8000-000000000000"), None, None, 1_700_000_002);
        // A writer may escape any character: the parent's first `a` as a,
        // and a request holding a quote.
        let escaped = tmp.path().join("bb000003");
        std::fs::create_dir_all(&escaped).unwrap();
        std::fs::write(
            escaped.join("manifest.json"),
            concat!(r#"{"id":"bb000003","harness":"claude","options":{"parent":""#, "\\u0061",
                    r#"a000000-0000-4000-8000-000000000000","request":"say \"hi\""}}"#),
        ).unwrap();
        // Holding an escape and the parent's bytes elsewhere is no match.
        let decoy = tmp.path().join("bb000004");
        std::fs::create_dir_all(&decoy).unwrap();
        std::fs::write(
            decoy.join("manifest.json"),
            json!({"id": "bb000004", "harness": "claude", "title": format!("about \"{parent}\""), "options": {}}).to_string(),
        ).unwrap();
        let none: HashSet<String> = HashSet::new();
        let mut ids: Vec<String> = read_all(tmp.path(), Some(parent), &none, &|| false).unwrap().into_iter().map(|r| r.id).collect();
        ids.sort();
        assert_eq!(ids, vec!["bb000001", "bb000003"]);
        let all = read_all(tmp.path(), None, &none, &|| false).unwrap();
        let mut by_parent: Vec<&str> =
            all.iter().filter(|r| r.parent.as_deref() == Some(parent)).map(|r| r.id.as_str()).collect();
        by_parent.sort_unstable();
        assert_eq!(by_parent, vec!["bb000001", "bb000003"]);
        assert_eq!(
            find_requested(tmp.path(), Some(parent), "say \"hi\"", &none).unwrap().as_deref(),
            Some("bb000003")
        );
    }
}
