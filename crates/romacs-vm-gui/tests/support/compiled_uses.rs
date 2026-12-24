//! Which source files sessions ran compiled, by their compiled-Lisp store.
use std::path::Path;

/// How many loads ran compiled code from an artifact in STORE of the source
/// file whose path ends with SOURCE. An artifact alone does not say its file
/// compiled: a file refused, or whose compile failed, has one too, and loads
/// as source. Only a compiled one is noted in the use log.
pub fn uses(store: &Path, source: &str) -> usize {
    std::fs::read_dir(store).unwrap().flatten()
        .filter(|generation| generation.file_name().len() == 16)
        .filter_map(|generation| std::fs::read_to_string(generation.path().join("use.log")).ok())
        .map(|log| log.lines().filter(|line| line.ends_with(source)).count())
        .sum()
}
