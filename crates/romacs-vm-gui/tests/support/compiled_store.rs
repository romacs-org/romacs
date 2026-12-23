//! A compiled-Lisp store as a first session leaves it, for tests of what
//! happens to a library of their own in one.
//!
//! A session over an empty store compiles every file its boot loads, some
//! sixty compile processes, and builds the compile world, before it reaches
//! the test's library. The first test process to ask makes one such store,
//! by such a session of this build's executable, and each test takes a copy
//! of its own (shared extents where the file system has them). A test of the
//! empty store itself (`compiled_lisp_own_verdict`, `compiled_lisp_install`)
//! does not use this.
//!
//! The store is kept in the target's test directory, named by the executable,
//! the Lisp it compiled and the environment compiles inherit. It is made
//! aside, checked and renamed into place, all under one lock, so a session
//! that fails or is killed publishes nothing and the next test makes it afresh.
use std::hash::{DefaultHasher, Hash, Hasher};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::Command;

/// The variables a compile inherits from the session that starts it
/// (src/batch.rs `COMPILE_INHERITS`), but `PATH`, which these tests set.
const INHERITED: [&str; 3] = ["ROMACS_RUNTIME_ROOT", "ROMACS_LISP_DIR", "LD_LIBRARY_PATH"];

/// Make STORE, which must not exist, a copy of the kept store. Where no world
/// image can be made nothing is compiled (src/batch.rs `worlds_unavailable`),
/// and STORE is left unmade.
pub fn seed(store: &Path) {
    if !romacs_vm::world::arena::images_possible() {
        return;
    }
    let kept = Path::new(env!("CARGO_TARGET_TMPDIR")).join("compiled-store");
    std::fs::create_dir_all(&kept).unwrap();
    let lock = std::fs::File::create(kept.join("lock")).unwrap();
    lock.lock().unwrap();
    let current = kept.join(key());
    if !current.is_dir() {
        // Another build's store, or what a killed maker left. A compile it
        // started may still write there: what stays goes the next time.
        for old in std::fs::read_dir(&kept).unwrap().flatten().filter(|entry| entry.path().is_dir()) {
            let _ = std::fs::remove_dir_all(old.path());
        }
        let new = kept.join(format!("new-{}", std::process::id()));
        std::fs::rename(make(&new), &current).unwrap();
        let _ = std::fs::remove_dir_all(&new);
    }
    assert!(!store.exists(), "{}: the test's store is made already", store.display());
    std::fs::create_dir_all(store.parent().unwrap()).unwrap();
    // macOS's cp clones with -c, falling back to a copy, as GNU's --reflink=auto does.
    let clone = if cfg!(target_os = "macos") { "-c" } else { "--reflink=auto" };
    let copied = Command::new("cp").args(["-a", clone]).arg(&current).arg(store).status().unwrap();
    assert!(copied.success(), "copying the kept compiled-Lisp store");
}

/// A session in the fresh directory ROOT over an empty store: that store,
/// once a second session has found all it loads in it. A compile that could
/// not publish (a full disk) fails no session, but would leave each test's
/// sessions to compile that file.
fn make(root: &Path) -> PathBuf {
    let (store, home) = (root.join("store"), root.join("home"));
    for dir in ["config", "cache", "tmp"] {
        std::fs::create_dir_all(home.join(dir)).unwrap();
    }
    // How many files the session took from the store, and what it said.
    let session = || {
        let output = Command::new(env!("CARGO_BIN_EXE_romacs-vm-gui"))
            .args(["-Q", "--batch", "--eval", "(princ (plist-get (romacs-compiled-lisp-stats) :taken))"])
            .env_clear().env("PATH", "/usr/bin:/bin").env("LANG", "C.UTF-8").env("HOME", &home).env("TMPDIR", home.join("tmp"))
            .env("XDG_CONFIG_HOME", home.join("config")).env("XDG_CACHE_HOME", home.join("cache"))
            .env("ROMACS_COMPILED_LISP", "on").env("ROMACS_COMPILED_LISP_STORE", &store)
            .env("ROMACS_COMPILED_LISP_TRACE", "1")
            .envs(INHERITED.iter().filter_map(|name| Some((name, std::env::var_os(name)?))))
            .output().unwrap();
        let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
        assert!(output.status.success(), "a session that fills the compiled-Lisp store: {stderr}");
        (String::from_utf8_lossy(&output.stdout).parse::<usize>().unwrap(), stderr)
    };
    session();
    let (taken, stderr) = session();
    assert!(taken > 0 && !stderr.contains("romacs-compiled-lisp: {\"compile\""),
            "the compiled-Lisp store was only partly filled (is the disk full?), so it is not kept: \
             a second session took {taken} files from it, and said: {stderr}");
    store
}

/// The kept store's name: what its artifacts and compile world hold for.
fn key() -> String {
    let mut hash = DefaultHasher::new();
    // The trees a session loads (src/startup/runtime.rs `lisp_dir_from`):
    // the ones its environment names, else the checkout's.
    let root = std::env::var_os("ROMACS_RUNTIME_ROOT")
        .map_or_else(|| Path::new(env!("CARGO_MANIFEST_DIR")).join("../.."), PathBuf::from);
    let trees = [root.join("lisp"), root.join("etc")].into_iter().chain(std::env::var_os("ROMACS_LISP_DIR").map(PathBuf::from));
    INHERITED.map(std::env::var_os).hash(&mut hash);
    hash_files(Path::new(env!("CARGO_BIN_EXE_romacs-vm-gui")), &mut hash);
    for tree in trees {
        hash_files(&tree, &mut hash);
    }
    format!("{:016x}", hash.finish())
}

/// Feed HASH the name, size, inode and times of PATH, or of each file under it.
fn hash_files(path: &Path, hash: &mut DefaultHasher) {
    if path.is_dir() {
        let mut entries: Vec<_> = std::fs::read_dir(path).unwrap().map(|entry| entry.unwrap().path()).collect();
        entries.sort();
        for entry in entries {
            hash_files(&entry, hash);
        }
    } else if let Ok(meta) = std::fs::metadata(path) {
        (path, meta.len(), meta.ino(), meta.mtime(), meta.mtime_nsec()).hash(hash);
    }
}
