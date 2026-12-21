//! In-place updates for directory watches too large for per-file descriptors.
//! The worker samples immutable inputs without holding the registration lock.
use super::snapshot::Listing;
use super::table::{IN_ATTRIB, IN_MODIFY};
use crate::host;
use crate::prim::InotifyRecord as Record;
use std::collections::HashMap;
use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

struct Stamp {
    inode: u64,
    modified: std::time::SystemTime,
    length: u64,
    attributes: (u32, u32, u32, u64),
    changed: (i64, i64),
}

pub(super) struct Sample {
    since: std::time::SystemTime,
    entries: HashMap<Vec<u8>, Stamp>,
}

impl Sample {
    pub(super) fn new() -> Self {
        Self { since: host::clock(), entries: HashMap::new() }
    }

    fn difference(&self, name: &[u8], new: &Stamp) -> u32 {
        let Some(old) = self.entries.get(name).filter(|old| old.inode == new.inode) else {
            // The first scan runs after registration. Catch writes in that gap.
            if new.modified >= self.since {
                return IN_MODIFY;
            }
            let since = self.since.duration_since(std::time::SystemTime::UNIX_EPOCH).unwrap_or_default();
            let seconds = i64::try_from(since.as_secs()).unwrap_or(i64::MAX);
            return if new.changed >= (seconds, since.subsec_nanos().into()) { IN_ATTRIB } else { 0 };
        };
        let mut mask = 0;
        if old.modified != new.modified || old.length != new.length {
            mask |= IN_MODIFY;
        }
        if old.attributes != new.attributes || (mask == 0 && old.changed != new.changed) {
            mask |= IN_ATTRIB;
        }
        mask
    }

    pub(super) fn scan(&self, wd: i32, path: &Path, listing: &Listing, stop: &AtomicBool) -> (Self, Vec<Record>) {
        let mut next = Self::new();
        let mut records = Vec::new();
        for (name, &(device, inode)) in listing {
            if stop.load(Ordering::Acquire) {
                break;
            }
            let Ok(meta) = host::symlink_metadata(path.join(OsStr::from_bytes(name))) else { continue };
            // HOST(Path::is_file, pure): inspect the metadata already returned by the host
            if !meta.is_file() || (meta.dev(), meta.ino()) != (device, inode) {
                continue;
            }
            let Ok(modified) = meta.modified() else { continue };
            let stamp = Stamp {
                inode,
                modified,
                length: meta.len(),
                attributes: (meta.mode(), meta.uid(), meta.gid(), meta.nlink()),
                changed: (meta.ctime(), meta.ctime_nsec()),
            };
            let mask = self.difference(name, &stamp);
            if mask != 0 {
                records.push(Record { wd, mask, cookie: 0, name: name.clone() });
            }
            next.entries.insert(name.clone(), stamp);
        }
        (next, records)
    }
}
