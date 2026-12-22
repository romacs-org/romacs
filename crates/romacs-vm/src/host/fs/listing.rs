//! Directory listings (`ReadDir`), whose entries answer their queries here.
use serde_json::{Value as Json, json};
use std::collections::VecDeque;
use std::ffi::OsString;
use std::fs::FileType;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

use super::super::blocking::{blocking, evaluator_here, host_call};
use crate::quit::NativeStop;
use super::super::record::{building, encoded, errno, keyed_path, path_json, probed, record};
use super::entry_type_json;

/// The entries of PATH, as the host yields them. In build mode the listing
/// records the names in enumeration order and how it ended (§6.3 `DirList`).
///
/// # Errors
/// Returns the directory open error. Later enumeration errors appear as items
/// of the iterator.
// HOST(pure): a stat, a listing or a path query
pub fn read_dir(path: impl AsRef<Path>) -> io::Result<ReadDir> {
    let result = host_call("opendir", "pure", || std::fs::read_dir(&path));
    if !building() {
        return result.map(|entries| ReadDir::new(entries, None));
    }
    let path = path.as_ref();
    match result {
        Ok(entries) if keyed_path(path, "listing") => Ok(ReadDir::new(entries, Some(Listing { path: path_json(path), names: Vec::new(), end: None }))),
        Ok(entries) => Ok(ReadDir::new(entries, None)),
        Err(e) => {
            if keyed_path(path, "listing") {
                record("dir-list", json!({"path": path_json(path), "open": errno(&e)}));
            }
            Err(e)
        }
    }
}

/// A directory listing whose entries answer their queries here.
pub struct ReadDir {
    entries: std::fs::ReadDir,
    /// Entries read and not yet yielded: a batch, which the disk is waited
    /// for, and timed, once.
    ahead: VecDeque<io::Result<DirEntry>>,
    /// How many more entries the caller is sure to take (`at_least`).  No
    /// batch goes past them, as any entry may be the one the disk stalls on.
    sure: usize,
    /// Whether a quit waits for the caller's next poll.  A batch ends when
    /// one does, so a C-g waits for no entry past that poll.
    stop: NativeStop,
    typed: bool,
    listing: Option<Listing>,
}

/// The most entries one timed read takes from a listing.
pub(super) const READ_AHEAD: usize = 64;

impl ReadDir {
    fn new(entries: std::fs::ReadDir, listing: Option<Listing>) -> Self {
        Self { entries, ahead: VecDeque::new(), sure: 0, stop: NativeStop::never(), typed: false, listing }
    }

    /// The same listing for a caller that takes its next COUNT entries, or
    /// all there are, whatever they hold: those are read by the batch.  Any
    /// other is read one entry at a time, as the caller may stop at each.
    /// STOP is the probe of a caller that polls for quit as it goes.
    // HOST(pure): a stat, a listing or a path query
    #[must_use]
    pub(crate) fn at_least(mut self, count: usize, stop: NativeStop) -> Self {
        self.sure = count;
        self.stop = stop;
        self
    }

    /// The same listing for a caller that asks every entry's type: each is
    /// read with its entry, where the listing gives it at no cost.
    // HOST(pure): a stat, a listing or a path query
    #[must_use]
    pub fn typed(mut self) -> Self {
        self.typed = true;
        self
    }

    fn read(&mut self) -> Option<io::Result<DirEntry>> {
        let (typed, recorded) = (self.typed, self.listing.is_some());
        self.entries.next().map(|entry| entry.map(|entry| {
            #[cfg(test)]
            tests::note_read();
            let kind = if typed { entry.file_type().ok() } else { None };
            DirEntry { entry, kind, recorded }
        }))
    }

    /// Read on, to a failure, the end, a quit or a whole batch: one entry,
    /// unless the caller is sure to take more.
    fn read_ahead(&mut self) {
        let batch = self.sure.clamp(1, READ_AHEAD);
        blocking("readdir", "pure", || while self.ahead.len() < batch {
            let Some(entry) = self.read() else { break };
            let failed = entry.is_err();
            self.ahead.push_back(entry);
            if failed || self.stop.due() { break; }
        });
        self.sure = self.sure.saturating_sub(self.ahead.len());
    }
}

/// A listing as far as it was read: `end` is None while it may continue.
struct Listing {
    path: Json,
    names: Vec<Json>,
    end: Option<Json>,
}

impl Iterator for ReadDir {
    type Item = io::Result<DirEntry>;
    // HOST(pure): a stat, a listing or a path query
    fn next(&mut self) -> Option<Self::Item> {
        let next = crate::host_calls::counted("readdir", || {
            if self.ahead.is_empty() {
                // An untimed thread has no use for a batch.
                if !evaluator_here() { return self.read(); }
                self.read_ahead();
            }
            self.ahead.pop_front()
        });
        if let Some(listing) = self.listing.as_mut().filter(|l| l.end.is_none()) {
            match &next {
                Some(Ok(entry)) => listing.names.push(encoded(entry.file_name().as_bytes())),
                Some(Err(e)) => listing.end = Some(errno(e)),
                None => listing.end = Some(json!("end")),
            }
        }
        next
    }
}

impl Drop for ReadDir {
    // HOST(escape): ends a directory stream, which std's own drop closes: no inverse (the closing rule)
    fn drop(&mut self) {
        if let Some(listing) = self.listing.take() {
            let terminal = listing.end.unwrap_or_else(|| json!("stopped"));
            record("dir-list", json!({"path": listing.path, "open": "ok", "names": listing.names, "terminal": terminal}));
        }
    }
}

/// An entry of a listing; it records its type query when its listing does.
pub struct DirEntry {
    entry: std::fs::DirEntry,
    /// Its type, read with it (`ReadDir::typed`).
    kind: Option<FileType>,
    recorded: bool,
}

impl DirEntry {
    // HOST(pure): vnode identity from the listing, without another stat
    #[cfg(target_os = "macos")]
    pub(crate) fn inode(&self) -> u64 {
        use std::os::unix::fs::DirEntryExt;
        self.entry.ino()
    }

    // HOST(pure): a stat, a listing or a path query
    #[must_use]
    pub fn file_name(&self) -> OsString {
        self.entry.file_name()
    }

    // HOST(pure): a stat, a listing or a path query
    #[must_use]
    pub fn path(&self) -> PathBuf {
        self.entry.path()
    }

    /// The type the listing gave, else an lstat's.
    ///
    /// # Errors
    /// Returns the metadata error if the directory entry lacks type information
    /// and the lookup fails.
    // HOST(pure): a stat, a listing or a path query
    pub fn file_type(&self) -> io::Result<FileType> {
        let result = match self.kind {
            Some(kind) => crate::host_calls::counted("entry-type", || Ok(kind)),
            None => host_call("entry-type", "pure", || self.entry.file_type()),
        };
        if self.recorded {
            probed("entry-type", &self.entry.path(), entry_type_json(&result));
        }
        result
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use std::cell::{Cell, RefCell};

    type Press = (usize, Box<dyn Fn()>);

    thread_local! {
        /// The entries this test thread took from the host's listings.
        static READ: Cell<usize> = const { Cell::new(0) };
        /// What happens while the host reads the entry of that number.
        static DURING: RefCell<Option<Press>> = const { RefCell::new(None) };
    }

    pub(super) fn note_read() {
        READ.set(READ.get() + 1);
        DURING.with_borrow(|during| if let Some((at, press)) = during && *at == READ.get() { press(); });
    }

    /// How many entries BODY, run as the evaluator, takes from the host.
    pub(crate) fn entries_read(body: impl FnOnce()) -> usize {
        READ.set(0);
        super::super::super::as_evaluator(None, body);
        READ.get()
    }

    /// `entries_read`, PRESS called while the host reads the entry numbered AT.
    pub(crate) fn entries_read_with(at: usize, press: impl Fn() + 'static, body: impl FnOnce()) -> usize {
        DURING.set(Some((at, Box::new(press))));
        let read = entries_read(body);
        DURING.set(None);
        read
    }
}
