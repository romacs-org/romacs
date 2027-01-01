//! Native POSIX filesystem operations for the remote agent.
use std::collections::VecDeque;
use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use romacs_remote_proto::frame::MAX_FRAME_LEN;
use romacs_remote_proto::msg::{
    DirEntry, ErrorCode, FileAttr, FileKind, FsInfo, GrepMatch, OpenProbeResult, Response,
    RpcError, SysProcInfo,
};
use rustc_hash::FxHashMap;
use sha2::{Digest, Sha256};

const VC_MARKERS: [(&str, &str); 4] = [
    (".git", "Git"),
    (".hg", "Hg"),
    (".svn", "SVN"),
    (".bzr", "Bzr"),
];

pub fn file_attr_from_meta(meta: &fs::Metadata, link_target: Option<String>) -> FileAttr {
    let ft = meta.file_type();
    let kind = if ft.is_symlink() {
        FileKind::Symlink
    } else if ft.is_dir() {
        FileKind::Directory
    } else if ft.is_file() {
        FileKind::Regular
    } else if ft.is_fifo() {
        FileKind::Fifo
    } else if ft.is_socket() {
        FileKind::Socket
    } else if ft.is_char_device() {
        FileKind::CharDevice
    } else if ft.is_block_device() {
        FileKind::BlockDevice
    } else {
        FileKind::Other
    };
    FileAttr {
        kind,
        symlink_target: link_target,
        nlinks: meta.nlink(),
        uid: meta.uid(),
        gid: meta.gid(),
        atime_sec: meta.atime(),
        atime_nsec: meta.atime_nsec().try_into().unwrap_or(0),
        mtime_sec: meta.mtime(),
        mtime_nsec: meta.mtime_nsec().try_into().unwrap_or(0),
        ctime_sec: meta.ctime(),
        ctime_nsec: meta.ctime_nsec().try_into().unwrap_or(0),
        size: meta.len(),
        mode: meta.mode(),
        inode: meta.ino(),
        dev: meta.dev(),
    }
}

pub fn stat_path(path: &Path, follow_links: bool) -> Result<Option<FileAttr>, RpcError> {
    let meta_res = if follow_links { fs::metadata(path) } else { fs::symlink_metadata(path) };
    let meta = match meta_res {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) if e.raw_os_error() == Some(20) => return Ok(None),
        Err(e) => return Err(RpcError::from_io(&e)),
    };
    let link_target = if meta.file_type().is_symlink() {
        fs::read_link(path).ok().map(|p| p.to_string_lossy().into_owned())
    } else {
        None
    };
    Ok(Some(file_attr_from_meta(&meta, link_target)))
}

pub fn access_path(path: &Path, mode: u8) -> bool {
    let mut flags = rustix::fs::Access::EXISTS;
    if mode & 4 != 0 {
        flags |= rustix::fs::Access::READ_OK;
    }
    if mode & 2 != 0 {
        flags |= rustix::fs::Access::WRITE_OK;
    }
    if mode & 1 != 0 {
        flags |= rustix::fs::Access::EXEC_OK;
    }
    rustix::fs::access(path, flags).is_ok()
}

pub fn truename(path: &Path) -> String {
    if let Ok(canon) = fs::canonicalize(path) {
        return canon.to_string_lossy().into_owned();
    }
    // Resolve longest existing prefix, then append remaining normalized tail.
    let mut tail: Vec<std::ffi::OsString> = Vec::new();
    let mut cur = path;
    while let Some(name) = cur.file_name() {
        tail.push(name.to_os_string());
        match cur.parent() {
            Some(parent) => {
                cur = parent;
                if let Ok(mut canon) = fs::canonicalize(cur) {
                    for seg in tail.into_iter().rev() {
                        canon.push(seg);
                    }
                    return canon.to_string_lossy().into_owned();
                }
            }
            None => break,
        }
    }
    path.to_string_lossy().into_owned()
}

pub fn find_vc_root(path: &Path) -> Option<(String, String)> {
    let start = if path.is_dir() { path } else { path.parent()? };
    let mut cur = Some(start);
    while let Some(dir) = cur {
        for (marker, kind) in VC_MARKERS {
            if dir.join(marker).exists() {
                return Some((dir.to_string_lossy().into_owned(), kind.to_owned()));
            }
        }
        cur = dir.parent();
    }
    None
}

pub fn open_probe(path: &Path, find_vc: bool) -> Result<OpenProbeResult, RpcError> {
    let attr = stat_path(path, false)?;
    let canonical = truename(path);
    let readable = access_path(path, 4);
    let writable = if attr.is_some() {
        access_path(path, 2)
    } else {
        path.parent().is_some_and(|p| access_path(p, 2))
    };
    let (vc_root, vc_kind) = if find_vc {
        find_vc_root(Path::new(&canonical)).map_or((None, None), |(r, k)| (Some(r), Some(k)))
    } else {
        (None, None)
    };
    Ok(OpenProbeResult { attr, truename: canonical, readable, writable, vc_root, vc_kind })
}

pub struct IdNames {
    users: FxHashMap<u32, String>,
    groups: FxHashMap<u32, String>,
}

impl IdNames {
    pub fn load() -> Self {
        Self {
            users: parse_colon_table("/etc/passwd"),
            groups: parse_colon_table("/etc/group"),
        }
    }

    pub fn user(&self, uid: u32) -> Option<&str> {
        self.users.get(&uid).map(String::as_str)
    }

    pub fn group(&self, gid: u32) -> Option<&str> {
        self.groups.get(&gid).map(String::as_str)
    }
}

fn parse_colon_table(path: &str) -> FxHashMap<u32, String> {
    let mut map = FxHashMap::default();
    let Ok(file) = File::open(path) else { return map };
    for line in BufReader::new(file).lines().map_while(Result::ok) {
        let mut parts = line.split(':');
        let (Some(name), Some(_), Some(id_str)) = (parts.next(), parts.next(), parts.next()) else {
            continue;
        };
        if let Ok(id) = id_str.parse::<u32>() {
            map.entry(id).or_insert_with(|| name.to_owned());
        }
    }
    map
}

pub fn read_dir(path: &Path, with_attrs: bool, watched: bool, ids: &IdNames) -> Result<Response, RpcError> {
    let rd = fs::read_dir(path).map_err(|e| RpcError::from_io(&e))?;
    let mut entries = Vec::new();
    let mut seen_u = FxHashMap::default();
    let mut seen_g = FxHashMap::default();
    if with_attrs {
        for special in [".", ".."] {
            let p = path.join(special);
            let attr = stat_path(&p, false).ok().flatten();
            record_ids(attr.as_ref(), ids, &mut seen_u, &mut seen_g);
            entries.push(DirEntry { name: special.to_owned(), attr });
        }
    }
    for entry in rd {
        let entry = entry.map_err(|e| RpcError::from_io(&e))?;
        let name = entry.file_name().to_string_lossy().into_owned();
        let attr = if with_attrs {
            let a = stat_path(&entry.path(), false).ok().flatten();
            record_ids(a.as_ref(), ids, &mut seen_u, &mut seen_g);
            a
        } else {
            None
        };
        entries.push(DirEntry { name, attr });
    }
    entries.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(Response::DirListing {
        entries,
        uid_names: seen_u.into_iter().collect(),
        gid_names: seen_g.into_iter().collect(),
        watched,
    })
}

fn record_ids(
    attr: Option<&FileAttr>,
    ids: &IdNames,
    users: &mut FxHashMap<u32, String>,
    groups: &mut FxHashMap<u32, String>,
) {
    let Some(a) = attr else { return };
    if let Some(u) = ids.user(a.uid) {
        users.entry(a.uid).or_insert_with(|| u.to_owned());
    }
    if let Some(g) = ids.group(a.gid) {
        groups.entry(a.gid).or_insert_with(|| g.to_owned());
    }
}

pub fn read_file(
    path: &Path,
    offset: u64,
    max_bytes: Option<u64>,
    if_hash_differs: Option<&[u8]>,
    watched: bool,
) -> Result<Response, RpcError> {
    let mut file = File::open(path).map_err(|e| RpcError::from_io(&e))?;
    let meta = file.metadata().map_err(|e| RpcError::from_io(&e))?;
    let total_size = meta.len();
    let mtime_sec = meta.mtime();
    let mtime_nsec = meta.mtime_nsec().try_into().unwrap_or(0);
    if offset > 0 {
        file.seek(SeekFrom::Start(offset)).map_err(|e| RpcError::from_io(&e))?;
    }
    // No more is read than a reply can carry, whatever the file holds.
    let most = MAX_FRAME_LEN as u64;
    let hint = total_size.saturating_sub(offset).min(max_bytes.unwrap_or(most)).min(most);
    let mut data = Vec::with_capacity(usize::try_from(hint).unwrap_or(0));
    file.take(max_bytes.unwrap_or(u64::MAX).min(most + 1))
        .read_to_end(&mut data)
        .map_err(|e| RpcError::from_io(&e))?;
    if data.len() > MAX_FRAME_LEN {
        let error = format!("{} is too large to read whole over the remote link", path.display());
        return Err(RpcError::new(ErrorCode::Io, error));
    }
    let sha256 = Sha256::digest(&data).to_vec();
    let unchanged = if_hash_differs.is_some_and(|h| h == sha256.as_slice());
    if unchanged {
        data = Vec::new();
    }
    Ok(Response::FileData { data, total_size, mtime_sec, mtime_nsec, sha256, unchanged, watched })
}

pub fn write_file(
    path: &Path,
    data: &[u8],
    offset: Option<u64>,
    append: bool,
    atomic: bool,
    mode: Option<u32>,
) -> Result<Response, RpcError> {
    if atomic && !append && offset.is_none() {
        return write_file_atomic(path, data, mode);
    }
    write_in_place(path, data, offset, append, mode)
}

fn write_in_place(
    path: &Path,
    data: &[u8],
    offset: Option<u64>,
    append: bool,
    mode: Option<u32>,
) -> Result<Response, RpcError> {
    let mut opts = OpenOptions::new();
    opts.create(true).write(true);
    if append {
        opts.append(true);
    } else if offset.is_none() {
        opts.truncate(true);
    }
    if let Some(m) = mode {
        opts.mode(m);
    }
    let mut file = opts.open(path).map_err(|e| RpcError::from_io(&e))?;
    if let Some(pos) = offset {
        file.seek(SeekFrom::Start(pos)).map_err(|e| RpcError::from_io(&e))?;
    }
    file.write_all(data).map_err(|e| RpcError::from_io(&e))?;
    let attr = stat_path(path, true).ok().flatten();
    Ok(Response::WriteOk { written: data.len() as u64, attr })
}

/// Replaces the file PATH resolves to through a temporary and a rename, so a
/// symlink stays a link. A hard-linked file, or one another user owns, is
/// truncated in place instead: a rename would split the link or change owner.
/// So is one whose directory takes no new file, or whose group a new file
/// may not have.
fn write_file_atomic(path: &Path, data: &[u8], mode: Option<u32>) -> Result<Response, RpcError> {
    let target = if path.is_symlink() {
        fs::canonicalize(path).map_err(|e| RpcError::from_io(&e))?
    } else {
        path.to_path_buf()
    };
    let meta = fs::metadata(&target).ok();
    if meta.as_ref().is_some_and(|m| !replaceable(m)) {
        return write_in_place(path, data, None, false, mode);
    }
    let kept = mode.or(meta.as_ref().map(|m| m.mode() & 0o7777));
    match replace_via_temp(&target, data, kept, meta.as_ref().map(MetadataExt::gid)) {
        Err(e) if meta.is_some() && refused(&e) => return write_in_place(path, data, None, false, mode),
        replaced => replaced.map_err(|e| RpcError::from_io(&e))?,
    }
    let attr = stat_path(path, true).ok().flatten();
    Ok(Response::WriteOk { written: data.len() as u64, attr })
}

fn replaceable(meta: &fs::Metadata) -> bool {
    meta.nlink() <= 1 && meta.uid() == rustix::process::geteuid().as_raw()
}

/// Whether E says that something may not be done, not that it went wrong.
fn refused(e: &std::io::Error) -> bool {
    matches!(e.kind(), std::io::ErrorKind::PermissionDenied | std::io::ErrorKind::ReadOnlyFilesystem)
}

fn replace_via_temp(target: &Path, data: &[u8], mode: Option<u32>, group: Option<u32>) -> std::io::Result<()> {
    let tmp = temp_beside(target);
    let res = write_temp(&tmp, data, mode, group).and_then(|()| fs::rename(&tmp, target));
    if res.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    res
}

/// A name for a file soon renamed over TARGET. TARGET's own is left out:
/// with more added it could be too long.
fn temp_beside(target: &Path) -> PathBuf {
    let pid = std::process::id();
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.subsec_nanos());
    target.with_file_name(format!(".romacs-tmp-{pid}-{nanos}"))
}

/// Writes DATA to a new file at TMP and syncs it. GROUP comes before the bits
/// of MODE for a group, which are never another one's. MODE goes through
/// fchmod, which the umask does not filter, so a 0664 file keeps its group bit.
/// That comes after the write, which clears setuid and setgid.
fn write_temp(tmp: &Path, data: &[u8], mode: Option<u32>, group: Option<u32>) -> std::io::Result<()> {
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    if let Some(m) = mode {
        opts.mode(m & 0o700);
    }
    let mut f = opts.open(tmp)?;
    f.write_all(data)?;
    if let Some(group) = group && f.metadata()?.gid() != group {
        std::os::unix::fs::fchown(&f, None, Some(group))?;
    }
    if let Some(m) = mode {
        f.set_permissions(fs::Permissions::from_mode(m))?;
    }
    f.sync_all()
}

pub fn mkdir(path: &Path, parents: bool, mode: Option<u32>) -> Result<Response, RpcError> {
    let res = if parents { fs::create_dir_all(path) } else { fs::create_dir(path) };
    res.map_err(|e| RpcError::from_io(&e))?;
    if let Some(m) = mode {
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(m));
    }
    Ok(Response::Ok)
}

pub fn remove(path: &Path, recursive: bool, is_dir: bool) -> Result<Response, RpcError> {
    let res = if recursive {
        fs::remove_dir_all(path)
    } else if is_dir {
        fs::remove_dir(path)
    } else {
        fs::remove_file(path)
    };
    res.map_err(|e| RpcError::from_io(&e))?;
    Ok(Response::Ok)
}

pub fn rename(from: &Path, to: &Path, replace: bool) -> Result<Response, RpcError> {
    if !replace && to.exists() {
        return Err(RpcError::new(ErrorCode::AlreadyExists, format!("File already exists: {}", to.display())));
    }
    fs::rename(from, to).map_err(|e| RpcError::from_io(&e))?;
    Ok(Response::Ok)
}

pub fn copy_file(from: &Path, to: &Path, replace: bool, preserve_time: bool) -> Result<Response, RpcError> {
    if !replace && to.exists() {
        return Err(RpcError::new(ErrorCode::AlreadyExists, format!("File already exists: {}", to.display())));
    }
    let src_meta = fs::metadata(from).map_err(|e| RpcError::from_io(&e))?;
    // Copying truncates TO before it reads FROM.
    if fs::metadata(to).is_ok_and(|to| (to.dev(), to.ino()) == (src_meta.dev(), src_meta.ino())) {
        let error = format!("{} and {} are the same file", from.display(), to.display());
        return Err(RpcError::new(ErrorCode::Io, error));
    }
    fs::copy(from, to).map_err(|e| RpcError::from_io(&e))?;
    if preserve_time {
        keep_group(to, &src_meta).map_err(|e| RpcError::from_io(&e))?;
        set_times(
            to,
            src_meta.atime(),
            src_meta.atime_nsec().try_into().unwrap_or(0),
            src_meta.mtime(),
            src_meta.mtime_nsec().try_into().unwrap_or(0),
        )
        .map_err(|e| RpcError { message: format!("copied without its times: {}", e.message), ..e })?;
    }
    Ok(Response::Ok)
}

/// Gives the copy at PATH the group of META's file, or that group's bits to
/// nobody.
fn keep_group(path: &Path, meta: &fs::Metadata) -> std::io::Result<()> {
    if fs::metadata(path)?.gid() == meta.gid() {
        return Ok(());
    }
    let kept = std::os::unix::fs::chown(path, None, Some(meta.gid())).is_ok();
    let mode = meta.mode() & if kept { 0o7777 } else { 0o7707 };
    fs::set_permissions(path, fs::Permissions::from_mode(mode))
}

pub fn make_symlink(target: &Path, link_path: &Path, replace: bool) -> Result<Response, RpcError> {
    make_link(link_path, replace, |name| symlink(target, name))
}

pub fn make_hard_link(target: &Path, link_path: &Path, replace: bool) -> Result<Response, RpcError> {
    make_link(link_path, replace, |name| fs::hard_link(target, name))
}

/// Make `link_path` with MAKE. With REPLACE what is there gives way, but for a
/// directory, and stays when MAKE fails.
fn make_link(link_path: &Path, replace: bool, make: impl Fn(&Path) -> std::io::Result<()>) -> Result<Response, RpcError> {
    let replaced = replace && link_path.symlink_metadata().is_ok_and(|meta| !meta.is_dir());
    let made = if replaced { replace_link(link_path, make) } else { make(link_path) };
    made.map(|()| Response::Ok).map_err(|e| RpcError::from_io(&e))
}

fn replace_link(link_path: &Path, make: impl Fn(&Path) -> std::io::Result<()>) -> std::io::Result<()> {
    let tmp = temp_beside(link_path);
    make(&tmp)?;
    let renamed = fs::rename(&tmp, link_path);
    // Still there after a failure, and when both were one file already:
    // rename(2) then does nothing.
    let _ = fs::remove_file(&tmp);
    renamed
}

pub fn set_modes(path: &Path, mode: u32) -> Result<Response, RpcError> {
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).map_err(|e| RpcError::from_io(&e))?;
    Ok(Response::Ok)
}

pub fn set_times(
    path: &Path,
    atime_sec: i64,
    atime_nsec: u32,
    mtime_sec: i64,
    mtime_nsec: u32,
) -> Result<Response, RpcError> {
    let times = rustix::fs::Timestamps {
        last_access: rustix::fs::Timespec { tv_sec: atime_sec, tv_nsec: i64::from(atime_nsec) },
        last_modification: rustix::fs::Timespec { tv_sec: mtime_sec, tv_nsec: i64::from(mtime_nsec) },
    };
    rustix::fs::utimensat(rustix::fs::CWD, path, &times, rustix::fs::AtFlags::empty())
        .map_err(|e| RpcError::from_io(&std::io::Error::from(e)))?;
    Ok(Response::Ok)
}

pub fn statvfs(path: &Path) -> Result<Response, RpcError> {
    let st = rustix::fs::statvfs(path).map_err(|e| RpcError::from_io(&std::io::Error::from(e)))?;
    let frsize = st.f_frsize;
    Ok(Response::FsInfo(FsInfo {
        total: st.f_blocks.saturating_mul(frsize),
        free: st.f_bfree.saturating_mul(frsize),
        avail: st.f_bavail.saturating_mul(frsize),
    }))
}

pub fn resolve_exec_path(extra: &[String]) -> Vec<String> {
    let mut dirs: Vec<String> = std::env::var_os("PATH")
        .map(|v| std::env::split_paths(&v).map(|p| p.to_string_lossy().into_owned()).collect())
        .unwrap_or_default();
    for item in extra {
        if !dirs.iter().any(|d| d == item) && Path::new(item).is_dir() {
            dirs.push(item.clone());
        }
    }
    dirs
}

/// An error once the caller of a walk gave up on it.
fn go_on(cancelled: &AtomicBool) -> Result<(), RpcError> {
    if cancelled.load(Ordering::Relaxed) {
        return Err(RpcError::new(ErrorCode::Cancelled, "Remote search cancelled"));
    }
    Ok(())
}

pub fn grep_dir(
    root: &Path,
    pattern: &str,
    case_insensitive: bool,
    max_matches: u32,
    cancelled: &AtomicBool,
) -> Result<Response, RpcError> {
    let needle = if case_insensitive { pattern.to_lowercase() } else { pattern.to_owned() };
    let limit = max_matches.max(1) as usize;
    let mut matches = Vec::new();
    let mut queue = VecDeque::new();
    queue.push_back(root.to_path_buf());
    while let Some(dir) = queue.pop_front() {
        let Ok(rd) = fs::read_dir(&dir) else { continue };
        for entry in rd.flatten() {
            go_on(cancelled)?;
            let name = entry.file_name().to_string_lossy().into_owned();
            if name == ".git" || name == "target" || name == "node_modules" {
                continue;
            }
            let p = entry.path();
            let Ok(ft) = entry.file_type() else { continue };
            if ft.is_dir() {
                queue.push_back(p);
            } else if ft.is_file() {
                grep_file(root, &p, &needle, case_insensitive, limit, &mut matches);
                if matches.len() >= limit {
                    return Ok(Response::GrepMatches(matches));
                }
            }
        }
    }
    Ok(Response::GrepMatches(matches))
}

/// A file holding more than this is not searched.
const SEARCHED_BYTES: u64 = 4 * 1024 * 1024;
/// A NUL this early in a file tells that it is binary.
const BINARY_PROBE: u64 = 512;

/// What the file PATH holds, if a search is to look at it.
fn open_text(path: &Path) -> Option<String> {
    let file = File::open(path).ok()?;
    let size = file.metadata().ok()?.len();
    if size > SEARCHED_BYTES { None } else { read_text(file, size) }
}

/// The text FILE holds, about SIZE bytes of it. Of a binary file no more is
/// read than tells it, and of one that grew no more than tells that.
fn read_text(mut file: impl Read, size: u64) -> Option<String> {
    let mut bytes = Vec::new();
    file.by_ref().take(BINARY_PROBE).read_to_end(&mut bytes).ok()?;
    if bytes.contains(&0) {
        return None;
    }
    let read = bytes.len() as u64;
    if read < BINARY_PROBE {
        return String::from_utf8(bytes).ok(); // It ended. What it gains now went unprobed.
    }
    bytes.reserve_exact(usize::try_from(size.saturating_sub(read)).ok()?);
    file.take(SEARCHED_BYTES + 1 - read).read_to_end(&mut bytes).ok()?;
    if bytes.len() as u64 > SEARCHED_BYTES { None } else { String::from_utf8(bytes).ok() }
}

fn grep_file(
    root: &Path,
    path: &Path,
    needle: &str,
    case_insensitive: bool,
    limit: usize,
    out: &mut Vec<GrepMatch>,
) {
    let Some(text) = open_text(path) else { return };
    let rel = path.strip_prefix(root).unwrap_or(path).to_string_lossy().into_owned();
    for (idx, line) in text.lines().enumerate() {
        let pos = if case_insensitive {
            line.to_lowercase().find(needle)
        } else {
            line.find(needle)
        };
        if let Some(col) = pos {
            out.push(GrepMatch {
                path: rel.clone(),
                line: u32::try_from(idx + 1).unwrap_or(u32::MAX),
                column: u32::try_from(col + 1).unwrap_or(u32::MAX),
                text: line.chars().take(240).collect(),
            });
            if out.len() >= limit {
                return;
            }
        }
    }
}

pub fn system_processes(ids: &IdNames) -> Vec<SysProcInfo> {
    let Ok(rd) = fs::read_dir("/proc") else { return Vec::new() };
    let mut procs = Vec::new();
    for entry in rd.flatten() {
        let name = entry.file_name();
        let Some(pid) = name.to_str().and_then(|s| s.parse::<u32>().ok()) else { continue };
        let base = entry.path();
        if let Some(info) = read_proc_info(pid, &base, ids) {
            procs.push(info);
        }
    }
    procs.sort_by_key(|p| p.pid);
    procs
}

fn read_proc_info(pid: u32, base: &Path, ids: &IdNames) -> Option<SysProcInfo> {
    let status = fs::read_to_string(base.join("status")).ok()?;
    let mut comm = String::new();
    let mut state = String::new();
    let mut ppid = 0u32;
    let mut uid = 0u32;
    for line in status.lines() {
        if let Some(v) = line.strip_prefix("Name:\t") {
            v.trim().clone_into(&mut comm);
        } else if let Some(v) = line.strip_prefix("State:\t") {
            v.split_whitespace().next().unwrap_or("").clone_into(&mut state);
        } else if let Some(v) = line.strip_prefix("PPid:\t") {
            ppid = v.trim().parse().unwrap_or(0);
        } else if let Some(v) = line.strip_prefix("Uid:\t") {
            uid = v.split_whitespace().next().and_then(|s| s.parse().ok()).unwrap_or(0);
        }
    }
    let cmd_bytes = fs::read(base.join("cmdline")).unwrap_or_default();
    let args = if cmd_bytes.is_empty() {
        comm.clone()
    } else {
        cmd_bytes
            .split(|&b| b == 0)
            .filter(|s| !s.is_empty())
            .map(|s| String::from_utf8_lossy(s).into_owned())
            .collect::<Vec<_>>()
            .join(" ")
    };
    let user = ids.user(uid).map_or_else(|| uid.to_string(), str::to_owned);
    Some(SysProcInfo { pid, ppid, uid, user, comm, args, state })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn save(path: &Path, data: &[u8]) {
        write_file(path, data, None, false, true, None).expect("atomic write");
    }

    #[test]
    fn atomic_write_keeps_symlink() {
        let dir = tempfile::tempdir().unwrap();
        let real = dir.path().join("real");
        let link = dir.path().join("link");
        fs::write(&real, b"old").unwrap();
        symlink(&real, &link).unwrap();
        let response = write_file(&link, b"new", None, false, true, None).unwrap();
        let Response::WriteOk { attr: Some(attr), .. } = response else { panic!("missing attributes") };
        assert_eq!(attr.inode, fs::metadata(&real).unwrap().ino());
        assert!(fs::symlink_metadata(&link).unwrap().file_type().is_symlink());
        assert_eq!(fs::read(&real).unwrap(), b"new");
    }

    #[test]
    fn atomic_write_does_not_replace_a_dangling_link() {
        let dir = tempfile::tempdir().unwrap();
        let link = dir.path().join("link");
        symlink("missing", &link).unwrap();
        assert!(write_file(&link, b"new", None, false, true, None).is_err());
        assert_eq!(fs::read_link(link).unwrap(), Path::new("missing"));
    }

    #[test]
    fn atomic_write_keeps_mode_under_umask() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("f");
        fs::write(&file, b"old").unwrap();
        fs::set_permissions(&file, fs::Permissions::from_mode(0o664)).unwrap();
        let old = rustix::process::umask(rustix::fs::Mode::from_raw_mode(0o022));
        save(&file, b"new");
        rustix::process::umask(old);
        assert_eq!(fs::metadata(&file).unwrap().mode() & 0o7777, 0o664);
        assert_eq!(fs::read(&file).unwrap(), b"new");
    }

    /// Another group would lose the file, or a wrong one gain it. Any account
    /// with a second group shows it.
    #[test]
    fn atomic_write_keeps_the_group() {
        let own = rustix::process::getegid().as_raw();
        let groups = rustix::process::getgroups().unwrap();
        let Some(group) = groups.iter().map(|g| g.as_raw()).find(|&g| g != own) else { return };
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("f");
        fs::write(&file, b"old").unwrap();
        std::os::unix::fs::chown(&file, None, Some(group)).unwrap();
        fs::set_permissions(&file, fs::Permissions::from_mode(0o660)).unwrap();
        save(&file, b"new");
        let meta = fs::metadata(&file).unwrap();
        assert_eq!((meta.gid(), meta.mode() & 0o7777), (group, 0o660));
        assert_eq!(fs::read(&file).unwrap(), b"new");
        // So does its backup.
        let backup = dir.path().join("f~");
        copy_file(&file, &backup, false, true).unwrap();
        let meta = fs::metadata(&backup).unwrap();
        assert_eq!((meta.gid(), meta.mode() & 0o7777), (group, 0o660));
    }

    /// One may write to a file, as `/etc` has some, but not beside it.
    #[test]
    fn a_file_in_a_read_only_directory_is_written_in_place() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("f");
        fs::write(&file, b"old").unwrap();
        fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o555)).unwrap();
        let written = write_file(&file, b"new", None, false, true, None);
        let refused = write_file(&dir.path().join("new"), b"new", None, false, true, None);
        fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o755)).unwrap();
        assert!(written.is_ok(), "{written:?}");
        assert_eq!(fs::read(&file).unwrap(), b"new");
        assert!(refused.is_err() || rustix::process::geteuid().is_root());
    }

    #[test]
    fn atomic_write_keeps_hard_link() {
        let dir = tempfile::tempdir().unwrap();
        let a = dir.path().join("a");
        let b = dir.path().join("b");
        fs::write(&a, b"old").unwrap();
        fs::hard_link(&a, &b).unwrap();
        save(&a, b"new");
        assert_eq!(fs::read(&b).unwrap(), b"new");
        assert_eq!(fs::metadata(&a).unwrap().nlink(), 2);
    }

    /// Replacing a name never costs the file it had: a link that fails, or
    /// that is to the file itself, leaves it, and nothing else, behind.
    #[test]
    fn a_link_replaces_a_name_or_leaves_it_as_it_was() {
        let dir = tempfile::tempdir().unwrap();
        let at = |name: &str| dir.path().join(name);
        for name in ["new", "old", "same"] {
            fs::write(at(name), name).unwrap();
        }
        fs::create_dir(at("dir")).unwrap();
        for refused in [make_hard_link(&at("new"), &at("dir"), true), make_symlink(Path::new("new"), &at("dir"), true)] {
            assert_eq!(refused.unwrap_err().code, ErrorCode::AlreadyExists);
        }

        assert_eq!(make_hard_link(&at("missing"), &at("old"), true).unwrap_err().code, ErrorCode::NotFound);
        assert_eq!(fs::read(at("old")).unwrap(), b"old");
        // Longer than any system's path. macOS makes a link to nothing.
        assert!(make_symlink(Path::new(&"x".repeat(8192)), &at("old"), true).is_err());
        assert_eq!(fs::read(at("old")).unwrap(), b"old");
        assert!(make_hard_link(&at("same"), &at("same"), true).is_ok());
        assert_eq!(fs::read(at("same")).unwrap(), b"same");
        // The second time both are one file already.
        for _ in 0..2 {
            assert!(make_hard_link(&at("new"), &at("old"), true).is_ok());
            assert_eq!(fs::read(at("old")).unwrap(), b"new");
        }
        assert!(make_symlink(Path::new("new"), &at("old"), true).is_ok());
        assert_eq!(fs::read_link(at("old")).unwrap(), Path::new("new"));

        let mut names: Vec<_> = fs::read_dir(dir.path()).unwrap().map(|e| e.unwrap().file_name()).collect();
        names.sort();
        assert_eq!(names, ["dir", "new", "old", "same"]);
    }

    /// Gives one byte at a time, and counts them.
    struct Dribble<'a>(&'a [u8], &'a std::cell::Cell<usize>);

    impl Read for Dribble<'_> {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            let read = self.0.read(&mut buf[..1])?;
            self.1.set(self.1.get() + read);
            Ok(read)
        }
    }

    /// Whatever size it had when it was opened, and however little each read
    /// gives, a file is searched whole or not at all.
    #[test]
    fn a_file_is_read_as_far_as_it_is_searched() {
        let most = usize::try_from(SEARCHED_BYTES).unwrap();
        let text = vec![b'x'; most + 9];
        let binary_at = |at: usize| {
            let mut bytes = text[..2000].to_vec();
            bytes[at] = 0;
            bytes
        };
        for (held, size, found, cost) in [
            (&text[..0], 0, true, 0),
            (&text[..700], 9000, true, 700),
            (&text[..9000], 700, true, 9000),
            (&text[..most], 700, true, most),
            (&text[..], 700, false, most + 1),
            (&binary_at(0)[..], 2000, false, 512),
            (&binary_at(511)[..], 2000, false, 512),
            (&binary_at(512)[..], 2000, true, 2000),
        ] {
            let read = std::cell::Cell::new(0);
            let got = read_text(Dribble(held, &read), size);
            assert_eq!(got.is_some(), found, "{} bytes", held.len());
            assert!(got.is_none_or(|got| got.as_bytes() == held));
            assert_eq!(read.get(), cost, "{} bytes", held.len());
        }
    }

    /// Gives one piece at a time, whatever room there is.
    struct Pieces<'a>(&'a mut Vec<&'a [u8]>);

    impl Read for Pieces<'_> {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            let piece = self.0.remove(0);
            buf[..piece.len()].copy_from_slice(piece);
            Ok(piece.len())
        }
    }

    #[test]
    fn a_file_that_grows_after_its_end_was_met_is_read_no_further() {
        let mut left = vec![&b"text"[..], b"", b"\0needle", b""];
        assert_eq!(read_text(Pieces(&mut left), 4).as_deref(), Some("text"));
    }

    #[test]
    fn a_cancelled_walk_stops() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("f"), "needle").unwrap();
        let walk = |cancelled| {
            let flag = AtomicBool::new(cancelled);
            grep_dir(dir.path(), "needle", false, 9, &flag).is_ok()
        };
        assert!(walk(false));
        assert!(!walk(true));
    }
}
