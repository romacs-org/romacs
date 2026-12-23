//! The names each directory holds, kept while the directory stays as it
//! was. A search of `load-path` looks for a library in some eighty
//! directories and nearly all lack it: the kernel knows nothing of a name it
//! was never asked for, so each of those probes searches the directory's
//! tree, and may wait for the disk. A stat of a directory in use is answered
//! from memory.
//!
//! Only absence is answered from here. A name listed is still probed.
use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::ffi::OsStr;
use std::fs::{File, Metadata, OpenOptions};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::rc::Rc;

use super::super::blocking::host_call;
use super::super::record::building;
use super::listing::READ_AHEAD;

/// The most directories kept.
const DIRECTORIES: usize = 512;

/// The most entries read of one directory. No quit reaches the read, so it
/// is short: a first search of eighty directories as full as this reads for
/// some 20 ms. (Romacs's largest holds eighty entries.)
const ENTRIES: usize = 1024;

/// How long a directory must have stood unchanged for its stat to vouch for
/// its names, in seconds: change times come from a coarse clock, and two
/// changes in one tick look like one.
const SETTLED: i64 = 2;

/// What a stat of a directory says of its state. Making, removing or
/// renaming an entry moves its change time, which no program can set back.
#[derive(Clone, Copy, PartialEq, Eq)]
struct State {
    file: (u64, u64),
    modified: (i64, i64),
    changed: (i64, i64),
}

impl State {
    fn of(meta: &Metadata) -> Self {
        Self {
            file: (meta.dev(), meta.ino()),
            modified: (meta.mtime(), meta.mtime_nsec()),
            changed: (meta.ctime(), meta.ctime_nsec()),
        }
    }

    fn settled(&self, now: i64) -> bool {
        self.modified.0.max(self.changed.0).saturating_add(SETTLED) < now
    }
}

/// The names of one directory, in lower case.
type Names = Rc<HashSet<String>>;

thread_local! {
    /// Each directory searched, as it was when read, and its names: None
    /// when they cannot answer for it (`read`).
    // CELL(Plain)
    static KEPT: RefCell<HashMap<PathBuf, (State, Option<Names>)>> = RefCell::default();
}

/// What is known of the files a directory lacks (`dir_names`).
pub struct DirNames(Option<Names>);

impl DirNames {
    /// Whether NAME, relative to the directory, may be there: false only
    /// when it is not.
    // HOST(pure): a lookup in names already read
    #[must_use]
    pub fn may_hold(&self, name: impl AsRef<OsStr>) -> bool {
        let Some(names) = &self.0 else { return true };
        let name = name.as_ref();
        !plain_name(name) || name.to_str().is_none_or(|name| names.contains(&name.to_ascii_lowercase()))
    }
}

/// Whether NAME is one every file system lists as it is asked for, but for
/// its case. (An alias, `A~1` or `a.`, opens a file listed under another
/// name.)
// HOST(pure): reads a name, no host access
#[must_use]
pub fn plain_name(name: &OsStr) -> bool {
    let name = name.as_bytes();
    name.iter().all(|b| b.is_ascii_alphanumeric() || b"._+-".contains(b)) && !name.is_empty() && !name.ends_with(b".")
}

/// The names in DIR, for a search there of NAME and its suffixes: one stat
/// while DIR stays as it was. They rule nothing out where only a probe can
/// tell: a NAME not plain, a file system or a directory that `read` declines,
/// and where a build or compile records each file looked for. (A compile
/// records what a library's name resolved to and no probe of it
/// (`unrecorded`): that search asks here.)
// HOST(pure): a stat, a listing or a path query
#[must_use]
pub fn dir_names(dir: &Path, name: impl AsRef<OsStr>) -> DirNames {
    if !cfg!(target_os = "linux") || building() || dir.as_os_str().is_empty() || !plain_name(name.as_ref()) { return DirNames(None); }
    let state = match host_call("stat", "pure", || std::fs::metadata(dir)) {
        Ok(meta) => State::of(&meta),
        Err(e) if e.kind() == io::ErrorKind::NotFound => return DirNames(Some(Names::default())),
        Err(_) => return DirNames(None),
    };
    let kept = KEPT.with_borrow(|kept| kept.get(dir).filter(|(then, _)| *then == state).map(|(_, names)| names.clone()));
    if let Some(names) = kept { return DirNames(names); }
    if !state.settled(now()) { return DirNames(None); }
    // No borrow of KEPT is held across the reads.
    let Ok((then, names)) = read(dir) else { return DirNames(None) };
    if then != state { return DirNames(None); }
    KEPT.with_borrow_mut(|kept| {
        if kept.len() >= DIRECTORIES { kept.clear(); }
        kept.insert(dir.to_owned(), (state, names.clone()));
    });
    DirNames(names)
}

/// DIR's state and names, both of the one directory opened. The names are
/// None when they cannot answer for it (`lists_all_it_opens`), it holds too
/// many, or one of them is not ASCII and may open as another.
///
/// # Errors
/// Propagates errors opening or reading DIR, and fails when DIR changed
/// meanwhile.
fn read(dir: &Path) -> io::Result<(State, Option<Names>)> {
    let file = host_call("opendir", "pure", || OpenOptions::new().read(true).custom_flags(libc::O_DIRECTORY).open(dir))?;
    let state = || host_call("fstat", "pure", || file.metadata()).map(|meta| State::of(&meta));
    let before = state()?;
    let names = if lists_all_it_opens(&file) { entries(&file)? } else { None };
    if state()? != before { return Err(io::Error::other("directory changed as it was read")); }
    Ok((before, names))
}

/// The names in the directory FILE, read by the batch, `ENTRIES` at most.
fn entries(file: &File) -> io::Result<Option<Names>> {
    let mut entries = rustix::fs::Dir::new(file.try_clone()?)?;
    let mut names = HashSet::new();
    for _ in 0..ENTRIES / READ_AHEAD {
        let batch: Vec<_> = host_call("readdir", "pure", || entries.by_ref().take(READ_AHEAD).collect::<Result<_, _>>())?;
        for entry in &batch {
            let Some(name) = entry.file_name().to_str().ok().filter(|name| name.is_ascii()) else { return Ok(None) };
            names.insert(name.to_ascii_lowercase());
        }
        if batch.len() < READ_AHEAD { return Ok(Some(Rc::new(names))); }
    }
    Ok(None)
}

/// Whether the directory FILE is known to open only what it lists, and to
/// move its change time with its entries: one of a local file system, not a
/// network's, an overlay's or a program's. An encrypted one lists other
/// names once its key is added, with no change to it.
#[cfg(target_os = "linux")]
fn lists_all_it_opens(file: &File) -> bool {
    use rustix::fs::{AtFlags, StatxAttributes, StatxFlags, statx};
    const BTRFS: u32 = 0x9123_683e;
    const EXT: u32 = 0xef53;
    const XFS: u32 = 0x5846_5342;
    const TMPFS: u32 = 0x0102_1994;
    let Ok(fs) = host_call("fs-type", "pure", || rustix::fs::fstatfs(file)) else { return false };
    match crate::repr::low_word(fs.f_type.cast_unsigned()) {
        BTRFS | XFS | TMPFS => true,
        EXT => host_call("fstat", "pure", || statx(file, c"", AtFlags::EMPTY_PATH, StatxFlags::BASIC_STATS)).is_ok_and(|stat| {
            stat.stx_attributes_mask.contains(StatxAttributes::ENCRYPTED) && !stat.stx_attributes.contains(StatxAttributes::ENCRYPTED)
        }),
        _ => false,
    }
}

#[cfg(not(target_os = "linux"))]
fn lists_all_it_opens(_: &File) -> bool { false }

/// The clock, in seconds since the epoch.
fn now() -> i64 {
    let now = super::super::clock().duration_since(std::time::UNIX_EPOCH).map_or(0, |since| since.as_secs().cast_signed());
    #[cfg(test)]
    let now = now + tests::AHEAD.get();
    now
}

#[cfg(test)]
#[path = "names_tests.rs"]
pub(crate) mod tests;

#[cfg(all(test, target_os = "linux"))]
#[path = "names_linux_tests.rs"]
mod linux_tests;
