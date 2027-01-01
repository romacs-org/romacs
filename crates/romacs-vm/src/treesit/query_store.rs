//! The decisions of query analysis (`query::GrammarGraphs`) on disk:
//! `STORE/ENGINE/GRAMMAR`, a file of records for each bundled grammar.
//! ENGINE digests the query compiler's sources and the locked grammars, all
//! a decision depends on besides the text, so another build keeps the
//! decisions unless one of those changed.
//!
//! Records are appended whole, each with its checksum. A file that is full
//! or has a damaged record is removed, and its queries analysed again. A
//! failure to read or write costs an analysis, never a wrong answer. The
//! user's own grammars are not kept: nothing cheap identifies their tables.
use super::native::Language;
use crate::host;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

const ENGINE: &str = env!("ROMACS_QUERY_ENGINE");
/// The engines kept: this build's and a few others the user switches between.
const ENGINES: usize = 4;

static STORE: OnceLock<PathBuf> = OnceLock::new();

/// Keep what query analysis decides in the directory STORE, once per
/// process, before any VM compiles a query. A later call is ignored.
pub fn keep_query_decisions(store: PathBuf) {
    let _ = STORE.set(store);
}

/// LANGUAGE's file, for a bundled grammar in a process with a store. A
/// world build or a compile has none: what it reads would be an input of it.
fn file(language: &Language) -> Option<PathBuf> {
    let store = STORE.get().filter(|_| host::mode() == host::Mode::Off)?;
    let bundled = super::bundled_grammars().iter()
        .find(|grammar| Language::from_function(grammar.language).address() == language.address())?;
    Some(store.join(ENGINE).join(bundled.name))
}

/// The records kept for LANGUAGE.
pub(super) fn read(language: &Language) -> Vec<u8> {
    let mut bytes = Vec::new();
    // HOST(via lookup): reached from the store's entry
    if let Some(mut file) = file(language).and_then(|path| host::open_store_file(path, host::StoreOpen::Read).ok())
        && file.read_to_end(&mut bytes).is_err()
    {
        bytes.clear();
    }
    bytes
}

/// Add RECORDS to LANGUAGE's, in one write, so another process's fall
/// before or after them.
pub(super) fn append(language: &Language, records: &[u8]) {
    let Some(path) = file(language) else { return };
    let Some(engine) = path.parent() else { return };
    if !host::probe(host::Probe::IsDir, engine) {
        // HOST(via publish): reached from the store's entry
        if host::create_dir_all(engine).is_err() { return }
        prune(engine);
    }
    // HOST(via publish): reached from the store's entry
    if let Ok(mut file) = host::open_store_file(&path, host::StoreOpen::Append) {
        // HOST(escape): appends records to the query store's file
        let _ = file.write_all(records);
    }
}

/// Forget LANGUAGE's records.
pub(super) fn remove(language: &Language) {
    if let Some(path) = file(language) {
        // HOST(via prune): reached from the store's entry
        let _ = host::remove_file(path);
    }
}

/// Remove the engines beside CURRENT but the last made.
fn prune(current: &Path) {
    let engines = current.parent().and_then(|store| host::read_dir(store).ok()).into_iter().flatten().flatten();
    let mut others: Vec<_> = engines.map(|entry| entry.path())
        .filter(|path| path != current && path.file_name().is_some_and(|name| name.len() == ENGINE.len()))
        .filter_map(|path| Some((host::metadata(&path).ok()?.modified().ok()?, path)))
        .collect();
    others.sort();
    for (_, engine) in others.iter().rev().skip(ENGINES - 1) {
        for file in host::read_dir(engine).into_iter().flatten().flatten() {
            // HOST(via prune): reached from the store's entry
            let _ = host::remove_file(file.path());
        }
        // HOST(via prune): reached from the store's entry
        let _ = host::remove_dir(engine);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_engines_last_made_stay() {
        let store = std::env::temp_dir().join(format!("query-store-{}", std::process::id()));
        let engine = |digit: usize| store.join(digit.to_string().repeat(ENGINE.len()));
        for made in 0..6 {
            std::fs::create_dir_all(engine(made)).unwrap();
            std::fs::write(engine(made).join("c"), "").unwrap();
            let time = std::time::UNIX_EPOCH + std::time::Duration::from_secs(made as u64);
            std::fs::File::open(engine(made)).unwrap().set_modified(time).unwrap();
        }
        std::fs::create_dir(store.join("notes")).unwrap();
        // The current one is never removed, however old.
        prune(&engine(0));
        let left: Vec<_> = (0..6).filter(|&made| engine(made).is_dir()).collect();
        assert_eq!(left, [0, 3, 4, 5]);
        assert!(store.join("notes").is_dir(), "not an engine's");
        std::fs::remove_dir_all(&store).unwrap();
    }
}
