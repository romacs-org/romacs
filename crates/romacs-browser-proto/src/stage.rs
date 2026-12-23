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

use std::fs::File;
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

/// What a stage's directory name starts with. Older builds named one by its
/// hash alone and hold no lease on it, so [`sweep`] leaves those.
const STAGED: &str = "stage-";
/// The one stage being made, and the damaged one it replaces, under the
/// root's lock.
const PARTIAL: &str = ".staging";
const RETIRED: &str = ".retired";

/// What the name of a stage's lease file adds to the stage's. The lease is
/// beside the stage, not in it: a repair replaces the directory, and a lock
/// on the old one would then protect nothing.
const LEASE: &str = ".lease";

/// A staged helper's directory, leased: while this lives, no session's
/// [`stage`] removes the directory, so it lives as long as the helper.
#[derive(Debug)]
pub struct Staged {
    dir: PathBuf,
    /// A shared lock on the stage's lease file, which the kernel drops with
    /// the session.
    _lease: File,
}

impl std::ops::Deref for Staged {
    type Target = Path;

    fn deref(&self) -> &Path { &self.dir }
}

/// The staged directory for RUNTIME and the helper at HELPER, under ROOT;
/// the helper to execute is `romacs-browser` in it. One per runtime and
/// helper build: the name changes when either does. It is made if it is
/// not there, and again if anything of it is missing or cut short (macOS
/// empties its temporary directories file by file). The stages of other
/// builds that no session leases go.
///
/// For Linux runtimes this is `<root>/stage-<hash>` containing
/// `romacs-browser`. For macOS [`Runtime::Framework`] runtimes this is
/// `<root>/stage-<hash>/romacs-browser.app/Contents/MacOS`, with a copied
/// `../Frameworks/Chromium Embedded Framework.framework` and the suffixed
/// helper bundles beside it.
///
/// # Errors
/// ROOT cannot be written or locked, HELPER or the runtime cannot be read,
/// or a macOS framework contains an escaping symlink or unsupported entry.
pub fn stage(runtime: &Runtime, helper: &Path, root: &Path) -> io::Result<Staged> {
    let name = format!("{STAGED}{}", key(runtime, helper)?);
    std::fs::create_dir_all(root)?;
    // One stager or sweeper at a time, in any process: this lock ends with ROOT's handle.
    let locked = File::open(root)?;
    locked.lock()?;
    let dir = root.join(&name);
    if !intact(runtime, helper, &dir)? {
        make(runtime, helper, root, &dir)?;
    }
    let lease = lease(root, &name)?;
    lease.lock_shared()?;
    sweep(root, &name);
    Ok(Staged { dir: staged_dir(runtime, &dir), _lease: lease })
}

/// The lease file of the stage NAME under the locked ROOT.
fn lease(root: &Path, name: &str) -> io::Result<File> {
    File::options().create(true).append(true).open(root.join(format!("{name}{LEASE}")))
}

/// Make the stage DIR under the locked ROOT, in place of a damaged one. A
/// helper still running on the damaged one keeps the files it has open,
/// and finds the new ones by name.
fn make(runtime: &Runtime, helper: &Path, root: &Path, dir: &Path) -> io::Result<()> {
    let (partial, retired) = (root.join(PARTIAL), root.join(RETIRED));
    remove(&partial)?;
    remove(&retired)?;
    std::fs::create_dir(&partial)?;
    let made = populate(runtime, helper, &partial).and_then(|()| {
        if dir.exists() {
            std::fs::rename(dir, &retired)?;
        }
        std::fs::rename(&partial, dir)
    });
    if made.is_err() {
        let _ = remove(&partial);
    }
    let _ = remove(&retired);
    made
}

/// Remove the directory DIR, if it is there.
fn remove(dir: &Path) -> io::Result<()> {
    match std::fs::remove_dir_all(dir) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

/// Remove what the locked ROOT holds of stages no session leases, but KEEP:
/// a framework's copy is some 300 MB. Best effort; the next stage tries again.
fn sweep(root: &Path, keep: &str) {
    // By a stage or by its lease alone, whichever an interrupted call left.
    let names: std::collections::BTreeSet<String> = std::fs::read_dir(root).into_iter().flatten().flatten()
        .filter_map(|entry| entry.file_name().into_string().ok())
        .map(|name| name.strip_suffix(LEASE).map_or_else(|| name.clone(), str::to_owned))
        .filter(|name| name.starts_with(STAGED) && name != keep).collect();
    for name in names {
        if lease(root, &name).is_ok_and(|lease| lease.try_lock().is_ok()) && remove(&root.join(&name)).is_ok() {
            // No one waits for this lease: that takes ROOT's lock.
            let _ = std::fs::remove_file(root.join(format!("{name}{LEASE}")));
        }
    }
}

/// Whether DIR holds everything [`populate`] puts there, by the entries'
/// metadata: no file's bytes are read.
fn intact(runtime: &Runtime, helper: &Path, dir: &Path) -> io::Result<bool> {
    match runtime {
        Runtime::Flat(_) | Runtime::Split { .. } => {
            for part in runtime.linux_parts() {
                for entry in std::fs::read_dir(part)? {
                    if dir.join(entry?.file_name()).symlink_metadata().is_err() {
                        return Ok(false);
                    }
                }
            }
            same_length(helper, &dir.join(HELPER))
        }
        Runtime::Framework(framework) => darwin::intact(framework, helper, dir),
    }
}

/// Whether COPY is a file as long as the file at SOURCE.
fn same_length(source: &Path, copy: &Path) -> io::Result<bool> {
    let expected = std::fs::metadata(source)?.len();
    Ok(copy.symlink_metadata().is_ok_and(|meta| meta.is_file() && meta.len() == expected))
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
