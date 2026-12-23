//! The compiled-Lisp store: `$XDG_CACHE_HOME/romacs/lisp/`, beside the
//! world store, private like it. One directory per compiler generation,
//! one per key in it, one artifact per set of observed inputs:
//! `GEN/KEY/INPUTS.rlc`. Writes are a private temporary file renamed into
//! place, so a reader sees a whole artifact or none. One lock file,
//! `STORE/lock`, orders the writers: publication and the use log take it
//! shared, maintenance (`prune`) exclusive.
//!
//! An artifact is `MAGIC`, the xxh3-128 of its body (a check against
//! damage, read on every load, so a fast one), then the body: the
//! status (compiled, or why the file loads as source), the source's
//! resolved path, the observed inputs (host records, `host::replay`'s
//! kind, and the files the compile loaded), the name table and the units.
use super::codec::{Reader, Writer};
pub(crate) use crate::digest::hex;
use crate::{COMPILER_ID, host};
use serde_json::Value as Json;
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::path::{Path, PathBuf};

const MAGIC: &[u8] = b"RLC7\n";
/// The default cap on the store's artifacts, in bytes.
pub(super) const BUDGET: u64 = 256 << 20;
/// The size under which a use log is left as it is, however often it repeats
/// itself: about 4,000 loads.
const LOG_SLACK: u64 = 1 << 20;

/// This compiler generation's directory: older generations are pruned.
pub(super) fn generation(store: &Path) -> PathBuf {
    store.join(&hex(&Sha256::digest(COMPILER_ID.as_bytes()))[..16])
}

/// The key of SOURCE (its resolved path, `rooted` under ROOT, and content
/// DIGEST) compiled in the environment ENV. `load-path` is not keyed: the
/// compile's library resolutions are observed inputs, checked on the
/// `load-path` of the load.
pub(super) fn key(env: &str, root: Option<&Path>, source: &Path, digest: &[u8; 32]) -> [u8; 32] {
    let mut hash = Sha256::new();
    hash.update(COMPILER_ID.as_bytes());
    hash.update([0]);
    hash.update(env.as_bytes());
    hash.update([1]);
    hash.update(rooted_path(root, source).as_bytes());
    hash.update([0]);
    hash.update(digest);
    hash.finalize().into()
}

/// Where a rooted name's root was: a NUL, which no path holds.
const ROOT: char = '\0';

/// PATH as an artifact names it: under ROOT, the installation's tree,
/// relative to it behind `ROOT` (`\0/lisp/subr.el`), so a copy of the tree
/// elsewhere names it alike; any other file by its path, a user's package
/// as a library of the tree by one rule.
pub(super) fn rooted_path(root: Option<&Path>, path: &Path) -> String {
    match root.and_then(|root| path.strip_prefix(root).ok()) {
        Some(rest) => format!("{ROOT}/{}", rest.display()),
        None => path.display().to_string(),
    }
}

/// RECORD, an observed input, with every string naming a file under ROOT
/// `rooted_path`ed: what an artifact keeps, so its inputs, and the name of
/// its inputs file, are the same wherever the tree was.
pub(super) fn rooted(record: &Json, root: Option<&Path>) -> Json {
    let Some(root) = root else { return record.clone() };
    let prefix = root.display().to_string();
    map_strings(record, &|s: &str| {
        let rest = s.strip_prefix(&prefix)?;
        (rest.is_empty() || rest.starts_with('/')).then(|| format!("{ROOT}{rest}"))
    })
}

/// RECORD as `rooted` kept it, with ROOT, this process's tree, put back:
/// the record a check replays here.
pub(super) fn unrooted(record: &Json, root: Option<&Path>) -> Json {
    let Some(root) = root else { return record.clone() };
    let prefix = root.display().to_string();
    map_strings(record, &|s: &str| s.strip_prefix(ROOT).map(|rest| format!("{prefix}{rest}")))
}

/// The observed input that binds an artifact to ROOT when one of its
/// encoded units, or a name in its name table (CAPTURED, both), holds ROOT's
/// path: a constant a compile captured from the
/// tree (a file name), which a copy of the tree elsewhere must not see. None
/// when none does, so the artifact serves any copy. Kept as written, never
/// `rooted`.
pub(super) fn root_record<'a>(root: Option<&Path>, mut captured: impl Iterator<Item = &'a [u8]>) -> Option<Json> {
    let root = root?;
    let name = root.display().to_string();
    let needle = name.as_bytes();
    captured.any(|bytes| bytes.windows(needle.len()).any(|w| w == needle))
        .then(|| serde_json::json!({"kind": "root", "path": name}))
}

/// VALUE with each string F maps replaced, the others kept.
fn map_strings(value: &Json, f: &dyn Fn(&str) -> Option<String>) -> Json {
    match value {
        Json::String(s) => f(s).map_or_else(|| value.clone(), Json::String),
        Json::Array(items) => Json::Array(items.iter().map(|v| map_strings(v, f)).collect()),
        Json::Object(map) => Json::Object(map.iter().map(|(k, v)| (k.clone(), map_strings(v, f))).collect()),
        _ => value.clone(),
    }
}

/// Why an artifact's file loads as source, or that it is compiled: the
/// compile refused it (`Source`: `no-byte-compile`, say) or failed
/// (`Error`). Either loads as source.
pub(super) enum Status {
    Compiled,
    Source(String),
    Error(String),
}

/// One unit's place: the top-level form it came from and its bytes.
pub(super) struct UnitEntry {
    pub(super) ordinal: usize,
    pub(super) byte: usize,
    pub(super) end: usize,
    pub(super) line: usize,
    pub(super) range: std::ops::Range<usize>,
}

pub(super) struct Artifact {
    /// Shared with the bodies a load leaves pending (`PendingBody`).
    pub(super) bytes: std::sync::Arc<Vec<u8>>,
    pub(super) status: Status,
    /// The observed inputs, each a record's text, and the names, as
    /// places in BYTES (`text`).
    pub(super) inputs: Vec<std::ops::Range<usize>>,
    pub(super) names: Vec<std::ops::Range<usize>>,
    pub(super) units: Vec<UnitEntry>,
}

impl Artifact {
    /// The text at RANGE, one of `inputs` or `names`: UTF-8, as `decode` checked.
    pub(super) fn text(&self, range: &std::ops::Range<usize>) -> &str {
        std::str::from_utf8(&self.bytes[range.clone()]).unwrap_or_default()
    }
}

/// An artifact's bytes, its inputs part's digest naming it.
pub(super) fn encode(status: &Status, source: &str, inputs: &[Json], names: &[String],
                     units: &[(usize, usize, usize, usize, Vec<u8>)]) -> (Vec<u8>, [u8; 32]) {
    let mut body = Writer::default();
    match status {
        Status::Compiled => {
            body.byte(0);
            body.str("");
        }
        Status::Source(reason) => {
            body.byte(1);
            body.str(reason);
        }
        Status::Error(reason) => {
            body.byte(2);
            body.str(reason);
        }
    }
    body.str(source);
    // In one order, so concurrent compiles of a file that saw the same
    // inputs publish the same artifact.
    let mut inputs_text: Vec<String> = inputs.iter().map(Json::to_string).collect();
    inputs_text.sort();
    inputs_text.dedup();
    let mut inputs_hash = Sha256::new();
    body.n(inputs_text.len());
    for text in &inputs_text {
        inputs_hash.update(text.as_bytes());
        inputs_hash.update([0]);
        body.str(text);
    }
    body.n(names.len());
    for name in names {
        body.str(name);
    }
    body.n(units.len());
    for (ordinal, byte, end, line, data) in units {
        for n in [*ordinal, *byte, *end, *line] {
            body.n(n);
        }
        body.data(data);
    }
    let mut out = Writer::default();
    out.raw(MAGIC);
    out.raw(&checksum(&body.bytes));
    out.raw(&body.bytes);
    (out.bytes, inputs_hash.finalize().into())
}

fn checksum(body: &[u8]) -> [u8; 16] {
    twox_hash::XxHash3_128::oneshot(body).to_le_bytes()
}

/// The artifact BYTES hold, when they are whole.
pub(super) fn decode(bytes: Vec<u8>) -> crate::Result<Artifact> {
    let body_at = MAGIC.len() + 16;
    if bytes.len() < body_at || &bytes[..MAGIC.len()] != MAGIC {
        return Err("not a compiled Lisp artifact".into());
    }
    if checksum(&bytes[body_at..])[..] != bytes[MAGIC.len()..body_at] {
        return Err("compiled Lisp artifact corrupt".into());
    }
    let mut r = Reader::new(&bytes[body_at..]);
    let status = match (r.byte()?, r.str()?) {
        (0, _) => Status::Compiled,
        (1, reason) => Status::Source(reason.to_owned()),
        (2, reason) => Status::Error(reason.to_owned()),
        _ => return Err("compiled Lisp artifact: bad status".into()),
    };
    let _source = r.str()?;
    let place = |s: &str| {
        let start = s.as_ptr() as usize - bytes.as_ptr() as usize;
        start..start + s.len()
    };
    let n = r.count()?;
    let inputs = (0..n).map(|_| r.str().map(place)).collect::<crate::Result<Vec<_>>>()?;
    let n = r.count()?;
    let names = (0..n).map(|_| r.str().map(place)).collect::<crate::Result<Vec<_>>>()?;
    let n = r.count()?;
    let mut units = Vec::with_capacity(n);
    for _ in 0..n {
        let (ordinal, byte, end, line) = (r.n()?, r.n()?, r.n()?, r.n()?);
        let data = r.data()?;
        let start = data.as_ptr() as usize - bytes.as_ptr() as usize;
        units.push(UnitEntry { ordinal, byte, end, line, range: start..start + data.len() });
    }
    if !r.done() {
        return Err("compiled Lisp artifact: trailing data".into());
    }
    Ok(Artifact { bytes: std::sync::Arc::new(bytes), status, inputs, names, units })
}

/// A store directory, made private when missing.
fn subdir(dir: &Path) -> std::io::Result<()> {
    // HOST(via publish): reached from the store's entry
    match host::create_dir(dir, 0o700) {
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => Ok(()),
        made => made,
    }
}

fn read(path: &Path) -> std::io::Result<Vec<u8>> {
    use std::io::Read;
    let mut bytes = vec![];
    // HOST(via lookup): reached from the store's entry
    host::open_store_file(path, host::StoreOpen::Read)?.read_to_end(&mut bytes)?;
    Ok(bytes)
}

/// The first artifact for KEY whose inputs VALID accepts. A damaged one
/// is deleted: its generation fixes its format, so it can never load.
pub(super) fn lookup(store: &Path, key: &[u8; 32], mut valid: impl FnMut(&Artifact) -> bool) -> Option<(PathBuf, Artifact)> {
    let dir = generation(store).join(hex(key));
    let mut candidates: Vec<PathBuf> = host::read_dir(&dir).ok()?
        .filter_map(|entry| entry.ok().map(|e| e.path()))
        .filter(|p| p.extension().is_some_and(|e| e == "rlc"))
        .collect();
    candidates.sort();
    candidates.into_iter().find_map(|path| {
        let Ok(artifact) = decode(read(&path).ok()?) else {
            // HOST(via lookup): reached from the store's entry
            let _ = host::remove_file(&path);
            return None;
        };
        valid(&artifact).then_some((path, artifact))
    })
}

/// Whether KEY has any artifact, whatever its inputs.
pub(super) fn has_artifact(store: &Path, key: &[u8; 32]) -> bool {
    // HOST(via has_artifact): reached from the store's entry
    host::read_dir(generation(store).join(hex(key))).is_ok_and(|mut entries| {
        entries.any(|e| e.is_ok_and(|e| e.path().extension().is_some_and(|x| x == "rlc")))
    })
}

/// The artifact at PATH, as a compile process published it.
pub(super) fn open(path: &Path) -> crate::Result<Artifact> {
    decode(read(path).map_err(|e| format!("{}: {e}", path.display()))?)
}

/// STORE's lock, taken as HOW, held until the file is dropped; a `Try`
/// lock held elsewhere is an error (`WouldBlock`).
pub(super) fn lock(store: &Path, how: host::Flock) -> std::io::Result<std::fs::File> {
    // HOST(via lock): reached from the store's entry
    let file = host::open_store_file(store.join("lock"), host::StoreOpen::Write { create: true, truncate: false })?;
    // HOST(via lock): reached from the store's entry
    if !host::lock(&file, how)? {
        return Err(std::io::ErrorKind::WouldBlock.into());
    }
    Ok(file)
}

/// Publish BYTES as KEY's artifact named by INPUTS: its path, or an error
/// when the store cannot be written.
pub(super) fn publish(store: &Path, key: &[u8; 32], inputs: &[u8; 32], bytes: &[u8]) -> std::io::Result<PathBuf> {
    let generation = generation(store);
    subdir(store)?;
    let _lock = lock(store, host::Flock::Shared)?;
    subdir(&generation)?;
    let dir = generation.join(hex(key));
    subdir(&dir)?;
    let path = dir.join(format!("{}.rlc", hex(inputs)));
    let temporary = dir.join(format!(".{}.{}", hex(inputs), host::pid()));
    // HOST(via publish): reached from the store's entry
    host::write_store_file(&temporary, bytes)?;
    // HOST(via publish): reached from the store's entry
    host::rename(&temporary, &path)?;
    Ok(path)
}

/// Note that the artifact at PATH, of the source file SOURCE, was used:
/// for pruning, and for what a background compile does first (`history`).
/// A line is the artifact's path in its generation, a tab, the source's,
/// appended in one write. Not recorded while maintenance holds the store,
/// which no load waits for.
pub(super) fn note_use(store: &Path, path: &Path, source: &Path) {
    use std::io::Write;
    let Ok(_lock) = lock(store, host::Flock::TryShared) else { return };
    let log = generation(store).join("use.log");
    // HOST(via note_use): reached from the store's entry
    if let Ok(mut file) = host::open_store_file(&log, host::StoreOpen::Append) {
        let line = format!("{}\t{}\n", path.strip_prefix(generation(store)).unwrap_or(path).display(), source.display());
        // HOST(via note_use): reached from the store's entry
        // HOST(escape): appends a line to the compiled-Lisp store's log
        let _ = file.write_all(line.as_bytes());
    }
}

/// Keep the store within BUDGET: other generations go first, but the last
/// one before this that holds artifacts when both fit; then this
/// generation's least recently used artifacts by the use log (atime is not
/// trusted), which is then compacted; never one of KEEP, at the cost of the
/// budget. Runs after a compile publishes, never inside a load, holding
/// the store's lock alone.
pub(super) fn prune(store: &Path, budget: u64, keep: &HashSet<PathBuf>) -> std::io::Result<Vec<PathBuf>> {
    let _lock = lock(store, host::Flock::Exclusive)?;
    let current = generation(store);
    let mut removed = vec![];
    let size = |dir: &Path| artifacts(dir).iter().map(|(_, n)| n).sum::<u64>();
    let mut total = size(&current);
    let mut older = older_generations(store, &current)?;
    if let Some((at, previous)) = older.iter().map(|dir| size(dir)).enumerate().rfind(|(_, n)| *n > 0)
        && total + previous <= budget
    {
        total += previous;
        older.remove(at);
    }
    for dir in &older {
        remove_generation(dir, &mut removed);
    }
    if total <= budget {
        compact_use_log(&current)?;
        return Ok(removed);
    }
    evict(&current, total, budget * 9 / 10, keep, &mut removed)?;
    Ok(removed)
}

/// Remove the generation CURRENT's artifacts but KEEP's, least recently used
/// first, until TOTAL bytes are ENOUGH, each put on REMOVED, and its use
/// log's lines of them.
fn evict(current: &Path, mut total: u64, enough: u64, keep: &HashSet<PathBuf>, removed: &mut Vec<PathBuf>) -> std::io::Result<()> {
    let (_, mut log) = use_log(current);
    let artifact = |line: &str| current.join(line.split('\t').next().unwrap_or(line));
    let last_use: std::collections::HashMap<PathBuf, usize> = log.iter().enumerate().map(|(i, line)| (artifact(line), i + 1)).collect();
    let mut files = artifacts(current);
    files.sort_by_key(|(path, _)| last_use.get(path).copied().unwrap_or(0));
    let mut evicted = HashSet::new();
    for (path, size) in files.into_iter().filter(|(path, _)| !keep.contains(path)) {
        if total <= enough {
            break;
        }
        // HOST(via prune): reached from the store's entry
        if host::remove_file(&path).is_ok() {
            total -= size;
            evicted.insert(path.clone());
            removed.push(path);
        }
    }
    log.retain(|line| !evicted.contains(&artifact(line)));
    rewrite_use_log(current, &log)
}

/// STORE's generations other than CURRENT, oldest first, by modification time.
fn older_generations(store: &Path, current: &Path) -> std::io::Result<Vec<PathBuf>> {
    let mut generations: Vec<(std::time::SystemTime, PathBuf)> = host::read_dir(store)?
        .filter_map(|e| {
            let path = e.ok()?.path();
            let name = path.file_name()?.to_str()?.to_owned();
            (name.len() == 16 && hexadecimal(&name) && path != current && host::probe(host::Probe::IsDir, &path))
                .then(|| (host::metadata(&path).and_then(|m| m.modified()).unwrap_or(std::time::UNIX_EPOCH), path))
        })
        .collect();
    generations.sort();
    Ok(generations.into_iter().map(|(_, dir)| dir).collect())
}

fn hexadecimal(name: &str) -> bool {
    name.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Whether FILE is a temporary one `publish` or `rewrite_use_log` left when
/// its process ended before the rename: `.INPUTS.PID` or `.use.log.PID`.
fn temporary(file: &Path) -> bool {
    let name = file.file_name().and_then(|name| name.to_str()).and_then(|name| name.strip_prefix('.'));
    name.and_then(|name| name.rsplit_once('.')).is_some_and(|(what, pid)|
        (what == "use.log" || (what.len() == 64 && hexadecimal(what))) && pid.parse::<u32>().is_ok())
}

/// The artifacts of the generation DIR, each with its size.
fn artifacts(dir: &Path) -> Vec<(PathBuf, u64)> {
    let mut out = vec![];
    for key in host::read_dir(dir).into_iter().flatten().flatten() {
        for file in host::read_dir(key.path()).into_iter().flatten().flatten() {
            let path = file.path();
            if path.extension().is_some_and(|e| e == "rlc")
                && let Ok(meta) = host::symlink_metadata(&path)
            {
                out.push((path, meta.len()));
            }
        }
    }
    out
}

/// The generation DIR removed, its artifacts first, each one removed put on
/// REMOVED, then its logs and temporaries. Any other file stays, and so do
/// the directories that hold it.
fn remove_generation(dir: &Path, removed: &mut Vec<PathBuf>) {
    for (path, _) in artifacts(dir) {
        // HOST(via prune): reached from the store's entry
        if host::remove_file(&path).is_ok() {
            removed.push(path);
        }
    }
    let entries = |dir: &Path| host::read_dir(dir).into_iter().flatten().flatten().map(|entry| entry.path()).collect::<Vec<_>>();
    let mut files = vec![dir.join("use.log"), dir.join("compile.log")];
    let inside = entries(dir);
    files.extend(inside.iter().flat_map(|key| entries(key)).chain(inside.iter().cloned()).filter(|path| temporary(path)));
    for file in files {
        // HOST(via prune): reached from the store's entry
        let _ = host::remove_file(file);
    }
    for key in inside {
        // HOST(via prune): reached from the store's entry
        let _ = host::remove_dir(key);
    }
    // HOST(via prune): reached from the store's entry
    let _ = host::remove_dir(dir);
}

/// The generation DIR's use log: how many lines it has, and the last mention
/// of each, in order. Artifact and source together: two trees can share an
/// artifact, and `history` answers with both their files.
fn use_log(dir: &Path) -> (usize, Vec<String>) {
    let log = read(&dir.join("use.log")).unwrap_or_default();
    let text = String::from_utf8_lossy(&log);
    let mut seen = HashSet::new();
    let mut last: Vec<String> = text.lines().rev().filter(|line| seen.insert(*line)).map(str::to_owned).collect();
    last.reverse();
    (text.lines().count(), last)
}

/// The generation DIR's use log without what it repeats, once it is large
/// and at least half of it repeats. The caller holds the store's lock alone.
fn compact_use_log(dir: &Path) -> std::io::Result<()> {
    if !host::metadata(dir.join("use.log")).is_ok_and(|meta| meta.len() > LOG_SLACK) {
        return Ok(());
    }
    let (lines, last) = use_log(dir);
    if lines < 2 * last.len() { Ok(()) } else { rewrite_use_log(dir, &last) }
}

/// Compact STORE's use log when it needs it and no one else has the store: a
/// store that serves every load publishes nothing, so `prune` never runs.
pub(super) fn maintain_use_log(store: &Path) {
    if let Ok(_lock) = lock(store, host::Flock::TryExclusive) {
        let _ = compact_use_log(&generation(store));
    }
}

/// The CURRENT generation's use log rewritten to KEPT's lines, in order.
fn rewrite_use_log(current: &Path, kept: &[String]) -> std::io::Result<()> {
    let mut text = String::new();
    for line in kept {
        text.push_str(line);
        text.push('\n');
    }
    let temporary = current.join(format!(".use.log.{}", host::pid()));
    // HOST(via prune): reached from the store's entry
    host::write_store_file(&temporary, text)?;
    // HOST(via prune): reached from the store's entry
    host::rename(&temporary, current.join("use.log"))
}

/// The source files compiled loads used, most recent first, from the use
/// logs of every generation in the store: a new compiler's generation
/// starts from what the one before it served.
pub(super) fn history(store: &Path) -> Vec<PathBuf> {
    // HOST(via history): reached from the store's entry
    let mut logs: Vec<(std::time::SystemTime, PathBuf)> = host::read_dir(store).into_iter().flatten().flatten()
        .map(|e| e.path().join("use.log"))
        .filter_map(|log| Some((host::metadata(&log).ok()?.modified().ok()?, log)))
        .collect();
    logs.sort();
    let mut sources: Vec<PathBuf> = vec![];
    let mut seen = HashSet::new();
    for (_, log) in logs.iter().rev() {
        let text = read(log).unwrap_or_default();
        for line in String::from_utf8_lossy(&text).lines().rev() {
            if let Some((_, source)) = line.split_once('\t')
                && seen.insert(source.to_owned())
            {
                sources.push(PathBuf::from(source));
            }
        }
    }
    sources
}

/// SOURCE's content digest, memoised by its identity and change times in
/// the store (as the world store keeps the executable's) and in this
/// process.
pub(crate) fn source_digest(store: &Path, source: &Path) -> std::io::Result<[u8; 32]> {
    use std::os::unix::fs::MetadataExt;
    type Stamp = (String, [u8; 32]);
    static MEMO: std::sync::Mutex<Option<std::collections::HashMap<PathBuf, Stamp>>> = std::sync::Mutex::new(None);
    let file = host::open_world_file(source)?;
    let meta = host::file_metadata(&file)?;
    let identity = format!("{}-{}-{}-{}.{}-{}.{}", meta.dev(), meta.ino(), meta.size(), meta.mtime(), meta.mtime_nsec(),
                           meta.ctime(), meta.ctime_nsec());
    if let Some((id, digest)) = MEMO.lock().unwrap().get_or_insert_default().get(source)
        && *id == identity
    {
        return Ok(*digest);
    }
    let ids = store.join("ids");
    let cached = ids.join(&identity);
    let cached_digest = host::read_store_file(&cached).ok().and_then(|text| {
        let mut digest = [0; 32];
        for (i, byte) in digest.iter_mut().enumerate() {
            *byte = u8::from_str_radix(text.get(2 * i..2 * i + 2)?, 16).ok()?;
        }
        Some(digest)
    });
    let digest = if let Some(digest) = cached_digest {
        digest
    } else {
        use std::io::Read;
        let mut bytes = vec![];
        (&file).read_to_end(&mut bytes)?;
        let digest: [u8; 32] = Sha256::digest(&bytes).into();
        if subdir(store).and_then(|()| subdir(&ids)).is_ok() {
            let _ = host::write_store_file(&cached, hex(&digest));
        }
        digest
    };
    MEMO.lock().unwrap().get_or_insert_default().insert(source.to_owned(), (identity, digest));
    Ok(digest)
}
