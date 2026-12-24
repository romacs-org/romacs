//! The files a runtime tree's compile compiles, counted without it, for tests
//! that hold `--compile-lisp-tree` to reaching each of them.
use std::collections::HashSet;
use std::path::{Path, PathBuf};

/// Of the runtime tree ROOT: lisp/'s and the installation's themes.
pub fn inventory(root: &Path) -> HashSet<PathBuf> {
    let mut found = HashSet::new();
    lisp_files(&root.join("lisp"), &mut found);
    lisp_files(&root.join("etc/themes"), &mut found);
    found
}

/// The `.el` files under DIR, by their true names, as the tree's compile
/// walks it: names starting with a dot left out, at every level.
fn lisp_files(dir: &Path, found: &mut HashSet<PathBuf>) {
    for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        let (path, name) = (entry.path(), entry.file_name());
        if name.to_string_lossy().starts_with('.') {
            continue;
        }
        if path.is_dir() {
            lisp_files(&path, found);
        } else if path.extension().is_some_and(|e| e == "el") {
            found.insert(path.canonicalize().unwrap());
        }
    }
}
