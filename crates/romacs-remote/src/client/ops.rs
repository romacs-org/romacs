//! Mutating filesystem, symlink, permission, watch, and deployment helpers on
//! [`RemoteManager`], each automatically invalidating affected cache entries.
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use romacs_remote_proto::msg::{ErrorCode, Request, Response, RpcError};
use romacs_remote_proto::path::RemotePath;

use super::conn::{LONG_CALL, RemoteConn, closed};
use super::transport::{self, Serve};
use super::{Quit, RemoteManager};
use crate::lock;

impl RemoteManager {
    pub fn read_link(&self, remote: &RemotePath, quit: &mut Quit<'_>) -> Result<Option<String>, RpcError> {
        let conn = self.get_or_connect(remote, quit)?;
        match conn.ask(Request::ReadLink { path: remote.localname.clone() }, quit)? {
            Response::OptText(v) => Ok(v),
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected read_link reply: {other:?}"))),
        }
    }

    /// Have the host of the files CHANGED do OP, which changes them.
    fn change(&self, op: Request, changed: &[&RemotePath], quit: &mut Quit<'_>) -> Result<(), RpcError> {
        let Some(remote) = changed.first() else { return Ok(()) };
        let conn = self.get_or_connect(remote, quit)?;
        let done = conn.ask(op, quit);
        // On an error too: after a quit it may well have been done.
        let mut cache = lock(&conn.cache);
        for path in changed {
            cache.invalidate_path(&path.localname);
        }
        done.map(drop)
    }

    pub fn mkdir(&self, remote: &RemotePath, parents: bool, mode: Option<u32>, quit: &mut Quit<'_>) -> Result<(), RpcError> {
        self.change(Request::Mkdir { path: remote.localname.clone(), parents, mode }, &[remote], quit)
    }

    pub fn remove(&self, remote: &RemotePath, recursive: bool, is_dir: bool, quit: &mut Quit<'_>) -> Result<(), RpcError> {
        self.change(Request::Remove { path: remote.localname.clone(), recursive, is_dir }, &[remote], quit)
    }

    pub fn rename(&self, from: &RemotePath, to: &RemotePath, replace: bool, quit: &mut Quit<'_>) -> Result<(), RpcError> {
        let op = Request::Rename { from: from.localname.clone(), to: to.localname.clone(), replace };
        self.change(op, &[from, to], quit)
    }

    pub fn copy(
        &self,
        from: &RemotePath,
        to: &RemotePath,
        replace: bool,
        preserve_time: bool,
        quit: &mut Quit<'_>,
    ) -> Result<(), RpcError> {
        let op = Request::Copy { from: from.localname.clone(), to: to.localname.clone(), replace, preserve_time };
        self.change(op, &[to], quit)
    }

    pub fn symlink(&self, target: &str, link: &RemotePath, replace: bool, quit: &mut Quit<'_>) -> Result<(), RpcError> {
        let op = Request::Symlink { target: target.to_owned(), link_path: link.localname.clone(), replace };
        self.change(op, &[link], quit)
    }

    pub fn hard_link(&self, target: &str, link: &RemotePath, replace: bool, quit: &mut Quit<'_>) -> Result<(), RpcError> {
        let op = Request::HardLink { target: target.to_owned(), link_path: link.localname.clone(), replace };
        // What is cached of TARGET holds only while it has a single name.
        self.change(op, &[link, &link.with_localname(target)], quit)
    }

    pub fn set_modes(&self, remote: &RemotePath, mode: u32, quit: &mut Quit<'_>) -> Result<(), RpcError> {
        self.change(Request::SetModes { path: remote.localname.clone(), mode }, &[remote], quit)
    }

    pub fn set_times(
        &self,
        remote: &RemotePath,
        atime_sec: i64,
        atime_nsec: u32,
        mtime_sec: i64,
        mtime_nsec: u32,
        quit: &mut Quit<'_>,
    ) -> Result<(), RpcError> {
        let path = remote.localname.clone();
        self.change(Request::SetTimes { path, atime_sec, atime_nsec, mtime_sec, mtime_nsec }, &[remote], quit)
    }

    pub fn resolve_exec_path(&self, remote: &RemotePath, extra: Vec<String>, quit: &mut Quit<'_>) -> Result<Vec<String>, RpcError> {
        let conn = self.get_or_connect(remote, quit)?;
        match conn.ask(Request::ResolveExecPath { extra_paths: extra }, quit)? {
            Response::TextList(dirs) => Ok(dirs),
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected exec_path reply: {other:?}"))),
        }
    }

    pub fn watch_add(&self, remote: &RemotePath, watch_attributes: bool, quit: &mut Quit<'_>) -> Result<(String, u64), RpcError> {
        let conn = self.get_or_connect(remote, quit)?;
        match conn.ask(Request::WatchAdd { path: remote.localname.clone(), watch_attributes }, quit)? {
            Response::WatchId(id) if conn.live.watching.add(id, remote.localname.clone()) => Ok((conn.key.clone(), id)),
            Response::WatchId(_) => Err(closed()),
            other => Err(RpcError::new(ErrorCode::Io, format!("unexpected watch_add reply: {other:?}"))),
        }
    }

    /// End a watch. Nothing depends on the answer, so none is awaited.
    pub fn watch_remove(&self, conn_key: &str, watch_id: u64) {
        if let Some(conn) = lock(&self.conns).get(conn_key)
            && conn.live.watching.remove(watch_id)
        {
            let _ = conn.fire_and_forget(Request::WatchRemove { watch_id });
        }
    }

    pub fn ping_us(&self, remote: &RemotePath, quit: &mut Quit<'_>) -> Result<u64, RpcError> {
        let conn = self.get_or_connect(remote, quit)?;
        conn.ping_us(quit)
    }

    /// Deploy a local `romacs-remote` binary to the remote host, whichever
    /// one it has, then reconnect natively.
    pub fn deploy_native_binary(&self, remote: &RemotePath, local_bin: &Path, quit: &mut Quit<'_>) -> Result<String, RpcError> {
        let bytes = std::fs::read(local_bin).map_err(|e| RpcError::from_io(&e))?;
        let conn = transport::connect(remote, Serve::Deploy, Duration::ZERO, Arc::new(|_| {}), quit)?;
        let bin_path = install(&conn, bytes, quit)?;
        conn.close();
        self.disconnect(&remote.connection_key());
        let reconnected = self.get_or_connect(remote, quit)?;
        Ok(format!("{} ({})", reconnected.hello.backend, bin_path))
    }
}

/// Write the binary DATA where a bootstrap looks for it first, and return
/// where that is.
pub(super) fn install(conn: &RemoteConn, data: Vec<u8>, quit: &mut Quit<'_>) -> Result<String, RpcError> {
    let dir = format!("{}/.cache/romacs/bin", conn.hello.home.trim_end_matches('/'));
    let path = format!("{dir}/romacs-remote");
    conn.ask(Request::Mkdir { path: dir, parents: true, mode: Some(0o755) }, quit)?;
    let write = Request::WriteFile { path: path.clone(), data, offset: None, append: false, atomic: true, mode: Some(0o755) };
    conn.ask_within(write, LONG_CALL, quit)?;
    Ok(path)
}
