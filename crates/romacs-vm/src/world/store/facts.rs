//! The host facts a build read, as its manifest keeps them: each once, and
//! the files it looked for and did not find, most of them, by directory.
use super::{Json, host, json};
use serde::Deserialize;
use std::collections::{BTreeMap, HashSet};

/// An empty listing costs some ten probes, and each entry a fifth of one
/// (measured): fewer names are probed, and a listing past so many entries a
/// name is given up for the probes, for less than those cost.
const FEWEST_NAMES: usize = 16;
const ENTRIES_A_NAME: usize = 2;

/// The keyed facts of RECORDS, each once with its site aside, and the
/// files among them that were absent.
pub(super) fn facts(records: &[Json]) -> (Vec<Json>, BTreeMap<String, Vec<String>>) {
    let (mut kept, mut absent, mut seen) = (Vec::new(), BTreeMap::<_, Vec<_>>::new(), HashSet::new());
    for record in records.iter().filter(|record| host::keyed(record)) {
        let mut fact = record.clone();
        if let Some(fields) = fact.as_object_mut() { fields.remove("site"); }
        if !seen.insert(fact.to_string()) { continue; }
        match absent_file(&fact) {
            Some((dir, name)) => absent.entry(dir.to_owned()).or_default().push(name.to_owned()),
            None => kept.push(fact),
        }
    }
    (kept, absent)
}

/// The directory and name of the file FACT found absent, when a listing
/// can answer for it: its path absolute, and its name one every file
/// system lists as it is asked for, but for its case. (An alias, `A~1` or
/// `a.`, opens a file listed under another name.)
fn absent_file(fact: &Json) -> Option<(&str, &str)> {
    let (dir, name) = fact["path"].as_str()?.rsplit_once('/')?;
    let plain = name.bytes().all(|b| b.is_ascii_alphanumeric() || b"._+-".contains(&b)) && !name.is_empty() && !name.ends_with('.');
    let absent = fact["kind"] == "probe" && fact["probe"] == "IsFile" && fact["result"] == false;
    (absent && plain && dir.starts_with('/')).then_some((dir, name))
}

/// Ok while every file ABSENT names, a manifest's, still is; else why not.
/// A name listed, in any case (a file system may fold it), is probed.
pub(super) fn still_absent(absent: &Json) -> Result<(), Json> {
    for (dir, names) in BTreeMap::<&str, Vec<&str>>::deserialize(absent).map_err(|e| json!({"manifest": e.to_string()}))? {
        let listed = listing(dir, names.len());
        let appeared = names.into_iter()
            .filter(|name| listed.as_ref().is_none_or(|listed| may_exist(name, listed)))
            .map(|name| format!("{dir}/{name}")).find(|path| host::probe(host::Probe::IsFile, path));
        if let Some(path) = appeared {
            let fact = |found: bool| json!({"kind": "probe", "probe": "IsFile", "path": path, "result": found});
            return Err(json!({"stale": fact(false), "now": fact(true)}));
        }
    }
    Ok(())
}

/// Whether NAME may open a file of a directory whose `listing` is LISTED.
fn may_exist(name: &str, listed: &HashSet<String>) -> bool { listed.contains(&name.to_ascii_lowercase()) }

/// The names in DIR, in lower case, to answer for NAMES of them. None when
/// probes must: they cost less, DIR cannot be read whole, or a name in it
/// may open as another (one not ASCII, or any on Darwin).
fn listing(dir: &str, names: usize) -> Option<HashSet<String>> {
    if cfg!(target_os = "macos") || names < FEWEST_NAMES { return None; }
    let mut listed = HashSet::new();
    for entry in host::read_dir(dir).ok()? {
        let name = entry.ok()?.file_name().into_string().ok().filter(|name| name.is_ascii())?;
        if listed.len() == names.saturating_mul(ENTRIES_A_NAME) { return None; }
        listed.insert(name.to_ascii_lowercase());
    }
    Some(listed)
}

#[cfg(all(test, target_os = "linux"))]
#[path = "facts_tests.rs"]
mod tests;
