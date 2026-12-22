//! Every session's files read off the main thread: at first all of them,
//! later only those whose stamps differ from what the index holds.
use super::super::{Host, SessionRow, Stamp, Stop, dir_names, open_root, read_session, stopped};
use super::feed::{Feed, Watched};
use rustix::fd::OwnedFd;
use std::collections::HashMap;
use std::io;
use std::path::Path;

/// A session's files, its manifest first. The mark of an end it owes its
/// parent is the last of its stamps.
pub(super) const FILES: [&str; 6] =
    ["/manifest.json", "/status.json", "/host.json", "/journal.jsonl", "/stopped", "/cancelled"];

/// Each file's modification time, inode and size, taken before it is read.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Stamps([Option<(Stamp, u64, u64)>; 7]);

impl Stamps {
    /// ID's stamps, and whether watches see every write to its files.
    pub(super) fn of(fd: &OwnedFd, id: &str) -> (Self, bool) {
        let (mut stamps, mut watchable) = (Self::default(), true);
        let mark = format!("marks/{id}.owed");
        let paths = FILES.iter().map(|file| format!("{id}{file}")).chain([mark]);
        for (slot, path) in stamps.0.iter_mut().zip(paths) {
            if let Some((meta, plain)) = super::super::super::stat::watchable(fd, path.as_str()) {
                *slot = Some((meta.mtime, meta.ino, meta.size));
                watchable &= plain;
            }
        }
        (stamps, watchable)
    }

    /// When its manifest was written, once it is.
    pub(super) fn manifest(&self) -> Option<Stamp> { self.0[0].map(|(time, _, _)| time) }

    /// When any of its files was last written.
    pub(super) fn newest(&self) -> Stamp { self.0.iter().flatten().map(|(time, _, _)| *time).max().unwrap_or_default() }
}

/// One session as read, its stamps older than its row.
pub(crate) struct Read {
    pub stamps: Stamps,
    /// None until a manifest names it.
    pub row: Option<SessionRow>,
    pub host: Option<Host>,
    /// Whether its host's status dates it, not its journal's growth.
    pub status: bool,
    /// Whether a watch on its directory sees every write to its files.
    pub watched: bool,
}

/// What an index holds of a session: its stamps and `Read::status`.
pub(super) type Known = HashMap<String, (Stamps, bool)>;

/// Read ID, watched by FEED first, unless its stamps are still KNOWN.
/// None: its directory is gone.
///
/// # Errors
/// FEED could not watch it.
fn read(root: &Path, fd: &OwnedFd, id: &str, feed: Option<&Feed>, known: Option<&(Stamps, bool)>) -> io::Result<Option<(Watched, Option<Read>)>> {
    let watch = match feed {
        Some(feed) => {
            let watch = feed.place(id, true)?;
            if matches!(watch, Watched::None) { return Ok(None); }
            watch
        }
        None if super::super::statx_exists(fd, &format!("{id}/.")) => Watched::None,
        None => return Ok(None),
    };
    let (stamps, watched) = Stamps::of(fd, id);
    let (mut rel, mut buf) = (String::with_capacity(64), Vec::with_capacity(4096));
    let same = known.filter(|(known, _)| *known == stamps);
    let read = same.is_none().then(|| {
        let session = read_session(root, fd, id, &mut rel, &mut buf);
        let (status, host) = session.as_ref().map_or((false, None), |session| (session.status, session.host));
        Read { stamps, row: session.map(|session| session.row), host, status, watched }
    });
    // Its journal's growth tells nothing then, and a busy one's is a flood.
    if let Some(feed) = feed && read.as_ref().map_or(same.is_some_and(|(_, status)| *status), |read| read.status) {
        feed.place(id, false)?;
    }
    Ok(Some((watch, read)))
}

/// A look at every session: those present, and each one read anew.
pub(crate) struct Scan {
    /// None where the store cannot be watched: it is looked at again.
    pub feed: Option<Feed>,
    pub names: Vec<String>,
    pub read: Vec<(String, Read)>,
}

type Found = (String, Option<(Watched, Option<Read>)>);

/// Look at every session under ROOT, and read those not as KNOWN.
///
/// # Errors
/// The root could not be listed whole, or `Interrupted` once STOP holds:
/// no part of a scan is ever answered from.
pub(super) fn scan(root: &Path, known: &Known, stop: Stop<'_>) -> io::Result<Scan> {
    let watched = Feed::open(root).and_then(|feed| scan_with(root, Some(feed), known, stop));
    match watched {
        Err(err) if err.kind() != io::ErrorKind::Interrupted => scan_with(root, None, known, stop),
        other => other,
    }
}

fn scan_with(root: &Path, mut feed: Option<Feed>, known: &Known, stop: Stop<'_>) -> io::Result<Scan> {
    let Some(fd) = open_root(root)? else { return Ok(Scan { feed: None, names: Vec::new(), read: Vec::new() }) };
    let names = dir_names(root)?;
    let look = |chunk: &[String]| -> io::Result<Vec<Found>> {
        chunk.iter().map(|id| {
            #[cfg(test)]
            super::held(root, stop);
            if stop() { return Err(stopped()); }
            Ok((id.clone(), read(root, &fd, id, feed.as_ref(), known.get(id))?))
        }).collect()
    };
    let mut found = Vec::with_capacity(names.len());
    for chunk in super::super::super::par_map_chunks(&names, 256, look) { found.extend(chunk?); }
    if found.len() != names.len() { return Err(io::Error::other("a part of the scan failed")); }
    let mut scan = Scan { feed: None, names: Vec::with_capacity(found.len()), read: Vec::new() };
    for (id, found) in found {
        let Some((watch, read)) = found else { continue };
        let alone = feed.as_mut().is_none_or(|feed| feed.keep(&id, &watch));
        if let Some(mut read) = read {
            read.watched &= alone;
            scan.read.push((id.clone(), read));
        }
        scan.names.push(id);
    }
    scan.feed = feed;
    Ok(scan)
}

/// Read ID now, on the asking thread. None: it is gone.
///
/// # Errors
/// FEED could not watch it.
pub(super) fn read_now(root: &Path, fd: &OwnedFd, id: &str, feed: Option<&mut Feed>) -> io::Result<Option<Read>> {
    let Some((watch, read)) = read(root, fd, id, feed.as_deref(), None)? else { return Ok(None) };
    let alone = feed.is_none_or(|feed| feed.keep(id, &watch));
    Ok(read.map(|mut read| { read.watched &= alone; read }))
}
