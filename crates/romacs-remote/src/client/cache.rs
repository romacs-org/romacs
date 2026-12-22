//! Push-invalidated client-side metadata, directory, truename, and content-hash cache.
//!
//! An answer the agent calls `watched` stays valid until a pushed
//! `CacheInvalidate` or `CacheUnwatched`, or a local mutating RPC. Only the
//! agent knows what it watches, so anything else expires after `soft_ttl`.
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
    stats: HashMap<(String, bool), Cached<Option<FileAttr>>>,
    dirs: HashMap<String, Cached<CachedDir>>,
    truenames: HashMap<String, Cached<String>>,
    probes: HashMap<String, Cached<OpenProbeResult>>,
    files: HashMap<String, Cached<CachedFile>>,
    files_bytes: usize,
    /// How often the agent has pushed a change.
    pushes: u64,
    hits: AtomicU64,
    misses: AtomicU64,
}

impl RemoteCache {
    pub fn new(soft_ttl: Duration) -> Self {
        Self {
            soft_ttl,
            stats: HashMap::new(),
            dirs: HashMap::new(),
            truenames: HashMap::new(),
            probes: HashMap::new(),
            files: HashMap::new(),
            files_bytes: 0,
            pushes: 0,
            hits: AtomicU64::new(0),
            misses: AtomicU64::new(0),
        }
    }

    /// The pushes so far, for [`Self::promised`] once the answer to a call
    /// made now arrives.
    pub fn pushes(&self) -> u64 {
        self.pushes
    }

    /// Whether an answer the agent calls WATCHED can be kept until a push. A
    /// push that arrived since the call, at ASKED, may have been about it.
    pub fn promised(&self, watched: bool, asked: u64) -> bool {
        watched && self.pushes == asked
    }

    /// The agent saw PATHS change.
    pub fn pushed_changes(&mut self, paths: &[String]) {
        self.pushes += 1;
        for path in paths {
            self.invalidate_path(path);
        }
    }

    /// The agent stopped watching DIRS, and with them everything kept on the
    /// promise of a push: each directory and what it holds.
    pub fn pushed_unwatched(&mut self, dirs: &[String]) {
        self.pushes += 1;
        let dirs: HashSet<&Path> = dirs.iter().map(Path::new).collect();
        let lost = |path: &str| {
            let path = Path::new(path);
            dirs.contains(path) || path.parent().is_some_and(|parent| dirs.contains(parent))
        };
        self.stats.retain(|(path, _), _| !lost(path));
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
        if let Some(entry) = self.stats.get(&(path.to_owned(), follow))
            && self.is_fresh(entry)
        {
            self.hits.fetch_add(1, Ordering::Relaxed);
            return Some(entry.value.clone());
        }
        self.misses.fetch_add(1, Ordering::Relaxed);
        None
    }

    pub fn put_stat(&mut self, path: &str, follow: bool, attr: Option<FileAttr>, watched: bool) {
        self.stats.insert(
            (path.to_owned(), follow),
            Cached { value: attr, inserted: Instant::now(), watched },
        );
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

    pub fn put_dir(&mut self, path: &str, listing: CachedDir) {
        let now = Instant::now();
        let watched = listing.watched;
        let base = path.trim_end_matches('/');
        for entry in &listing.entries {
            if entry.name == "." || entry.name == ".." {
                continue;
            }
            if let Some(ref attr) = entry.attr {
                let child = if base.is_empty() {
                    format!("/{}", entry.name)
                } else {
                    format!("{base}/{}", entry.name)
                };
                // What a directory holds changes its own times unseen from here.
                let watched = watched && attr.kind != FileKind::Directory;
                self.stats.insert(
                    (child, false),
                    Cached { value: Some(attr.clone()), inserted: now, watched },
                );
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

    pub fn invalidate_path(&mut self, path: &str) {
        let norm = path.trim_end_matches('/');
        self.stats.remove(&(path.to_owned(), false));
        self.stats.remove(&(path.to_owned(), true));
        self.stats.remove(&(norm.to_owned(), false));
        self.stats.remove(&(norm.to_owned(), true));
        self.dirs.remove(path);
        self.dirs.remove(norm);
        self.truenames.remove(path);
        self.truenames.remove(norm);
        self.probes.remove(path);
        self.probes.remove(norm);
        if let Some(old) = self.files.remove(path) {
            self.files_bytes = self.files_bytes.saturating_sub(old.value.data.len());
        }
        if let Some(old) = self.files.remove(norm) {
            self.files_bytes = self.files_bytes.saturating_sub(old.value.data.len());
        }
        if let Some(parent) = Path::new(norm).parent().and_then(|p| p.to_str()) {
            self.dirs.remove(parent);
            let with_slash = if parent == "/" { "/".to_owned() } else { format!("{parent}/") };
            self.dirs.remove(&with_slash);
        }
    }

    pub fn clear(&mut self) {
        self.stats.clear();
        self.dirs.clear();
        self.truenames.clear();
        self.probes.clear();
        self.files.clear();
        self.files_bytes = 0;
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

    #[test]
    fn a_push_during_the_call_voids_its_promise() {
        let mut cache = RemoteCache::new(Duration::ZERO);
        let asked = cache.pushes();
        assert!(cache.promised(true, asked));
        cache.pushed_changes(&["/a/f".to_owned()]);
        assert!(!cache.promised(true, asked));
    }
}
