//! Client-side remote connection manager, cached filesystem facade, async
//! remote process pipe bridge, and file-watch event queue.
pub mod cache;
pub mod conn;
pub mod link;
pub mod ops;
mod procs;
pub mod pty_bridge;
pub mod tailscale;
pub mod transport;

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use romacs_remote_proto::msg::{
    ErrorCode, Event, ExecResult, FileAttr, FsInfo, GrepMatch, OpenProbeResult,
    Request, Response, RpcError, SysProcInfo, WatchEventKind,
};
use romacs_remote_proto::path::RemotePath;

use self::cache::{CachedDir, CachedFile};
use self::conn::RemoteConn;
use crate::lock;

pub use self::procs::{Exit, Launch, RemoteProcBridge, RemoteProcess};

const DEFAULT_CACHE_TTL: Duration = Duration::from_secs(5);

#[derive(Debug, Clone)]
pub struct ConnectionSummary {
    pub key: String,
    pub transport: String,
    pub backend: String,
    pub user: String,
    pub home: String,
    pub hostname: String,
    pub os: String,
    pub arch: String,
    pub alive: bool,
    pub rtt_us: u64,
    pub rpcs_sent: u64,
    pub cache_hits: u64,
    pub cache_misses: u64,
}

#[derive(Debug, Clone)]
pub struct QueuedWatchEvent {
    pub conn_key: String,
    pub watch_id: u64,
    pub path: String,
    pub kind: WatchEventKind,
    pub renamed_to: Option<String>,
}

type WatchQueue = Arc<Mutex<VecDeque<QueuedWatchEvent>>>;

pub struct RemoteManager {
    conns: Mutex<HashMap<String, Arc<RemoteConn>>>,
    watches: WatchQueue,
    cache_ttl: Duration,
}

impl Default for RemoteManager {
    fn default() -> Self {
        Self::new(DEFAULT_CACHE_TTL)
    }
}

impl RemoteManager {
    pub fn new(cache_ttl: Duration) -> Self {
        Self {
            conns: Mutex::new(HashMap::new()),
            watches: Arc::new(Mutex::new(VecDeque::new())),
            cache_ttl,
        }
    }

    pub fn is_connected(&self, remote: &RemotePath) -> bool {
        let key = remote.connection_key();
        lock(&self.conns).get(&key)
            .is_some_and(|c| c.is_alive())
    }

    pub fn get_or_connect(&self, remote: &RemotePath) -> Result<Arc<RemoteConn>, RpcError> {
        let key = remote.connection_key();
        {
            let guard = lock(&self.conns);
            if let Some(conn) = guard.get(&key)
                && conn.is_alive()
            {
                return Ok(Arc::clone(conn));
            }
        }
        let watches = Arc::clone(&self.watches);
        let key_for_sink = key.clone();
        let sink = Arc::new(move |ev: Event| {
            handle_remote_event(&key_for_sink, ev, &watches);
        });
        let conn = transport::connect_remote(remote, self.cache_ttl, sink)?;
        lock(&self.conns).insert(key, Arc::clone(&conn));
        Ok(conn)
    }

    pub fn remote_home(&self, remote: &RemotePath) -> Result<String, RpcError> {
        Ok(self.get_or_connect(remote)?.hello.home.clone())
    }

    pub fn disconnect(&self, key: &str) -> bool {
        let removed = lock(&self.conns).remove(key);
        if let Some(conn) = removed {
            conn.close();
            true
        } else {
            false
        }
    }

    pub fn disconnect_all(&self) -> usize {
        let drained: Vec<_> = lock(&self.conns).drain()
            .collect();
        let n = drained.len();
        for (_, conn) in drained {
            conn.close();
        }
        n
    }

    pub fn summaries(&self) -> Vec<ConnectionSummary> {
        let guard = lock(&self.conns);
        let mut out: Vec<_> = guard
            .values()
            .map(|c| {
                let (hits, misses) = lock(&c.cache).counters();
                ConnectionSummary {
                    key: c.key.clone(),
                    transport: c.transport_kind.clone(),
                    backend: c.hello.backend.clone(),
                    user: c.hello.user.clone(),
                    home: c.hello.home.clone(),
                    hostname: c.hello.hostname.clone(),
                    os: c.hello.os.clone(),
                    arch: c.hello.arch.clone(),
                    alive: c.is_alive(),
                    rtt_us: c.last_rtt_us.load(Ordering::Relaxed),
                    rpcs_sent: c.rpcs_sent.load(Ordering::Relaxed),
                    cache_hits: hits,
                    cache_misses: misses,
                }
            })
            .collect();
        out.sort_by(|a, b| a.key.cmp(&b.key));
        out
    }

    pub fn invalidate(&self, remote: &RemotePath) {
        let key = remote.connection_key();
        if let Some(conn) = lock(&self.conns).get(&key)
        {
            lock(&conn.cache).invalidate_path(&remote.localname);
        }
    }

    pub fn stat(&self, remote: &RemotePath, follow: bool) -> Result<Option<FileAttr>, RpcError> {
        let conn = self.get_or_connect(remote)?;
        let (cached, asked) = conn.recall(|cache| cache.get_stat(&remote.localname, follow));
        if let Some(cached) = cached {
            return Ok(cached);
        }
        match conn.call(Request::Stat { path: remote.localname.clone(), follow_links: follow })? {
            Response::Stat { attr, watched } => {
                let mut cache = lock(&conn.cache);
                let watched = cache.promised(watched, asked);
                cache.put_stat(&remote.localname, follow, attr.clone(), watched);
                Ok(attr)
            }
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected stat reply: {other:?}"))),
        }
    }

    pub fn access(&self, remote: &RemotePath, mode: u8) -> Result<bool, RpcError> {
        let conn = self.get_or_connect(remote)?;
        match conn.call(Request::Access { path: remote.localname.clone(), mode })? {
            Response::Bool(ok) => Ok(ok),
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected access reply: {other:?}"))),
        }
    }

    pub fn truename(&self, remote: &RemotePath) -> Result<String, RpcError> {
        let conn = self.get_or_connect(remote)?;
        if let Some(cached) = lock(&conn.cache).get_truename(&remote.localname) {
            return Ok(cached);
        }
        match conn.call(Request::Truename { path: remote.localname.clone() })? {
            Response::Text(t) => {
                lock(&conn.cache).put_truename(&remote.localname, t.clone());
                Ok(t)
            }
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected truename reply: {other:?}"))),
        }
    }

    pub fn open_probe(&self, remote: &RemotePath, find_vc: bool) -> Result<OpenProbeResult, RpcError> {
        let conn = self.get_or_connect(remote)?;
        let (cached, asked) = conn.recall(|cache| cache.get_probe(&remote.localname));
        if let Some(cached) = cached {
            return Ok(cached);
        }
        match conn.call(Request::OpenProbe { path: remote.localname.clone(), find_vc })? {
            Response::OpenProbe { probe, watched } => {
                let mut cache = lock(&conn.cache);
                let watched = cache.promised(watched, asked);
                cache.put_probe(&remote.localname, probe.clone(), watched);
                Ok(probe)
            }
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected probe reply: {other:?}"))),
        }
    }

    pub fn read_dir(&self, remote: &RemotePath, with_attrs: bool) -> Result<CachedDir, RpcError> {
        let conn = self.get_or_connect(remote)?;
        let (cached, asked) = conn.recall(|cache| cache.get_dir(&remote.localname));
        if let Some(cached) = cached
            && (!with_attrs || cached.entries.iter().all(|e| e.attr.is_some()))
        {
            return Ok(cached);
        }
        match conn.call(Request::ReadDir { path: remote.localname.clone(), with_attrs, watch: true })? {
            Response::DirListing { entries, uid_names, gid_names, watched } => {
                let mut cache = lock(&conn.cache);
                let watched = cache.promised(watched, asked);
                let listing = CachedDir { entries, uid_names, gid_names, watched };
                cache.put_dir(&remote.localname, listing.clone());
                Ok(listing)
            }
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected dir reply: {other:?}"))),
        }
    }

    pub fn read_file(
        &self,
        remote: &RemotePath,
        offset: u64,
        max_bytes: Option<u64>,
    ) -> Result<(Vec<u8>, u64, i64, u32), RpcError> {
        let conn = self.get_or_connect(remote)?;
        let full_read = offset == 0 && max_bytes.is_none();
        let (known, asked) = conn.recall(|cache| {
            let path = &remote.localname;
            full_read.then(|| cache.get_file_fresh(path).ok_or_else(|| cache.get_file_stale(path)))
        });
        let stale = match known {
            Some(Ok(f)) => return Ok((f.data, f.total_size, f.mtime_sec, f.mtime_nsec)),
            Some(Err(stale)) => stale,
            None => None,
        };
        let if_hash = stale.as_ref().map(|f| f.sha256.clone());
        match conn.call(Request::ReadFile {
            path: remote.localname.clone(),
            offset,
            max_bytes,
            if_hash_differs: if_hash,
        })? {
            Response::FileData { data, total_size, mtime_sec, mtime_nsec, sha256, unchanged, watched } => {
                let bytes = if unchanged {
                    stale.map_or(data, |f| f.data)
                } else {
                    data
                };
                if full_read {
                    let cached = CachedFile { data: bytes.clone(), total_size, mtime_sec, mtime_nsec, sha256 };
                    let mut cache = lock(&conn.cache);
                    let watched = cache.promised(watched, asked);
                    cache.put_file(&remote.localname, cached, watched);
                }
                Ok((bytes, total_size, mtime_sec, mtime_nsec))
            }
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected read reply: {other:?}"))),
        }
    }

    pub fn write_file(
        &self,
        remote: &RemotePath,
        data: Vec<u8>,
        offset: Option<u64>,
        append: bool,
        atomic: bool,
        mode: Option<u32>,
    ) -> Result<(u64, Option<FileAttr>), RpcError> {
        let conn = self.get_or_connect(remote)?;
        let resp = conn.call(Request::WriteFile {
            path: remote.localname.clone(),
            data,
            offset,
            append,
            atomic,
            mode,
        })?;
        lock(&conn.cache).invalidate_path(&remote.localname);
        match resp {
            Response::WriteOk { written, attr } => {
                if let Some(ref a) = attr {
                    lock(&conn.cache).put_stat(&remote.localname, false, Some(a.clone()), false);
                }
                Ok((written, attr))
            }
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected write reply: {other:?}"))),
        }
    }

    pub fn exec_sync<F>(
        &self,
        remote: &RemotePath,
        program: String,
        args: Vec<String>,
        env: Vec<(String, String)>,
        stdin: Option<Vec<u8>>,
        capture_stdout: bool,
        capture_stderr: bool,
        poll_quit: F,
    ) -> Result<ExecResult, RpcError>
    where
        F: FnMut() -> bool,
    {
        let conn = self.get_or_connect(remote)?;
        let cwd = if remote.localname.is_empty() { conn.hello.home.clone() } else { remote.localname.clone() };
        match conn.call_quittable(
            Request::Exec { program, args, cwd, env, stdin, capture_stdout, capture_stderr },
            Duration::from_mins(5),
            poll_quit,
        )? {
            Response::Exec(res) => Ok(res),
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected exec reply: {other:?}"))),
        }
    }

    /// Start LAUNCH on REMOTE's host, in its own directory by default, and
    /// return local pipes to it for `romacs-vm` or `romacs-term`.
    pub fn spawn_process(&self, remote: &RemotePath, mut launch: Launch) -> Result<RemoteProcBridge, RpcError> {
        let conn = self.get_or_connect(remote)?;
        if launch.cwd.is_empty() {
            launch.cwd.clone_from(if remote.localname.is_empty() { &conn.hello.home } else { &remote.localname });
        }
        conn.spawn_process(launch)
    }

    pub fn drain_watch_events(&self) -> Vec<QueuedWatchEvent> {
        lock(&self.watches).drain(..)
            .collect()
    }

    pub fn statvfs(&self, remote: &RemotePath) -> Result<FsInfo, RpcError> {
        let conn = self.get_or_connect(remote)?;
        match conn.call(Request::StatVfs { path: remote.localname.clone() })? {
            Response::FsInfo(info) => Ok(info),
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected statvfs reply: {other:?}"))),
        }
    }

    pub fn project_files(&self, remote: &RemotePath, ignores: Vec<String>, max_entries: u32) -> Result<Vec<String>, RpcError> {
        let conn = self.get_or_connect(remote)?;
        match conn.call(Request::ProjectFiles { root: remote.localname.clone(), ignores, max_entries })? {
            Response::TextList(files) => Ok(files),
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected project_files reply: {other:?}"))),
        }
    }

    pub fn grep(&self, remote: &RemotePath, pattern: String, case_insensitive: bool, max_matches: u32) -> Result<Vec<GrepMatch>, RpcError> {
        let conn = self.get_or_connect(remote)?;
        match conn.call(Request::Grep { root: remote.localname.clone(), pattern, case_insensitive, max_matches })? {
            Response::GrepMatches(matches) => Ok(matches),
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected grep reply: {other:?}"))),
        }
    }

    pub fn system_processes(&self, remote: &RemotePath) -> Result<Vec<SysProcInfo>, RpcError> {
        let conn = self.get_or_connect(remote)?;
        match conn.call(Request::SystemProcesses)? {
            Response::SysProcs(procs) => Ok(procs),
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected sysprocs reply: {other:?}"))),
        }
    }
}

fn handle_remote_event(conn_key: &str, ev: Event, watches: &WatchQueue) {
    if let Event::WatchEvent { watch_id, path, kind, renamed_to } = ev {
        lock(watches).push_back(QueuedWatchEvent { conn_key: conn_key.to_owned(), watch_id, path, kind, renamed_to });
    }
}
