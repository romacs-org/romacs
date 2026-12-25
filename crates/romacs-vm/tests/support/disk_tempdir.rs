//! Scratch directories for heavy artifacts: world images, compiled-Lisp
//! stores and copies of the Lisp tree, which would fill a `/tmp` in memory.
//! A copy of the build's own files there shares their extents where the file
//! system can.
//!
//! They lie outside the checkout, whose .dir-locals.el a compile's
//! `normal-mode` would read for every file below it: in the target's test
//! directory where the target is elsewhere, as a gate's is, else in the
//! user's cache, else in `TMPDIR`.
//!
//! Their paths are long. A test that binds a Unix socket in its directory
//! uses `fast_tempdir.rs`.
use std::path::{Path, PathBuf};

/// A fresh private directory, named by its true name since a world store
/// refuses a symlink on its way, and removed when dropped.
pub(crate) fn disk_tempdir(prefix: &str) -> tempfile::TempDir {
    let checkout = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..").canonicalize().unwrap();
    let target = Path::new(env!("CARGO_TARGET_TMPDIR")).join("scratch");
    let cache = std::env::var_os("XDG_CACHE_HOME").map(PathBuf::from)
        .or_else(|| std::env::home_dir().map(|home| home.join(".cache")))
        .map(|cache| cache.join("romacs-test-tmp"));
    [Some(target), cache, Some(std::env::temp_dir())].into_iter().flatten()
        .find_map(|base| fresh_outside(&checkout, &base, prefix))
        .unwrap_or_else(|| panic!("no directory outside {} to write in: set TMPDIR elsewhere", checkout.display()))
}

/// A fresh directory in BASE, made if need be, or none when BASE is inside
/// CHECKOUT or cannot be written.
fn fresh_outside(checkout: &Path, base: &Path, prefix: &str) -> Option<tempfile::TempDir> {
    // Judged by what exists of BASE, so that nothing is made in the checkout.
    let existing = base.ancestors().find_map(|dir| dir.canonicalize().ok())?;
    if !base.is_absolute() || existing.starts_with(checkout) {
        return None;
    }
    std::fs::create_dir_all(base).ok()?;
    tempfile::Builder::new().prefix(prefix).tempdir_in(base.canonicalize().ok()?).ok()
}
