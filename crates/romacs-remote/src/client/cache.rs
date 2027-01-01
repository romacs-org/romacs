//! Push-invalidated client-side metadata, directory, truename, and content-hash cache.
//!
//! An answer the agent calls `watched` stays valid until a pushed
//! `CacheInvalidate` or `CacheUnwatched`, or a local mutating RPC. Only the
//! agent knows what it watches, so anything else expires after `soft_ttl`.
//! An answer that a push or such an RPC overtook is not kept at all, nor any
//! while an RPC that changes something is unanswered, given up on or not.
//!
//! A change made here may reach a file by another name, through a link or a
//! linked directory, and no agent need tell. So it ends all that is known of
//! what names lead to, and every listing, which would tell of that again. One
//! made elsewhere may too, so a listing's word on that has no promise.
//!
//! The promise is about names: the agent watches the directory it read, not
//! those above it. Renaming one of those gives the names to other files
//! unseen, until something is asked about that directory again.
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use romacs_remote_proto::msg::{DirEntry, FileAttr, FileKind, OpenProbeResult};

#[derive(Clone)]
struct Cached<T> {
    value: T,
    inserted: Instant,
    watched: bool,
}

#[derive(Clone)]
pub struct CachedDir {
    pub entries: Vec<DirEntry>,
    pub uid_names: Vec<(u32, String)>,
    pub gid_names: Vec<(u32, String)>,
    pub watched: bool,
}

const MAX_CONTENT_CACHE_BYTES: usize = 32 * 1024 * 1024;
const MAX_SINGLE_CACHED_FILE: usize = 4 * 1024 * 1024;

#[derive(Clone)]
pub struct CachedFile {
    pub data: Vec<u8>,
    pub total_size: u64,
    pub mtime_sec: i64,
    pub mtime_nsec: u32,
    pub sha256: Vec<u8>,
}

pub struct RemoteCache {
    soft_ttl: Duration,
    /// The attributes of each name itself.
    lstats: HashMap<String, Cached<Option<FileAttr>>>,
    /// The attributes of what each name leads to.
    followed: HashMap<String, Cached<Option<FileAttr>>>,
    dirs: HashMap<String, Cached<CachedDir>>,
    truenames: HashMap<String, Cached<String>>,
    probes: HashMap<String, Cached<OpenProbeResult>>,
    files: HashMap<String, Cached<CachedFile>>,
    files_bytes: usize,
    /// How often the agent has pushed a change, or the client made one.
    changes: u64,
    /// The calls changing something that the agent has not answered.
    changing: HashSet<u64>,
    hits: AtomicU64,
    misses: AtomicU64,
}

impl RemoteCache {
    pub fn new(soft_ttl: Duration) -> Self {
        Self {
            soft_ttl,
            lstats: HashMap::new(),
            followed: HashMap::new(),
            dirs: HashMap::new(),
            truenames: HashMap::new(),
            probes: HashMap::new(),
            files: HashMap::new(),
            files_bytes: 0,
            changes: 0,
            changing: HashSet::new(),
            hits: AtomicU64::new(0),
            misses: AtomicU64::new(0),
        }
    }

    /// The changes so far, pushed or made here.
    pub fn changes(&self) -> u64 {
        self.changes
    }

    /// Whether an answer to what was asked after CHANGES changes still holds.
    pub fn is_current(&self, changes: u64) -> bool {
        self.changing.is_empty() && self.changes == changes
    }

    /// The client has call ID change PATHS, some time before it is answered.
    pub fn begin_change(&mut self, id: u64, paths: &[String]) {
        self.changing.insert(id);
        for path in paths {
            self.invalidate_path(path);
        }
    }

    /// Call ID is answered. What was asked before may be from before its change.
    pub fn end_change(&mut self, id: u64) {
        if self.changing.remove(&id) {
            self.changes += 1;
        }
    }

    /// The agent saw PATHS change.
    pub fn pushed_changes(&mut self, paths: &[String]) {
        self.changes += 1;
        for path in paths {
            self.forget_name(path);
        }
    }

    /// The agent stopped watching DIRS, and with them everything kept on the
    /// promise of a push: each directory and what it holds.
    pub fn pushed_unwatched(&mut self, dirs: &[String]) {
        self.changes += 1;
        let dirs: HashSet<&Path> = dirs.iter().map(Path::new).collect();
        let lost = |path: &str| {
            let path = Path::new(path);
            dirs.contains(path) || path.parent().is_some_and(|parent| dirs.contains(parent))
        };
        self.lstats.retain(|path, _| !lost(path));
        self.followed.retain(|path, _| !lost(path));
        self.dirs.retain(|path, _| !lost(path));
        self.probes.retain(|path, _| !lost(path));
        self.truenames.retain(|path, _| !lost(path));
        self.files.retain(|path, _| !lost(path));
        self.files_bytes = self.files.values().map(|file| file.value.data.len()).sum();
    }

    fn is_fresh<T>(&self, entry: &Cached<T>) -> bool {
        entry.watched || entry.inserted.elapsed() < self.soft_ttl
    }

    pub fn get_stat(&self, path: &str, follow: bool) -> Option<Option<FileAttr>> {
        let stats = if follow { &self.followed } else { &self.lstats };
        if let Some(entry) = stats.get(path)
            && self.is_fresh(entry)
        {
            self.hits.fetch_add(1, Ordering::Relaxed);
            return Some(entry.value.clone());
        }
        self.misses.fetch_add(1, Ordering::Relaxed);
        None
    }

    pub fn put_stat(&mut self, path: &str, follow: bool, attr: Option<FileAttr>, watched: bool) {
        let stats = if follow { &mut self.followed } else { &mut self.lstats };
        stats.insert(path.to_owned(), Cached { value: attr, inserted: Instant::now(), watched });
    }

    pub fn get_dir(&self, path: &str) -> Option<CachedDir> {
        if let Some(entry) = self.dirs.get(path)
            && self.is_fresh(entry)
        {
            self.hits.fetch_add(1, Ordering::Relaxed);
            return Some(entry.value.clone());
        }
        self.misses.fetch_add(1, Ordering::Relaxed);
        None
    }

    /// Keep LISTING of PATH, and with its attributes those of each name in it.
    /// A name that is no link leads to itself, and a directory has its name with
    /// a slash too, which is how completion asks.
    pub fn put_dir(&mut self, path: &str, listing: CachedDir) {
        let now = Instant::now();
        let watched = listing.watched;
        let base = path.trim_end_matches('/');
        for entry in &listing.entries {
            // One that is no UTF-8 comes with U+FFFD, and so as no file's name.
            if entry.name == "." || entry.name == ".." || entry.name.contains('\u{FFFD}') {
                continue;
            }
            if let Some(ref attr) = entry.attr {
                let child = if base.is_empty() {
                    format!("/{}", entry.name)
                } else {
                    format!("{base}/{}", entry.name)
                };
                // What a directory holds changes its own times unseen from here,
                // and so does a write to a file by another name.
                let watched = watched && attr.kind != FileKind::Directory && attr.nlinks == 1;
                let kept = Cached { value: Some(attr.clone()), inserted: now, watched: false };
                if attr.kind == FileKind::Directory {
                    self.followed.insert(format!("{child}/"), kept.clone());
                }
                if attr.kind != FileKind::Symlink {
                    self.followed.insert(child.clone(), kept.clone());
                }
                self.lstats.insert(child, Cached { watched, ..kept });
            }
        }
        // With attributes it tells those of directories too, `..` at least.
        let watched = watched && listing.entries.iter().all(|entry| entry.attr.is_none());
        self.dirs.insert(path.to_owned(), Cached { value: listing, inserted: now, watched });
    }

    pub fn get_truename(&self, path: &str) -> Option<String> {
        if let Some(entry) = self.truenames.get(path)
            && self.is_fresh(entry)
        {
            self.hits.fetch_add(1, Ordering::Relaxed);
            return Some(entry.value.clone());
        }
        self.misses.fetch_add(1, Ordering::Relaxed);
        None
    }

    pub fn put_truename(&mut self, path: &str, truename: String) {
        self.truenames.insert(
            path.to_owned(),
            Cached { value: truename, inserted: Instant::now(), watched: false },
        );
    }

    pub fn get_probe(&self, path: &str) -> Option<OpenProbeResult> {
        if let Some(entry) = self.probes.get(path)
            && self.is_fresh(entry)
        {
            self.hits.fetch_add(1, Ordering::Relaxed);
            return Some(entry.value.clone());
        }
        self.misses.fetch_add(1, Ordering::Relaxed);
        None
    }

    /// WATCHED promises the file's attributes only: its true name and its
    /// repository also depend on directories above, so they expire.
    pub fn put_probe(&mut self, path: &str, probe: OpenProbeResult, watched: bool) {
        self.put_stat(path, false, probe.attr.clone(), watched);
        self.put_truename(path, probe.truename.clone());
        self.probes.insert(path.to_owned(), Cached { value: probe, inserted: Instant::now(), watched: false });
    }

    pub fn get_file_fresh(&self, path: &str) -> Option<CachedFile> {
        if let Some(entry) = self.files.get(path)
            && self.is_fresh(entry)
        {
            self.hits.fetch_add(1, Ordering::Relaxed);
            return Some(entry.value.clone());
        }
        None
    }

    pub fn get_file_stale(&self, path: &str) -> Option<CachedFile> {
        self.files.get(path).map(|e| e.value.clone())
    }

    pub fn put_file(&mut self, path: &str, file: CachedFile, watched: bool) {
        if file.data.len() > MAX_SINGLE_CACHED_FILE {
            return;
        }
        if let Some(old) = self.files.remove(path) {
            self.files_bytes = self.files_bytes.saturating_sub(old.value.data.len());
        }
        if self.files_bytes + file.data.len() > MAX_CONTENT_CACHE_BYTES {
            self.files.clear();
            self.files_bytes = 0;
        }
        self.files_bytes += file.data.len();
        self.files.insert(
            path.to_owned(),
            Cached { value: file, inserted: Instant::now(), watched },
        );
    }

    /// The client changed PATH.
    pub fn invalidate_path(&mut self, path: &str) {
        self.changes += 1;
        self.followed.clear();
        self.dirs.clear();
        self.forget_name(path);
    }

    /// Forget what is known of PATH, with and without a slash at its end, and
    /// the listing it is in: the agent told of a change, or the client doubts it.
    pub fn forget_name(&mut self, path: &str) {
        let norm = path.trim_end_matches('/');
        for name in [path, norm, &format!("{norm}/")] {
            self.lstats.remove(name);
            self.followed.remove(name);
            self.dirs.remove(name);
            self.truenames.remove(name);
            self.probes.remove(name);
            if let Some(old) = self.files.remove(name) {
                self.files_bytes = self.files_bytes.saturating_sub(old.value.data.len());
            }
        }
        if let Some(parent) = Path::new(norm).parent().and_then(|p| p.to_str()) {
            self.dirs.remove(parent);
            let with_slash = if parent == "/" { "/".to_owned() } else { format!("{parent}/") };
            self.dirs.remove(&with_slash);
        }
    }

    pub fn counters(&self) -> (u64, u64) {
        (self.hits.load(Ordering::Relaxed), self.misses.load(Ordering::Relaxed))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn file(path: &str, cache: &mut RemoteCache, watched: bool) {
        cache.put_stat(path, false, None, watched);
        let data = b"text".to_vec();
        cache.put_file(path, CachedFile { data, total_size: 4, mtime_sec: 0, mtime_nsec: 0, sha256: Vec::new() }, watched);
    }

    #[test]
    fn only_a_promised_answer_outlives_the_ttl() {
        let mut cache = RemoteCache::new(Duration::ZERO);
        file("/a/watched", &mut cache, true);
        file("/a/not", &mut cache, false);
        assert!(cache.get_stat("/a/watched", false).is_some());
        assert!(cache.get_file_fresh("/a/watched").is_some());
        assert!(cache.get_stat("/a/not", false).is_none(), "a watched neighbour promises nothing");
        assert!(cache.get_file_fresh("/a/not").is_none());
    }

    #[test]
    fn an_answer_holds_unless_something_changed_since_it_was_asked_for() {
        let mut cache = RemoteCache::new(Duration::ZERO);
        let before = cache.changes();
        assert!(cache.is_current(before));
        cache.begin_change(1, &["/a/f".to_owned()]);
        cache.begin_change(2, &["/a/g".to_owned()]);
        let during = cache.changes();
        cache.end_change(1);
        assert!(!cache.is_current(cache.changes()), "the other is unanswered");
        cache.end_change(2);
        assert_eq!([before, during, cache.changes()].map(|asked| cache.is_current(asked)), [false, false, true]);
        cache.end_change(3);
        assert!(cache.is_current(cache.changes()));
    }

    #[test]
    fn a_lost_watch_takes_back_its_promises_alone() {
        let mut cache = RemoteCache::new(Duration::ZERO);
        for path in ["/a", "/a/f", "/a/b/f", "/c/f"] {
            file(path, &mut cache, true);
        }
        cache.pushed_unwatched(&["/a".to_owned()]);
        let kept = |path| cache.get_file_fresh(path).is_some() && cache.get_stat(path, false).is_some();
        assert_eq!(["/a", "/a/f", "/a/b/f", "/c/f"].map(kept), [false, false, true, true]);
        assert_eq!(cache.files_bytes, 8);
    }
}
