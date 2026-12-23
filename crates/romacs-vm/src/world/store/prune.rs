//! Decide which worlds to keep and remove only files in a checked store.
use super::locks::pause_for_test;
use super::names::{identity_entry, world_file};
use super::recipe::family;
use super::{Json, World, checked_store, hex, host, identity_name, lock_store, now_seconds, store_path};
use std::collections::{BTreeMap, HashSet};
use std::io::ErrorKind;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

/// Whether PATH is a regular file, its own and not a symlink's target.
fn regular(path: &Path) -> bool {
    host::symlink_metadata(path).is_ok_and(|m| m.file_type().is_file())
}

/// Whether PATH is a directory, not a symlink to one.
fn real_dir(path: &Path) -> bool {
    host::symlink_metadata(path).is_ok_and(|m| m.file_type().is_dir())
}

/// A world unused this long is pruned (`prune`).
const UNUSED: u64 = 7 * 86400;
/// And one of a missing executable (`missing`) once unused this long: a
/// build that links its executable again, or a disk away for a moment,
/// costs it nothing, and a longer absence one build.
const ORPHAN_UNUSED: u64 = 86400;
/// The most worlds, and bytes on disk, a store keeps beside those in use.
pub(super) const MOST_WORLDS: usize = 3;
const MOST_BYTES: u64 = 4 << 30;

/// One world in a store, as `prune` sees it.
struct Stored {
    key: String,
    /// Its family (`family`), which `prune_plan` bounds alone.
    family: String,
    /// When it was last used (seconds since the epoch).
    used: u64,
    /// Its files' size on disk.
    bytes: u64,
    /// A builder or a restored process holds it.
    busy: bool,
    /// It has a manifest and no image: what a build on its inputs could not
    /// capture, which keeps a launch from building it again.
    uncaptured: bool,
    /// Its executable is missing, and it was unused for `ORPHAN_UNUSED`.
    orphaned: bool,
}

/// What a world's manifest says of it, a key naming one recipe for good, and
/// whether its executable was missing. Read before the store is locked, so
/// a slow disk an executable is on holds no other process back.
pub(super) struct Described {
    family: String,
    exe: PathBuf,
    missing: bool,
}

/// Whether there is no executable at EXE, an absolute name. Any other error
/// (a permission, a dead mount) says nothing.
fn missing(exe: &Path) -> bool {
    exe.is_absolute() && host::symlink_metadata(exe).is_err_and(|e| e.kind() == ErrorKind::NotFound)
}

/// The worlds of WORLDS to delete, family by family (`plan_family`), each
/// keeping at most MOST beside those it must.
fn prune_plan<'a>(worlds: &'a [Stored], current: &str, now: u64, most: usize) -> Vec<&'a Stored> {
    let mut families = BTreeMap::<&str, Vec<&Stored>>::new();
    for world in worlds {
        families.entry(&world.family).or_default().push(world);
    }
    families.into_values().flat_map(|group| plan_family(group, current, now, most)).collect()
}

/// The worlds of WORLDS, one family's, to delete, CURRENT's kept: those a
/// builder or a restored process holds are kept too, the orphaned go, and
/// the others stay, most recently used first, while they were used within
/// `UNUSED` and the family stays within MOST worlds (`MOST_WORLDS` but for
/// a test's) and `MOST_BYTES` bytes. A manifest of what was not captured is
/// kept while it is within `UNUSED`, outside the bounds: forgotten, the
/// next launch would build its inputs again.
fn plan_family<'a>(mut others: Vec<&'a Stored>, current: &str, now: u64, most: usize) -> Vec<&'a Stored> {
    let (mut count, mut bytes) = (0, 0);
    others.retain(|world| {
        if world.key == current || world.busy {
            count += 1;
            bytes += world.bytes;
            return false;
        }
        world.orphaned || !world.uncaptured || now.saturating_sub(world.used) > UNUSED
    });
    others.sort_by(|a, b| b.used.cmp(&a.used).then_with(|| a.key.cmp(&b.key)));
    let mut delete = vec![];
    for world in others {
        if !world.orphaned && now.saturating_sub(world.used) <= UNUSED && count < most && bytes + world.bytes <= MOST_BYTES {
            count += 1;
            bytes += world.bytes;
        } else {
            delete.push(world);
        }
    }
    delete
}

/// Forget STORE's failure records: every world's transient failures and
/// manifests of what was not captured, so its next launch builds again. With EVERYTHING,
/// every world, the plans, the digest cache and the pinned table too,
/// leaving the marker and the store lock. Only a marked store is touched
/// (`checked_store`), and in it only regular files and real directories
/// with a store's names: no symlink is followed. How many it removed.
///
/// # Errors
/// Returns an I/O error if the store cannot be validated, locked, read or cleaned.
pub fn reset(store: &Path, everything: bool) -> std::io::Result<usize> {
    reset_in(store, everything, host::getenv("HOME").map(PathBuf::from).as_deref())
}

pub(super) fn reset_in(store: &Path, everything: bool, home: Option<&Path>) -> std::io::Result<usize> {
    let store = &store_path(store)?;
    if host::symlink_metadata(store).is_err() { return Ok(0) }
    checked_store(store, home)?;
    let _store = lock_store(store, host::Flock::Exclusive)?;
    let mut removed = 0;
    for entry in host::read_dir(store)? {
        let name = entry?.file_name();
        let Some((name, (_, suffix))) = name.to_str().and_then(|name| Some((name, world_file(name)?))) else { continue };
        let path = store.join(name);
        let uncaptured = || host::read_store_file(&path).ok()
            .and_then(|text| serde_json::from_str::<Json>(&text).ok())
            .is_some_and(|m| m["uncaptured"].as_array().is_some_and(|r| !r.is_empty()));
        if !regular(&path) || !(everything || suffix == "failed" || (suffix == "json" && uncaptured())) { continue }
        // Held until it is gone: a start that opened it before finds it deleted.
        let claim = if matches!(suffix, "lock" | "use") { lock_alone(&path) } else { Ok(None) };
        if claim.is_ok() {
            remove_listed(&path)?;
            removed += 1;
        }
    }
    if everything {
        removed += remove_matching(&store.join("ids"), identity_entry)?;
        let p = store.join("p");
        if real_dir(&p) {
            for name in ["cwd", "tmp", "bin"] {
                // HOST(thread): the world store's launcher side, which runs before any segment (romacs-vm-gui's main.rs, batch.rs)
                if real_dir(&p.join(name)) && host::remove_dir(p.join(name)).is_ok() {
                    removed += 1;
                }
            }
        }
        // A former init layer's plan was a digest and .json or .last.json.
        removed += remove_matching(&store.join("plans"), |name| matches!(world_file(name), Some((_, "json" | "last.json"))))?;
    }
    Ok(removed)
}

fn remove_matching(dir: &Path, matches: impl Fn(&str) -> bool) -> std::io::Result<usize> {
    if !real_dir(dir) { return Ok(0) }
    let mut removed = 0;
    for entry in host::read_dir(dir)? {
        let entry = entry?;
        if entry.file_name().to_str().is_some_and(&matches) && regular(&entry.path()) {
            remove_listed(&entry.path())?;
            removed += 1;
        }
    }
    Ok(removed)
}

/// Remove the store's file at PATH, which another process may have removed
/// since it was listed: a builder its failure record, a prune, which holds
/// no lock for them, the digest cache's.
fn remove_listed(path: &Path) -> std::io::Result<()> {
    // HOST(thread): the world store's launcher side, which runs before any segment (romacs-vm-gui's main.rs, batch.rs)
    match host::remove_file(path) {
        Err(error) if error.kind() != ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

/// The world lock or use file at PATH, locked alone; None when there is
/// none. An error when a process holds it, or may: it cannot be opened or
/// locked.
fn lock_alone(path: &Path) -> std::io::Result<Option<std::fs::File>> {
    // HOST(thread): the world store's launcher side, which runs before any segment (romacs-vm-gui's main.rs, batch.rs)
    let file = match host::open_store_file(path, host::StoreOpen::Write { create: false, truncate: false }) {
        Ok(file) => file,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error),
    };
    // HOST(thread): the world store's launcher side, which runs before any segment (romacs-vm-gui's main.rs, batch.rs)
    if host::lock(&file, host::Flock::TryExclusive)? { Ok(Some(file)) } else { Err(ErrorKind::WouldBlock.into()) }
}

/// Whether a process holds the world lock or use file at PATH, or may.
fn held(path: &Path) -> bool {
    lock_alone(path).is_err()
}

/// A world's lock or use file held alone while the world is deleted. It is
/// made where there was none, so a start meets it, and deleted last, still
/// held, with the world (GONE) or because it was made here.
struct Claim {
    path: PathBuf,
    made: bool,
    gone: bool,
    _file: std::fs::File,
}

impl Claim {
    /// The file at PATH; an error when a process holds it, or may.
    fn take(path: PathBuf) -> std::io::Result<Claim> {
        if let Some(file) = lock_alone(&path)? { return Ok(Claim { path, made: false, gone: false, _file: file }) }
        // HOST(thread): the world store's launcher side, which runs before any segment (romacs-vm-gui's main.rs, batch.rs)
        let file = host::open_store_file(&path, host::StoreOpen::Write { create: true, truncate: false })?;
        // HOST(thread): the world store's launcher side, which runs before any segment (romacs-vm-gui's main.rs, batch.rs)
        if !host::lock(&file, host::Flock::TryExclusive)? { return Err(ErrorKind::WouldBlock.into()) }
        Ok(Claim { path, made: true, gone: false, _file: file })
    }
}

impl Drop for Claim {
    fn drop(&mut self) {
        if self.made || self.gone {
            // HOST(thread): the world store's launcher side, which runs before any segment (romacs-vm-gui's main.rs, batch.rs)
            let _ = host::remove_file(&self.path);
        }
    }
}

/// When a file of stat META was last changed, in seconds since the epoch.
fn changed(meta: &std::fs::Metadata) -> u64 {
    meta.mtime().max(0).cast_unsigned()
}

type Files = BTreeMap<String, Vec<(String, std::fs::Metadata)>>;

impl World {
    /// Bound the store: delete the worlds `prune_plan` gives up, holding
    /// each one's locks while its files go, and the digest cache's entries
    /// for files no kept world or executable is, once they are a week old.
    /// The worlds deleted.
    ///
    /// # Errors
    /// Returns an I/O error if the store cannot be validated, locked, read or cleaned.
    pub fn prune(&self) -> std::io::Result<Vec<String>> {
        self.prune_in(host::getenv("HOME").map(PathBuf::from).as_deref(), false, MOST_WORLDS)
    }

    /// `prune` within this world's family only, and any orphaned world: what
    /// a batch builder bounds, so it never deletes a world a GUI could
    /// restore, however long unused.
    ///
    /// # Errors
    /// Returns an I/O error if the store cannot be validated, locked, read or cleaned.
    pub fn prune_family(&self) -> std::io::Result<Vec<String>> {
        self.prune_in(host::getenv("HOME").map(PathBuf::from).as_deref(), true, MOST_WORLDS)
    }

    /// `prune_family` keeping no world beside this one and those in use: a
    /// test executable's (`for_test`), whose others are of the executables
    /// it was before it was rebuilt, which no process can restore.
    ///
    /// # Errors
    ///
    /// When the store cannot be read or a world's files removed.
    pub fn prune_family_to_current(&self) -> std::io::Result<Vec<String>> {
        self.prune_in(host::getenv("HOME").map(PathBuf::from).as_deref(), true, 0)
    }

    pub(super) fn prune_in(&self, home: Option<&Path>, own_family: bool, most: usize) -> std::io::Result<Vec<String>> {
        checked_store(&self.store, home)?;
        self.prune_described(&self.described()?, own_family, most)
    }

    /// `prune_in` once the worlds are DESCRIBED. What to delete is settled
    /// without the store's lock, and each world looked at again under it.
    pub(super) fn prune_described(&self, described: &BTreeMap<String, Described>, own_family: bool, most: usize) -> std::io::Result<Vec<String>> {
        let files = self.world_files()?;
        let current = hex(&self.key);
        let mine = self.family(&current);
        let worlds: Vec<Stored> = files.iter().map(|(key, group)| self.stored(key, group, described.get(key)))
            .filter(|world| !own_family || world.orphaned || world.family == mine).collect();
        let mut deleted = vec![];
        for world in prune_plan(&worlds, &current, now_seconds(), most) {
            if self.delete_world(world, &files[&world.key], described.get(&world.key))? { deleted.push(world.key.clone()); }
        }
        self.prune_digest_cache(&files, &deleted)?;
        Ok(deleted)
    }

    /// Every world's files in the store, by key.
    fn world_files(&self) -> std::io::Result<Files> {
        let mut files = Files::new();
        for entry in host::read_dir(&self.store)? {
            let entry = entry?;
            let name = entry.file_name().to_string_lossy().into_owned();
            if let Some((key, _)) = world_file(&name) && let Ok(meta) = host::symlink_metadata(entry.path())
                && meta.file_type().is_file()
            {
                files.entry(key.to_owned()).or_default().push((name, meta));
            }
        }
        Ok(files)
    }

    /// Delete WORLD, of FILES, unless it was used or published since they
    /// were listed, or its executable, DESCRIBED, is there again. Whether it
    /// did: a world in use stays, and so does each one while another process
    /// holds the store's lock, which leaves it to the next prune.
    fn delete_world(&self, world: &Stored, files: &[(String, std::fs::Metadata)], described: Option<&Described>) -> std::io::Result<bool> {
        let _store = match lock_store(&self.store, host::Flock::TryExclusive) {
            Err(error) if error.kind() == ErrorKind::WouldBlock => return Ok(false),
            lock => lock?,
        };
        let file = |suffix: &str| self.store.join(format!("{}.{suffix}", world.key));
        // `use` first and, dropped in reverse, last: a start that finds the
        // lock taken then sees the world is being deleted, not built.
        let Ok(mut mark) = Claim::take(file("use")) else { return Ok(false) };
        pause_for_test("ROMACS_WORLD_TEST_PAUSE_DELETE");
        let Ok(mut lock) = Claim::take(file("lock")) else { return Ok(false) };
        pause_for_test("ROMACS_WORLD_TEST_PAUSE_DELETING");
        let used = ["json", "rwi", "use"].iter().filter(|&&suffix| suffix != "use" || !mark.made)
            .filter_map(|suffix| host::symlink_metadata(file(suffix)).ok()).map(|meta| changed(&meta)).max().unwrap_or(0);
        if used != world.used || (world.orphaned && !described.is_some_and(|world| missing(&world.exe))) { return Ok(false) }
        // The manifest first: what a deletion cut short leaves is no world.
        let suffix = |name: &str| world_file(name).map_or(String::new(), |(_, suffix)| suffix.to_owned());
        let mut names: Vec<&String> = files.iter().map(|(name, _)| name).filter(|name| !matches!(suffix(name).as_str(), "lock" | "use")).collect();
        names.sort_by_key(|name| suffix(name) != "json");
        for name in names {
            remove_listed(&self.store.join(name))?;
        }
        (lock.gone, mark.gone) = (true, true);
        Ok(true)
    }

    /// What each manifest in the store says of its world, by key.
    pub(super) fn described(&self) -> std::io::Result<BTreeMap<String, Described>> {
        let mut described = BTreeMap::new();
        for entry in host::read_dir(&self.store)? {
            let name = entry?.file_name().to_string_lossy().into_owned();
            let Some((key, "json")) = world_file(&name) else { continue };
            let Some(recipe) = self.manifest_recipe(key) else { continue };
            let exe = recipe.iter().find_map(|line| line.strip_prefix("exe ")).map(PathBuf::from).unwrap_or_default();
            described.insert(key.to_owned(), Described { family: family(recipe.iter().map(String::as_str)), missing: missing(&exe), exe });
        }
        Ok(described)
    }

    /// The world KEY, of FILES, as DESCRIBED; one published since that was
    /// read is described by its manifest now.
    fn stored(&self, key: &str, files: &[(String, std::fs::Metadata)], described: Option<&Described>) -> Stored {
        let (mut used, mut bytes) = (0, 0);
        let (mut manifest, mut image) = (false, false);
        for (name, meta) in files {
            bytes += meta.blocks() * 512;
            match name.rsplit_once('.') {
                Some((_, "json")) => manifest = true,
                Some((_, "rwi")) => image = true,
                Some((_, "use")) => {}
                _ => continue,
            }
            used = used.max(changed(meta));
        }
        Stored {
            key: key.to_owned(),
            family: described.map_or_else(|| self.family(key), |world| world.family.clone()),
            used,
            bytes,
            // This process's own is kept whoever holds it, and not probed:
            // it is the one another launch is most likely to lock now.
            busy: key != hex(&self.key) && ["lock", "use"].iter().any(|suffix| held(&self.store.join(format!("{key}.{suffix}")))),
            uncaptured: manifest && !image,
            orphaned: described.is_some_and(|world| world.missing) && now_seconds().saturating_sub(used) >= ORPHAN_UNUSED,
        }
    }

    /// Keep the executable's entry and each kept image's in the digest cache.
    fn prune_digest_cache(&self, files: &Files, deleted: &[String]) -> std::io::Result<()> {
        let deleted: HashSet<_> = deleted.iter().collect();
        let mut referenced = HashSet::new();
        referenced.extend(host::open_own_executable().and_then(|file| host::file_metadata(&file)).ok().map(|m| identity_name(&m)));
        for key in files.keys().filter(|k| !deleted.contains(k)) {
            referenced.extend(host::metadata(self.store.join(format!("{key}.rwi"))).ok().map(|m| identity_name(&m)));
        }
        if real_dir(&self.store.join("ids")) && let Ok(entries) = host::read_dir(self.store.join("ids")) {
            for entry in entries.flatten() {
                let name = entry.file_name().to_string_lossy().into_owned();
                let old = host::symlink_metadata(entry.path())
                    .is_ok_and(|m| m.file_type().is_file() && now_seconds().saturating_sub(changed(&m)) > UNUSED);
                if old && identity_entry(&name) && !referenced.contains(&name) {
                    remove_listed(&entry.path())?;
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stored(key: &str, days_ago: u64, mib: u64, busy: bool) -> Stored {
        Stored { key: key.repeat(64 / key.len()), family: String::new(), used: 100 * 86400 - days_ago * 86400, bytes: mib << 20, busy, uncaptured: false, orphaned: false }
    }

    fn plan(worlds: &[Stored], current: &str, now: u64, most: usize) -> Vec<String> {
        prune_plan(worlds, current, now, most).into_iter().map(|world| world.key.clone()).collect()
    }

    #[test]
    fn pruning_keeps_the_current_and_the_held_and_bounds_the_rest() {
        let now = 100 * 86400;
        let key = |k: &str| k.repeat(64 / k.len());
        // Unused for over a week: gone. Within it: the most recent kept, up
        // to three worlds in all.
        let worlds = [stored("a", 0, 300, false), stored("b", 1, 300, false), stored("c", 2, 300, false),
                      stored("d", 3, 300, false), stored("e", 8, 300, false)];
        assert_eq!(plan(&worlds, &key("a"), now, MOST_WORLDS), [key("d"), key("e")]);
        // The current world and held ones stay, whatever their age or the
        // cap; they count toward it.
        let worlds = [stored("a", 30, 300, false), stored("b", 20, 300, true), stored("c", 1, 300, false), stored("d", 0, 300, false)];
        assert_eq!(plan(&worlds, &key("a"), now, MOST_WORLDS), [key("c")]);
        // Four GiB at most: the older of two large worlds goes.
        let worlds = [stored("a", 0, 1024, false), stored("b", 1, 2048, false), stored("c", 2, 2048, false)];
        assert_eq!(plan(&worlds, &key("a"), now, MOST_WORLDS), [key("c")]);
        // Each family is bounded alone: three batch worlds beside three of
        // a GUI's, whichever family the current world is of.
        let batch = |k, days| Stored { family: "launch batch".into(), ..stored(k, days, 300, false) };
        let worlds = [stored("a", 0, 300, false), stored("b", 1, 300, false), stored("c", 2, 300, false),
                      batch("d", 0), batch("e", 1), batch("f", 2), batch("g", 3)];
        assert_eq!(plan(&worlds, &key("a"), now, MOST_WORLDS), [key("g")]);
        assert_eq!(plan(&worlds, &key("g"), now, MOST_WORLDS), [key("f")]);
        // What was not captured within a week stays beside three worlds and counts toward
        // nothing; an older one goes.
        let uncaptured = |k, days| Stored { uncaptured: true, ..stored(k, days, 1, false) };
        let worlds = [stored("a", 0, 300, false), stored("b", 1, 300, false), stored("c", 2, 300, false),
                      uncaptured("d", 0), uncaptured("e", 8)];
        assert_eq!(plan(&worlds, &key("a"), now, MOST_WORLDS), [key("e")]);
        // A test's family keeps none beside the current and the held
        // (`prune_family_to_current`), however recent.
        let worlds = [stored("a", 0, 300, false), stored("b", 0, 300, false), stored("c", 0, 300, true), uncaptured("d", 0)];
        assert_eq!(plan(&worlds, &key("a"), now, 0), [key("b")]);
        // Orphaned worlds go within every bound, captured or
        // not, but for the current and the held.
        let orphaned = |world| Stored { orphaned: true, ..world };
        let worlds = [orphaned(stored("a", 0, 1, false)), orphaned(stored("b", 0, 1, false)), orphaned(stored("c", 0, 1, true)),
                      orphaned(uncaptured("d", 0)), stored("e", 1, 1, false)];
        assert_eq!(plan(&worlds, &key("a"), now, MOST_WORLDS), [key("b"), key("d")]);
    }
}
