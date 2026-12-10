//! The workspace files `ROMACS_BUILD_ID` hashes (build.rs), found from the
//! workspace's root alone: no environment, no output, so a test can compute
//! them for a workspace of its own (`tests/build_id_inputs.rs`).
//!
//! They are every file under `crates/` but tests, harnesses, fixtures,
//! benches, examples and notes; every file a source compiles in with
//! `include_str!` or `include_bytes!`; every workspace file or directory a
//! build script names by a literal path (`etc/rgb.txt`, the icon font's
//! `../../assets/icons`), a directory with every file under it; and
//! `Cargo.lock` and the root `Cargo.toml`.
use std::fs;
use std::path::{Path, PathBuf};

/// What the id hashes, each file by its name relative to the workspace, in
/// order; and the directories whose new files must rerun the build script,
/// as Cargo watches a directory's whole tree.
pub struct Sources {
    pub files: Vec<(String, PathBuf)>,
    pub watched: Vec<PathBuf>,
}

/// Whether PATH (relative to the workspace) is no input of the executable.
fn skipped(path: &Path) -> bool {
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    path.components().any(|c| {
        matches!(c.as_os_str().to_str(), Some("tests" | "harness" | "fixtures" | "benches" | "examples" | "target"))
    }) || name.ends_with("_tests.rs")
        || name.ends_with("_test.rs")
        || name == "tests.rs"
        || path.extension().is_some_and(|e| e == "md")
}

/// The files under DIR, relative to WORKSPACE, in sorted order, but those
/// [`skipped`]; and each crate's `src`, into WATCHED: a file added there (a
/// new primitive module) changes the id.
fn walk(workspace: &Path, dir: &Path, out: &mut Vec<PathBuf>, watched: &mut Vec<PathBuf>) -> Result<(), String> {
    let entries = fs::read_dir(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let mut paths = entries.map(|e| e.map(|e| e.path())).collect::<Result<Vec<_>, _>>().map_err(|e| format!("{}: {e}", dir.display()))?;
    paths.sort();
    for path in paths {
        let Ok(relative) = path.strip_prefix(workspace) else { continue };
        if skipped(relative) {
            continue;
        }
        if path.is_dir() {
            if path.file_name().is_some_and(|n| n == "src") {
                watched.push(path.clone());
            }
            walk(workspace, &path, out, watched)?;
        } else {
            out.push(relative.to_path_buf());
        }
    }
    Ok(())
}

/// The files SOURCE (a Rust file under WORKSPACE) compiles in with
/// `include_str!` or `include_bytes!` and a literal path: inputs of the
/// executable wherever they lie (`lisp/` among them).
fn included(workspace: &Path, source: &Path, out: &mut Vec<PathBuf>) {
    let path = workspace.join(source);
    let (Ok(text), Some(directory)) = (fs::read_to_string(&path), path.parent()) else { return };
    for marker in ["include_str!(\"", "include_bytes!(\""] {
        for (at, _) in text.match_indices(marker) {
            let rest = &text[at + marker.len()..];
            let Some(end) = rest.find('"') else { continue };
            if let Ok(target) = directory.join(&rest[..end]).canonicalize()
                && let Ok(relative) = target.strip_prefix(workspace)
                && target.is_file()
            {
                out.push(relative.to_path_buf());
            }
        }
    }
}

/// The workspace files a build script SOURCE names by a literal path, from
/// the workspace's root (`etc/rgb.txt`) or from its package, as Cargo reads
/// a `rerun-if-changed` path (`../../assets/icons`), into FILES; and the
/// directories, into DIRECTORIES: what it generates code from. A directory
/// under `crates/` is walked already, and the workspace itself is none.
fn named_by_build_script(workspace: &Path, source: &Path, files: &mut Vec<PathBuf>, directories: &mut Vec<PathBuf>) {
    let path = workspace.join(source);
    let (Ok(text), Some(package)) = (fs::read_to_string(&path), path.parent()) else { return };
    for literal in text.split('"').skip(1).step_by(2).filter(|literal| !literal.is_empty()) {
        for base in [workspace, package] {
            let Ok(target) = base.join(literal).canonicalize() else { continue };
            let Ok(relative) = target.strip_prefix(workspace) else { continue };
            if target.is_file() {
                files.push(relative.to_path_buf());
            } else if target.is_dir() && !relative.as_os_str().is_empty() && !relative.starts_with("crates") && !skipped(relative) {
                directories.push(relative.to_path_buf());
            }
        }
    }
}

/// What `ROMACS_BUILD_ID` hashes of WORKSPACE (canonical).
///
/// # Errors
/// A directory it cannot list.
pub fn sources(workspace: &Path) -> Result<Sources, String> {
    let (mut inputs, mut watched, mut directories) = (Vec::new(), Vec::new(), Vec::new());
    walk(workspace, &workspace.join("crates"), &mut inputs, &mut watched)?;
    let mut extra = Vec::new();
    for source in inputs.iter().filter(|p| p.extension().is_some_and(|e| e == "rs")) {
        included(workspace, source, &mut extra);
        if source.file_name().is_some_and(|n| n == "build.rs") {
            named_by_build_script(workspace, source, &mut extra, &mut directories);
        }
    }
    directories.sort();
    directories.dedup();
    for directory in directories {
        let directory = workspace.join(directory);
        walk(workspace, &directory, &mut extra, &mut watched)?;
        watched.push(directory);
    }
    inputs.extend(extra);
    inputs.sort();
    inputs.dedup();
    inputs.extend([PathBuf::from("Cargo.lock"), PathBuf::from("Cargo.toml")]);
    let files = inputs.into_iter().map(|relative| (relative.to_string_lossy().into_owned(), workspace.join(relative))).collect();
    Ok(Sources { files, watched })
}

/// Feed SOURCES' names and contents to SINK, in order: what the id hashes
/// of the workspace.
///
/// # Errors
/// A file it cannot read.
pub fn feed(sources: &Sources, sink: &mut dyn FnMut(&[u8])) -> Result<(), String> {
    for (name, path) in &sources.files {
        let bytes = fs::read(path).map_err(|e| format!("{}: {e}", path.display()))?;
        sink(name.as_bytes());
        sink(&[0]);
        sink(&(bytes.len() as u64).to_le_bytes());
        sink(&bytes);
    }
    Ok(())
}
