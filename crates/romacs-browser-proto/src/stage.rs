//! Where a session finds libcef, and the directory it starts the helper in.
//!
//! Romacs ships no CEF. The session looks for a runtime in the directories
//! `romacs-browser-cef-path` lists, the first that holds one winning
//! ([`find`]). On Linux a runtime is either flat, `libcef.so` beside
//! `icudtl.dat` (Arch's `/usr/lib/cef`), or the CEF distribution's split
//! layout, `Release/` and `Resources/` (nixpkgs `cef-binary`, an unpacked
//! CDN tree). On macOS a runtime is a `Chromium Embedded Framework.framework`
//! bundle (either the framework directory itself, a directory containing it,
//! or an unpacked distribution root with `Release/`).
//!
//! On Linux libcef reads its data files (`icudtl.dat`, the V8 snapshot, the
//! `.pak` files, `locales/`) from the directory of the executable, which it
//! learns from `/proc/self/exe`. So the helper runs from a staged directory
//! ([`stage`]): a copy of the helper (a symlink would resolve back to where
//! it is installed), beside symlinks to every file of the runtime. The
//! helper links `libcef.so` by rpath `$ORIGIN`, so the staged symlink is the
//! library it loads.
//!
//! On macOS CEF requires a `.app` bundle with `Contents/MacOS/romacs-browser`,
//! a real `Contents/Frameworks/Chromium Embedded Framework.framework` tree
//! copied in place (macOS renderer sandboxes block `dlopen` through a symlink
//! pointing outside `Contents/Frameworks`), including
//! `Libraries/libcef_sandbox.dylib` and `Resources/`, and sibling helper
//! `.app` bundles (base plus suffixed GPU/Renderer/Plugin/Alerts variants)
//! holding copies of the helper binary and matching `Info.plist` files.
//! [`stage`] builds that bundle tree and returns its `Contents/MacOS`
//! directory, so `staged.join(HELPER)` still names the executable to launch.

pub mod darwin;

use std::hash::{Hash, Hasher};
use std::io;
use std::path::{Path, PathBuf};

/// The helper's file name, installed and staged.
pub const HELPER: &str = "romacs-browser";

/// A CEF runtime directory.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Runtime {
    /// `libcef.so` and `icudtl.dat` in one directory.
    Flat(PathBuf),
    /// The distribution's `Release/` (libraries, snapshots) and
    /// `Resources/` (`icudtl.dat`, `.pak` files, `locales/`).
    Split { release: PathBuf, resources: PathBuf },
    /// macOS `Chromium Embedded Framework.framework` bundle.
    Framework(PathBuf),
}

/// Whether a running library directory matches a search root, even after
/// the installation has moved. This must not touch the filesystem.
#[must_use]
pub fn matches_root(root: &Path, library: &Path) -> bool {
    let matches = |dir: &Path| dir == root || dir == root.join("Release");
    matches(library) || library.ends_with(darwin::FRAMEWORK) && library.parent().is_some_and(matches)
}

impl Runtime {
    /// The runtime in DIR, if DIR holds one.
    #[must_use]
    pub fn at(dir: &Path) -> Option<Self> {
        if cfg!(target_os = "macos") {
            darwin::framework_at(dir).map(Runtime::Framework).or_else(|| linux_at(dir))
        } else {
            linux_at(dir).or_else(|| darwin::framework_at(dir).map(Runtime::Framework))
        }
    }

    /// The directories whose entries make up a Linux staged runtime, in order:
    /// a name in a later one does not replace an earlier one's.
    fn linux_parts(&self) -> Vec<&Path> {
        match self {
            Runtime::Flat(dir) => vec![dir],
            Runtime::Split { release, resources } => vec![release, resources],
            Runtime::Framework(_) => Vec::new(),
        }
    }

    /// The directory that holds the CEF shared library (`libcef.so` on Linux,
    /// `Chromium Embedded Framework` inside the framework bundle on macOS).
    #[must_use]
    pub fn library_dir(&self) -> &Path {
        match self {
            Runtime::Flat(dir) | Runtime::Framework(dir) => dir,
            Runtime::Split { release, .. } => release,
        }
    }
}

fn linux_at(dir: &Path) -> Option<Runtime> {
    if dir.join("libcef.so").is_file() && dir.join("icudtl.dat").is_file() {
        return Some(Runtime::Flat(dir.to_path_buf()));
    }
    let (release, resources) = (dir.join("Release"), dir.join("Resources"));
    (release.join("libcef.so").is_file() && resources.join("icudtl.dat").is_file())
        .then_some(Runtime::Split { release, resources })
}

/// The runtimes in DIRS, in order. A directory that holds none is skipped;
/// the session tries each until a helper starts in one.
#[must_use]
pub fn find(dirs: &[PathBuf]) -> Vec<Runtime> { dirs.iter().filter_map(|dir| Runtime::at(dir)).collect() }

/// The staged directory for RUNTIME and the helper at HELPER, under ROOT,
/// made if it is not there yet; the helper to execute is `romacs-browser`
/// in it. One per runtime and helper build: the name changes when either
/// does.
///
/// For Linux runtimes this is `<root>/<hash>` containing `romacs-browser`.
/// For macOS [`Runtime::Framework`] runtimes this is
/// `<root>/<hash>/romacs-browser.app/Contents/MacOS`, with a copied
/// `../Frameworks/Chromium Embedded Framework.framework` and the suffixed
/// helper bundles beside it.
///
/// # Errors
/// ROOT cannot be written, HELPER or the runtime cannot be read, or a macOS
/// framework contains an escaping symlink or unsupported entry.
pub fn stage(runtime: &Runtime, helper: &Path, root: &Path) -> io::Result<PathBuf> {
    // The partial directory is one per call: two services in a process
    // (tests) may stage the same runtime at once.
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let dir = root.join(key(runtime, helper)?);
    let target = staged_dir(runtime, &dir);
    if target.join(HELPER).is_file() {
        return Ok(target);
    }
    std::fs::create_dir_all(root)?;
    let call = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let partial = root.join(format!(".partial-{}-{call}", std::process::id()));
    if partial.exists() {
        std::fs::remove_dir_all(&partial)?;
    }
    std::fs::create_dir(&partial)?;
    if let Err(error) = populate(runtime, helper, &partial) {
        let _ = std::fs::remove_dir_all(&partial);
        return Err(error);
    }
    match std::fs::rename(&partial, &dir) {
        Ok(()) => Ok(target),
        // Another session staged the same directory first: use theirs.
        Err(_) if target.join(HELPER).is_file() => {
            std::fs::remove_dir_all(&partial)?;
            Ok(target)
        }
        Err(error) => {
            let _ = std::fs::remove_dir_all(&partial);
            Err(error)
        }
    }
}

fn staged_dir(runtime: &Runtime, dir: &Path) -> PathBuf {
    match runtime {
        Runtime::Flat(_) | Runtime::Split { .. } => dir.to_path_buf(),
        Runtime::Framework(_) => darwin::staged_macos_dir(dir),
    }
}

fn populate(runtime: &Runtime, helper: &Path, partial: &Path) -> io::Result<()> {
    match runtime {
        Runtime::Flat(_) | Runtime::Split { .. } => stage_linux(runtime, helper, partial),
        Runtime::Framework(framework) => darwin::stage_bundle(framework, helper, partial),
    }
}

fn stage_linux(runtime: &Runtime, helper: &Path, partial: &Path) -> io::Result<()> {
    for part in runtime.linux_parts() {
        for entry in std::fs::read_dir(part)? {
            let entry = entry?;
            let link = partial.join(entry.file_name());
            if entry.file_name() != HELPER && link.symlink_metadata().is_err() {
                std::os::unix::fs::symlink(entry.path(), link)?;
            }
        }
    }
    copy_helper(helper, &partial.join(HELPER))
}

/// A name for RUNTIME with HELPER, hashed from runtime metadata and the
/// helper's metadata (never reading runtime file bytes).
fn key(runtime: &Runtime, helper: &Path) -> io::Result<String> {
    let mut hasher = std::hash::DefaultHasher::new();
    match runtime {
        Runtime::Flat(_) | Runtime::Split { .. } => {
            for part in runtime.linux_parts() {
                hash_dir(part, &mut hasher)?;
            }
        }
        Runtime::Framework(framework) => darwin::hash_framework(framework, &mut hasher)?,
    }
    hash_meta(&std::fs::metadata(helper)?, &mut hasher)?;
    Ok(format!("{:016x}", hasher.finish()))
}

fn hash_dir(dir: &Path, hasher: &mut impl Hasher) -> io::Result<()> {
    dir.hash(hasher);
    std::fs::metadata(dir)?.modified()?.hash(hasher);
    let mut names = std::fs::read_dir(dir)?
        .map(|entry| entry.map(|entry| entry.file_name()))
        .collect::<io::Result<Vec<_>>>()?;
    names.sort();
    names.hash(hasher);
    Ok(())
}

fn hash_meta(meta: &std::fs::Metadata, hasher: &mut impl Hasher) -> io::Result<()> {
    use std::os::unix::fs::MetadataExt;
    meta.len().hash(hasher);
    meta.modified()?.hash(hasher);
    meta.ino().hash(hasher);
    meta.mode().hash(hasher);
    Ok(())
}

/// Copy the helper: a reflink where the file system has them, else bytes.
#[cfg(target_os = "linux")]
fn copy_helper(from: &Path, to: &Path) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let source = std::fs::File::open(from)?;
    let target = std::fs::OpenOptions::new().write(true).create_new(true).open(to)?;
    if rustix::fs::ioctl_ficlone(&target, &source).is_err() {
        std::io::copy(&mut &source, &mut &target)?;
    }
    target.set_permissions(std::fs::Permissions::from_mode(0o755))
}

/// Copy the helper: the standard library's copy clones on APFS
/// (`fclonefileat`) and copies bytes elsewhere. TO is in a partial
/// directory made for this call, so nothing is there to overwrite.
#[cfg(not(target_os = "linux"))]
fn copy_helper(from: &Path, to: &Path) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    std::fs::copy(from, to)?;
    std::fs::set_permissions(to, std::fs::Permissions::from_mode(0o755))
}

#[cfg(test)]
mod tests;
