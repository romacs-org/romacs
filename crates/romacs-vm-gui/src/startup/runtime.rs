//! Locate the runtime tree and assemble its Lisp search paths.
use crate::lisp_layout;

/// The Lisp tree for this process; see [`lisp_dir_from`].
pub fn lisp_dir() -> std::path::PathBuf {
    let (dir, ignored) = lisp_dir_from(std::env::var_os("ROMACS_LISP_DIR"), romacs_vm::host::runtime_root, is_lisp_tree);
    if let Some(ignored) = ignored {
        eprintln!("romacs: ROMACS_LISP_DIR {} holds no Lisp tree; using {}", ignored.display(), dir.display());
    }
    dir
}

/// Whether DIR is a runtime tree's Lisp directory: it holds the layout
/// (`bundled.json`) and its true name is `lisp`, by which the layout's paths
/// name it from the directory around it ([`runtime_of`]).
pub(super) fn is_lisp_tree(dir: &std::path::Path) -> bool {
    dir.join("bundled.json").is_file()
        && dir.canonicalize().is_ok_and(|dir| dir.file_name().is_some_and(|name| name == "lisp"))
}

/// `ROMACS_LISP_DIR` when `IS_LISP_TREE` says it holds a Lisp tree, else the
/// runtime tree's `lisp/` (`romacs_vm::host::runtime_root`), with the
/// override it ignored: one left from another build's layout (a tree
/// that layout had, gone) must not end the start.
pub(super) fn lisp_dir_from(lisp_dir: Option<std::ffi::OsString>, runtime_root: impl FnOnce() -> std::path::PathBuf,
                 is_lisp_tree: impl Fn(&std::path::Path) -> bool) -> (std::path::PathBuf, Option<std::path::PathBuf>) {
    match lisp_dir.map(std::path::PathBuf::from) {
        Some(dir) if is_lisp_tree(&dir) => (dir, None),
        other => (runtime_root().join("lisp"), other),
    }
}

/// Romacs's per-user cache, `$XDG_CACHE_HOME/romacs`, or `~/.cache/romacs`
/// (the XDG base directory default), from GET: where worlds and the icon
/// font file go. None without an absolute directory to put it in; a
/// relative `XDG_CACHE_HOME` is invalid and ignored.
#[must_use]
pub fn cache_dir(get: impl Fn(&str) -> Option<std::ffi::OsString>) -> Option<std::path::PathBuf> {
    let cache = get("XDG_CACHE_HOME").map(std::path::PathBuf::from).filter(|p| p.is_absolute())
        .or_else(|| get("HOME").map(std::path::PathBuf::from).filter(|p| p.is_absolute()).map(|h| h.join(".cache")))?;
    Some(cache.join("romacs"))
}

/// The runtime tree around the Lisp directory `dir` (`<root>/lisp`): the
/// checkout or an installed `share/romacs`, which lisp/bundled.json's paths
/// are relative to.
#[must_use]
pub fn runtime_of(dir: &std::path::Path) -> Option<&std::path::Path> {
    dir.parent()
}

/// The library of the GNU-loadup chain `--loadup` shares with the batch
/// package runner.
pub const LOADUP_BOOTSTRAP: &str = "romacs-loadup-bootstrap";

/// [`LOADUP_BOOTSTRAP`] in the runtime tree of the Lisp directory `dir`, whose
/// [`bundled_load_path`] is `own`.
///
/// # Errors
/// When `own` has no such library.
pub fn loadup_bootstrap(dir: &std::path::Path, own: &[std::path::PathBuf]) -> Result<std::path::PathBuf, String> {
    lisp_layout::locate(own, LOADUP_BOOTSTRAP)
        .ok_or_else(|| format!("{}: no {LOADUP_BOOTSTRAP} on its load path", dir.display()))
}

/// The library that defines the bundled packages' autoloads as it loads, by
/// scanning their directories, in the runtime tree of `dir`, when present.
///
/// # Errors
/// Returns an error if the layout cannot be read or lacks an autoloads path.
pub fn bundled_autoloads(dir: &std::path::Path) -> Result<Option<std::path::PathBuf>, String> {
    let file = lisp_layout::bundled_layout(dir)?["autoloads"].as_str().ok_or("lisp/bundled.json: no autoloads path")?.to_owned();
    Ok(runtime_of(dir).map(|runtime| runtime.join(file)).filter(|path| path.is_file()))
}

/// The session's load-path for the Lisp directory `dir`
/// ([`lisp_layout::own_load_path`]): `dir`, the directories its layout
/// declares, then each package. The VM's own Lisp (lisp/vm/), which the VM
/// reads itself, is in no directory of it.
///
/// # Errors
/// Returns an error if the layout or the package directory cannot be read.
pub fn bundled_load_path(dir: &std::path::Path) -> Result<Vec<std::path::PathBuf>, String> {
    lisp_layout::own_load_path(dir)
}

/// Recipe line naming the Lisp tree's subdirectory set, so deleting or
/// restoring a directory (e.g. `DIR`) changes the world key
/// instead of reusing a world built with a stale `load-path`.
#[must_use]
pub fn lisp_subdirs_recipe(dir: &std::path::Path) -> String {
    let root = dir.canonicalize().unwrap_or_else(|_| dir.to_path_buf());
    let mut names: Vec<String> = Vec::new();
    if let Ok(entries) = std::fs::read_dir(&root) {
        for entry in entries.flatten() {
            if entry.path().is_dir() {
                names.push(entry.file_name().to_string_lossy().into_owned());
            }
        }
    }
    for path in bundled_load_path(&root).unwrap_or_default() {
        if let Ok(rel) = path.strip_prefix(&root) && !rel.as_os_str().is_empty() {
            names.push(rel.to_string_lossy().into_owned());
        }
    }
    names.sort();
    names.dedup();
    format!("lisp-subdirs {}", serde_json::to_string(&names).unwrap_or_default())
}

/// One canonical directory for loadup and for finding the runtime around it:
/// `.` or a symlinked lisp/ must not pick a different sibling.
///
/// # Errors
/// Returns an error if the host cannot resolve the directory.
pub fn lisp_root(dir: &std::path::Path) -> Result<std::path::PathBuf, String> {
    romacs_vm::host::canonicalize(dir).map_err(|e| format!("Lisp directory {}: {e}", dir.display()))
}
