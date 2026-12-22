//! Session names from one listing of the state root, for a start that asks
//! before the index is read.
use super::{Stop, dir_names, open_root, rel_path, statx_exists, stopped};
use std::collections::{BTreeSet, HashSet};
use std::io;
use std::path::Path;

/// Prefixes to match names against. A name costs one lookup for each
/// distinct length, however many prefixes there are.
pub struct Prefixes {
    lengths: BTreeSet<usize>,
    texts: HashSet<String>,
}

impl Prefixes {
    #[must_use]
    pub fn new(texts: Vec<String>) -> Self {
        Self { lengths: texts.iter().map(String::len).collect(), texts: texts.into_iter().collect() }
    }

    fn matches(&self, name: &str) -> bool {
        self.lengths.iter().any(|&len| name.get(..len).is_some_and(|head| self.texts.contains(head)))
    }

    /// The prefixes themselves, each a range of an ordered index.
    pub(super) fn texts(&self) -> impl Iterator<Item = &str> {
        self.texts.iter().map(String::as_str)
    }
}

/// The session names a query keeps.
pub struct IdQuery {
    /// None keeps every name.
    pub prefixes: Option<Prefixes>,
    /// Keep a directory with no `manifest.json` yet, too.
    pub unrecorded: bool,
}

/// List the sessions under ROOT that QUERY keeps, sorted, with zero file reads.
///
/// # Errors
/// Returns an I/O error if `root` exists but cannot be opened or listed,
/// or `Interrupted` once STOP holds.
pub fn list_ids(root: &Path, query: &IdQuery, stop: Stop<'_>) -> io::Result<Vec<String>> {
    let Some(fd) = open_root(root)? else { return Ok(Vec::new()) };
    let (mut ids, mut rel) = (Vec::new(), String::with_capacity(64));
    for id in dir_names(root)? {
        #[cfg(test)]
        super::index::held(root, stop);
        if stop() { return Err(stopped()); }
        if query.prefixes.as_ref().is_none_or(|prefixes| prefixes.matches(&id))
            && (query.unrecorded || statx_exists(&fd, rel_path(&mut rel, &id, "/manifest.json")))
        {
            ids.push(id);
        }
    }
    ids.sort();
    Ok(ids)
}
