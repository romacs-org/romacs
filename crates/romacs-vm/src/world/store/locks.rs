//! A world's own locks, `KEY.lock` and `KEY.use`, and what a start holds
//! while it runs on a world.
//!
//! They, not the store's, are what a start relies on. It locks the file it
//! opened, then asks whether that is still the file of that name. A `prune`
//! deletes a world only while it holds both alone, making the one that is
//! missing, and deletes the two last. So a start either holds a world no
//! prune can take, or finds the lock taken or its file gone.
use super::{BUILD_TIMEOUT, DELETING, Json, World, host, json};
use std::fs::File;
use std::path::Path;
use std::time::Duration;

/// How long a start tries for a lock that no one keeps: a prune takes a
/// world's locks for an instant to see whether they are held, and for as
/// long as the unlinks take when it deletes the world.
const PATIENCE: Duration = Duration::from_secs(1);
/// How often a start opens a file again that was deleted before it locked
/// it. Each time takes another deletion.
const REOPENED: usize = 100;

/// A usable world, opened: what a start restores.
pub(super) struct Opened {
    pub(super) image: File,
    pub(super) manifest: Json,
    /// `KEY.use`, locked shared. None when the store let no lock be taken
    /// (a full disk, another user's file): the world is as good, but
    /// nothing keeps `prune` from it.
    pub(super) held: Option<File>,
}

/// Whether FILE is still the one PATH names.
fn linked(file: &File, path: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    let identity = |meta: std::fs::Metadata| (meta.dev(), meta.ino());
    host::file_metadata(file).is_ok_and(|open| host::symlink_metadata(path).is_ok_and(|named| identity(named) == identity(open)))
}

/// The file at PATH, made if missing, locked as HOW, a `Try` kind: None
/// when a process holds it against that.
fn lock_linked(path: &Path, how: host::Flock) -> std::io::Result<Option<File>> {
    for _ in 0..REOPENED {
        // HOST(thread): the world store's launcher side, which runs before any segment (romacs-vm-gui's main.rs, batch.rs)
        let file = host::open_store_file(path, host::StoreOpen::Write { create: true, truncate: false })?;
        pause_for_test("ROMACS_WORLD_TEST_PAUSE_LOCK");
        // HOST(thread): the world store's launcher side, which runs before any segment (romacs-vm-gui's main.rs, batch.rs)
        if !host::lock(&file, how)? { return Ok(None) }
        if linked(&file, path) { return Ok(Some(file)) }
    }
    Ok(None)
}

/// `lock_linked`, tried again until PATIENCE has passed.
fn lock_within(patience: Duration, path: &Path, how: host::Flock) -> std::io::Result<Option<File>> {
    let deadline = host::monotonic() + patience;
    loop {
        let locked = lock_linked(path, how)?;
        if locked.is_some() || host::monotonic() >= deadline { return Ok(locked) }
        std::thread::sleep(Duration::from_millis(2));
    }
}

impl World {
    /// The world's lock, if no builder holds it.
    pub(super) fn try_lock(&self) -> std::io::Result<Option<File>> {
        lock_linked(&self.file(".lock"), host::Flock::TryExclusive)
    }

    /// The world's lock for a builder no launch handed it to.
    pub(super) fn builder_lock(&self) -> std::io::Result<Option<File>> {
        lock_within(PATIENCE, &self.file(".lock"), host::Flock::TryExclusive)
    }

    /// Wait for the builder holding the lock to end; why it is not waited
    /// for, otherwise. A prune may have taken the lock since it ended.
    pub(super) fn wait_unlocked(&self) -> Result<(), &'static str> {
        let deadline = host::monotonic() + BUILD_TIMEOUT;
        loop {
            match self.try_lock() {
                Ok(Some(_)) => return Ok(()),
                Ok(None) if self.being_deleted() => return Err(DELETING),
                Ok(None) if host::monotonic() < deadline => std::thread::sleep(Duration::from_millis(50)),
                _ => return Err("another builder still runs"),
            }
        }
    }

    /// `KEY.use` locked shared and stamped with the time: the world is in
    /// use, and was just now (`prune`). None while a process deletes it.
    pub(super) fn hold_use(&self) -> std::io::Result<Option<File>> {
        let held = lock_within(PATIENCE, &self.file(".use"), host::Flock::TryShared)?;
        if let Some(file) = &held {
            // HOST(escape): the usage marker's time, which pruning reads: metadata others see
            // HOST(thread): the world store's launcher side, which runs before any segment (romacs-vm-gui's main.rs, batch.rs)
            let _ = file.set_modified(host::clock());
        }
        Ok(held)
    }

    /// Whether a process deletes this world now: it holds `KEY.use` alone for
    /// PATIENCE, longer than a look at it takes. At once when none holds it.
    pub(super) fn being_deleted(&self) -> bool {
        let deadline = host::monotonic() + PATIENCE;
        while self.use_taken() {
            if host::monotonic() >= deadline { return true }
            std::thread::sleep(Duration::from_millis(2));
        }
        false
    }

    /// Whether a process holds `KEY.use` alone now. To ask is no use of the
    /// world: the file is neither made nor stamped.
    fn use_taken(&self) -> bool {
        // HOST(thread): the world store's launcher side, which runs before any segment (romacs-vm-gui's main.rs, batch.rs)
        host::open_store_file(self.file(".use"), host::StoreOpen::Write { create: false, truncate: false })
            // HOST(thread): the world store's launcher side, which runs before any segment (romacs-vm-gui's main.rs, batch.rs)
            .and_then(|file| host::lock(&file, host::Flock::TryShared)).is_ok_and(|free| !free)
    }

    /// The world held once it was found usable, IMAGE and MANIFEST open. The
    /// reason not to run on it otherwise: `deleting`, for which nothing is
    /// worth waiting, or `missing`, when it went, or was built again,
    /// between its opening and its lock.
    pub(super) fn hold(&self, (image, manifest): (File, Json)) -> Result<Opened, Json> {
        let held = match self.hold_use() {
            Ok(None) => return Err(json!({"deleting": DELETING})),
            Ok(held) => held,
            Err(_) => None,
        };
        if linked(&image, &self.file(".rwi")) {
            Ok(Opened { image, manifest, held })
        } else {
            Err(json!({"missing": "deleted or replaced while it was opened"}))
        }
    }
}

/// Shipped binaries never wait for the test driver.
#[cfg(not(feature = "test-hooks"))]
pub(super) fn pause_for_test(_: &str) {}

/// When the environment has PLACE=DIR, signal the test driver in `DIR/paused`
/// and wait for `DIR/resume`: between opening and locking a world's file
/// (`ROMACS_WORLD_TEST_PAUSE_LOCK`), between the two locks of a world to delete
/// (`ROMACS_WORLD_TEST_PAUSE_DELETE`), or once both are held
/// (`ROMACS_WORLD_TEST_PAUSE_DELETING`).
#[cfg(feature = "test-hooks")]
pub(super) fn pause_for_test(place: &str) {
    let Some(dir) = host::getenv(place).map(std::path::PathBuf::from) else { return };
    // HOST(thread): the world store's launcher side, which runs before any segment (romacs-vm-gui's main.rs, batch.rs)
    let _ = host::write_store_file(dir.join("paused"), b"");
    let deadline = host::monotonic() + Duration::from_mins(1);
    while !host::probe(host::Probe::Exists, dir.join("resume")) && host::monotonic() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::store::{FORMAT, directory::private_store, file_digest, hex};
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    fn world_at(name: &str) -> World {
        // A store refuses a symlink on its way, as macOS's /var is.
        let store = std::env::temp_dir().canonicalize().unwrap().join(format!("romacs-store-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&store);
        private_store(&store).unwrap();
        World { store, key: [0xaa; 32], recipe: vec![format!("consumer {name}")] }
    }

    /// Publish WORLD's image as BUILD makes it: another build, other bytes.
    fn publish_image(world: &World, build: usize) {
        world.publish(".rwi", &vec![b'x'; build + 1]).unwrap();
    }

    /// Publish WORLD as BUILD does: its image, then the manifest binding it.
    fn publish(world: &World, build: usize) {
        publish_image(world, build);
        let image = File::open(world.file(".rwi")).unwrap();
        let digest = hex(&file_digest(&world.store, &image, false).unwrap());
        world.publish(".json", json!({"format": FORMAT, "absent": {}, "recipe": world.recipe, "image": digest, "build": build}).to_string().as_bytes()).unwrap();
    }

    /// What a start holds and what the store has now, for a failure.
    fn seen(world: &World, opened: &Opened) -> String {
        let image = opened.image.metadata().map(|meta| meta.len());
        let now = [".rwi", ".json", ".use", ".lock"].map(|suffix| (suffix, std::fs::metadata(world.file(suffix)).map(|meta| meta.len())));
        format!("holds the manifest of build {}, an image of {image:?} bytes (build + 1); the store has {now:?}", opened.manifest["build"])
    }

    /// A build under the same key replaces the image before the manifest. A
    /// start that read the manifest of the last one refuses the new image
    /// unless its content is what that manifest binds, and then it is that
    /// build's world.
    #[test]
    fn a_manifest_opens_only_an_image_of_the_content_it_binds() {
        let world = world_at("paired");
        publish(&world, 1);
        let (first, manifest) = world.usable().unwrap();
        publish_image(&world, 2);
        assert!(world.checked_image(&manifest, true).unwrap_err().get("image").is_some());
        assert!(world.usable().unwrap_err().get("image").is_some());
        assert!(world.hold((first, manifest.clone())).err().unwrap().get("missing").is_some());
        publish_image(&world, 1);
        let same = world.checked_image(&manifest, true).unwrap();
        assert!(world.hold((same, manifest)).is_ok());
        let _ = std::fs::remove_dir_all(&world.store);
    }

    /// Starts and builders of one world beside a prune that deletes it
    /// whenever it can: a world a start holds is whole and stays so, and two
    /// builders never hold its lock at once.
    #[test]
    fn a_held_world_is_whole_and_built_by_one_whatever_a_prune_does() {
        let world = world_at("held");
        let pruner = World { key: [0xbb; 32], ..world.clone() };
        let (running, building) = (AtomicBool::new(true), AtomicBool::new(false));
        let (held, deleted, builds) = (AtomicUsize::new(0), AtomicUsize::new(0), AtomicUsize::new(0));
        // Until both met often enough, whatever the host's load.
        let started = std::time::Instant::now();
        let enough = || held.load(Ordering::Relaxed) >= 1000 && deleted.load(Ordering::Relaxed) >= 50;
        std::thread::scope(|scope| {
            let starts: Vec<_> = (0..3).map(|_| scope.spawn(|| while !enough() && started.elapsed() < Duration::from_mins(2) {
                match world.usable().and_then(|usable| world.hold(usable)) {
                    Ok(opened) => {
                        for _ in 0..3 {
                            assert!(linked(&opened.image, &world.file(".rwi")), "the image went: {}", seen(&world, &opened));
                            assert!(linked(opened.held.as_ref().unwrap(), &world.file(".use")), "the use file went: {}", seen(&world, &opened));
                            assert!(world.file(".json").exists(), "the manifest went: {}", seen(&world, &opened));
                            std::thread::yield_now();
                        }
                        held.fetch_add(1, Ordering::Relaxed);
                        drop(opened);
                        // Long enough for the prune to find it unheld.
                        std::thread::sleep(Duration::from_micros(500));
                    }
                    Err(_) => if let Some(lock) = world.try_lock().unwrap() {
                        assert!(!building.swap(true, Ordering::SeqCst), "two builders");
                        std::thread::sleep(Duration::from_micros(200));
                        if world.usable().is_err() { publish(&world, builds.fetch_add(1, Ordering::Relaxed)); }
                        building.store(false, Ordering::SeqCst);
                        drop(lock);
                    },
                }
            })).collect();
            scope.spawn(|| while running.load(Ordering::Relaxed) {
                deleted.fetch_add(pruner.prune_in(None, true, 0).unwrap().len(), Ordering::Relaxed);
                std::thread::sleep(Duration::from_millis(1));
            });
            let ended: Vec<_> = starts.into_iter().map(std::thread::ScopedJoinHandle::join).collect();
            running.store(false, Ordering::Relaxed);
            for start in ended { start.unwrap(); }
        });
        assert!(enough(), "{held:?} held, {deleted:?} deleted");
        let _ = std::fs::remove_dir_all(&world.store);
    }
}
