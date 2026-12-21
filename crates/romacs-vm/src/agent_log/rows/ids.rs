//! Which sessions are recorded, by name: one listing answers for every
//! prefix asked, and only a name that matches one is stat'ed.
use super::{Stop, dir_names, open_root, rel_path, statx_exists, stopped};
use rustix::fd::OwnedFd;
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
}

/// The session names a query keeps.
pub struct IdQuery {
    /// None keeps every name.
    pub prefixes: Option<Prefixes>,
    /// Keep a directory with no `manifest.json` yet, too.
    pub unrecorded: bool,
}

impl IdQuery {
    fn keeps(&self, root: &OwnedFd, id: &str, rel: &mut String) -> bool {
        self.prefixes.as_ref().is_none_or(|prefixes| prefixes.matches(id))
            && (self.unrecorded || statx_exists(root, rel_path(rel, id, "/manifest.json")))
    }
}

/// A listing: the ids its query keeps, and every name it read.
#[derive(Debug, Default)]
pub struct Listed {
    pub ids: Vec<String>,
    pub names: Vec<String>,
}

/// List the sessions under ROOT that QUERY keeps, sorted, with zero file reads.
///
/// # Errors
/// Returns an I/O error if `root` exists but cannot be opened or listed,
/// or `Interrupted` once STOP holds.
pub fn list_ids(root: &Path, query: &IdQuery, stop: Stop<'_>) -> io::Result<Listed> {
    let Some(fd) = open_root(root)? else { return Ok(Listed::default()) };
    let names = dir_names(root)?;
    let (mut ids, mut rel) = (Vec::new(), String::with_capacity(64));
    for id in &names {
        #[cfg(test)]
        super::changes::held(root, stop);
        if stop() { return Err(stopped()); }
        if query.keeps(&fd, id, &mut rel) { ids.push(id.clone()); }
    }
    ids.sort();
    Ok(Listed { ids, names })
}

/// Those of NAMES, an earlier listing's, that QUERY keeps now, sorted. The
/// root is not listed again: a session removed since is left out, and one
/// recorded since is not found.
///
/// # Errors
/// Returns an I/O error if `root` exists but cannot be opened.
pub fn recall_ids(root: &Path, names: &[String], query: &IdQuery) -> io::Result<Vec<String>> {
    let Some(fd) = open_root(root)? else { return Ok(Vec::new()) };
    let mut rel = String::with_capacity(64);
    let mut ids: Vec<String> = names.iter().filter(|id| query.keeps(&fd, id, &mut rel)).cloned().collect();
    ids.sort();
    Ok(ids)
}
