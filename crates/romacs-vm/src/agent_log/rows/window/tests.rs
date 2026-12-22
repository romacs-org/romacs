use super::*;
use serde_json::{Value as Json, json};
use tempfile::TempDir;

struct Store(TempDir);

impl Store {
    fn new() -> Self { Store(TempDir::new().unwrap()) }

    /// Session ID, last active AT, with MORE in its manifest.
    fn write(&self, id: &str, at: i64, more: &Json) {
        let mut manifest = json!({"id": id, "harness": "codex", "provider": "codex", "cwd": "/work/proj",
                                  "title": format!("Title {id}"), "created": at});
        manifest.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        self.replace(id, "manifest.json", &manifest);
    }

    fn ask(&self, id: &str) {
        self.replace(id, "host.json", &json!({"hostRun": "r1"}));
        self.replace(id, "status.json", &json!({"harness": "codex", "hostRun": "r1", "state": "ask", "updated": 5.0}));
    }

    /// As every writer of a session's files does: by a rename.
    fn replace(&self, id: &str, file: &str, text: &Json) {
        let dir = self.0.path().join(id);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("new.tmp"), text.to_string()).unwrap();
        std::fs::rename(dir.join("new.tmp"), dir.join(file)).unwrap();
    }

    fn window(&self, index: &mut Index, exclude: &[&str], query: &Query) -> (Vec<String>, usize) {
        let fd = open_root(self.0.path()).unwrap().unwrap();
        index.refresh(self.0.path(), &fd, &|| false).unwrap();
        let exclude: HashSet<String> = exclude.iter().map(|id| (*id).to_owned()).collect();
        let found = index.window(&exclude, query);
        (found.rows.into_iter().map(|row| row.id).collect(), found.more)
    }
}

fn query(limit: usize, settled: bool, words: &[&str]) -> Query {
    Query { limit, settled, words: words.iter().map(|word| Term::from(*word)).collect(), names: HashSet::new() }
}

#[test]
fn a_window_holds_the_newest_matches_and_counts_the_rest() {
    let (store, mut index) = (Store::new(), Index::default());
    for n in 0..5 { store.write(&format!("open{n}"), 100 + n, &json!({})); }
    for n in 0..3 { store.write(&format!("done{n}"), 200 + n, &json!({"settledSeq": -1})); }
    store.write("kid", 900, &json!({"options": {"parent": "open0"}}));
    store.write("greek", 50, &json!({"title": "ΝΈΟΣ ΚΌΣΜΟΣ", "provider": "Claude"}));
    let mut ask = |exclude: &[&str], q: &Query| store.window(&mut index, exclude, q);
    let owned = |ids: &[&str]| ids.iter().map(|id| (*id).to_owned()).collect::<Vec<_>>();
    assert_eq!(ask(&[], &query(2, false, &[])), (owned(&["open4", "open3"]), 4));
    assert_eq!(ask(&["open4", "open2"], &query(2, false, &[])), (owned(&["open3", "open1"]), 2));
    assert_eq!(ask(&[], &query(2, true, &[])), (owned(&["done2", "done1"]), 1));
    assert_eq!(ask(&[], &query(9, false, &["title", "open1"])), (owned(&["open1"]), 0));
    // In any case, as Lisp's `downcase' has it: a sigma within a word is not
    // the one that ends it.
    for (word, found) in [("κόσμος", true), ("ΚΌΣΜΟΣ", true), ("κόσμοσ", false)] {
        assert_eq!(ask(&[], &query(9, false, &[word, "claude"])).0.is_empty(), !found);
    }
    // A selector is one as typed.
    assert_eq!(ask(&[], &query(9, false, &["Parent:open0"])), (Vec::new(), 0));
    // Children come with the parent their state is told by.
    assert_eq!(ask(&[], &query(9, false, &["parent:open0"])), (owned(&["kid", "open0"]), 0));
    assert_eq!(ask(&["open0"], &query(9, false, &["parent:open0"])), (owned(&["kid"]), 0));
    assert_eq!(ask(&[], &query(9, false, &["parent:open0", "greek"])), (Vec::new(), 0));
}

#[test]
fn a_filter_keeps_the_urgent_first_and_a_parents_children() {
    let (store, mut index) = (Store::new(), Index::default());
    store.write("idle", 300, &json!({"title": "match"}));
    store.write("news", 100, &json!({"title": "match", "seenSeq": 1}));
    store.replace("news", "status.json", &json!({"harness": "codex", "state": "idle", "doneSeq": 3}));
    store.write("kid", 50, &json!({"title": "other", "options": {"parent": "news"}}));
    store.write("done-kid", 40, &json!({"title": "other", "settledSeq": -1, "options": {"parent": "news"}}));
    assert_eq!(store.window(&mut index, &[], &query(1, false, &["match"])), (["news", "kid"].map(str::to_owned).to_vec(), 1));
    assert_eq!(store.window(&mut index, &[], &query(1, false, &[])), (vec!["news".to_owned()], 1));
}

#[test]
fn a_child_comes_with_a_loaded_parent_and_a_match_left_out_stays_out() {
    let (store, mut index) = (Store::new(), Index::default());
    let kid = json!({"options": {"parent": "top"}});
    store.write("other", 100, &json!({}));
    for (id, at) in [("old", 1), ("mid", 2), ("new", 3)] { store.write(id, at, &kid); }
    // "top" is loaded: only its row here is missing.
    assert_eq!(store.window(&mut index, &["top"], &query(1, false, &["other"])).0, ["other", "new", "mid", "old"]);
    assert_eq!(store.window(&mut index, &["top"], &query(1, false, &["parent:top"])), (vec!["new".to_owned()], 2));
    // A loaded child's state is told by its parent.
    store.write("top", 4, &json!({}));
    assert_eq!(store.window(&mut index, &["new"], &query(1, false, &["other"])).0, ["other", "top"]);
    // Settled, all in one state: the newest whatever it last said.
    store.write("news", 5, &json!({"seenSeq": 1, "settledSeq": -1}));
    store.replace("news", "status.json", &json!({"harness": "codex", "state": "idle", "doneSeq": 3}));
    store.write("late", 6, &json!({"settledSeq": -1}));
    assert_eq!(store.window(&mut index, &[], &query(1, true, &["title"])), (vec!["late".to_owned()], 1));
}

#[test]
fn a_session_that_could_not_be_read_is_read_again() {
    let (store, mut index) = (Store::new(), Index::default());
    store.write("s0", 1, &json!({}));
    let manifest = store.0.path().join("s0/manifest.json");
    std::fs::rename(&manifest, store.0.path().join("away")).unwrap();
    let old = std::fs::File::open(store.0.path().join("s0")).unwrap();
    old.set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(9)).unwrap();
    assert!(store.window(&mut index, &[], &query(1, false, &[])).0.is_empty());
    std::fs::rename(store.0.path().join("away"), &manifest).unwrap();
    old.set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(9)).unwrap();
    assert_eq!(store.window(&mut index, &[], &query(1, false, &[])).0, ["s0"]);
}

#[test]
fn attention_comes_with_its_ancestors_beside_the_window() {
    let (store, mut index) = (Store::new(), Index::default());
    for n in 0..4 { store.write(&format!("open{n}"), 100 + n, &json!({})); }
    store.write("top", 1, &json!({"settledSeq": -1}));
    store.write("mid", 2, &json!({"options": {"parent": "top"}}));
    store.write("asks", 3, &json!({"options": {"parent": "mid"}}));
    store.ask("asks");
    let (rows, more) = store.window(&mut index, &[], &query(1, false, &[]));
    assert_eq!((rows, more), (["open3", "asks", "mid", "top"].map(str::to_owned).to_vec(), 3));
    // One loaded elsewhere is left to it, and ends the walk.
    let (rows, _) = store.window(&mut index, &["mid"], &query(1, false, &[]));
    assert_eq!(rows, ["open3", "asks"]);
}

#[test]
fn a_changed_or_deleted_session_is_read_again_and_no_other() {
    let (store, mut index) = (Store::new(), Index::default());
    for n in 0..3 { store.write(&format!("s{n}"), 100 + n, &json!({})); }
    let past = |id: &str| {
        let old = rustix::fs::Timespec { tv_sec: 1000, tv_nsec: 0 };
        let times = rustix::fs::Timestamps { last_access: old, last_modification: old };
        rustix::fs::utimensat(rustix::fs::CWD, store.0.path().join(id), &times, rustix::fs::AtFlags::empty()).unwrap();
    };
    for id in ["s0", "s1", "s2"] { past(id); }
    let all = query(9, false, &[]);
    assert_eq!(store.window(&mut index, &[], &all).0, ["s2", "s1", "s0"]);
    // Written in place, which no writer does, and its directory's time
    // the same: not read again, so the index answered.
    std::fs::write(store.0.path().join("s1/manifest.json"), "{}").unwrap();
    assert_eq!(store.window(&mut index, &[], &all).0, ["s2", "s1", "s0"]);
    store.write("s0", 500, &json!({}));
    std::fs::remove_dir_all(store.0.path().join("s2")).unwrap();
    assert_eq!(store.window(&mut index, &[], &all).0, ["s0", "s1"]);
    // A directory changed within the clock's tick is not trusted.
    std::fs::write(store.0.path().join("s0/manifest.json"), r#"{"id":"s0","created":1}"#).unwrap();
    assert_eq!(store.window(&mut index, &[], &all).0, ["s1", "s0"]);
    // An old session's journal grows in place.
    std::fs::write(store.0.path().join("s1/journal.jsonl"), "{}\n").unwrap();
    past("s1");
    store.window(&mut index, &[], &all);
    let journal = std::fs::File::options().append(true).open(store.0.path().join("s1/journal.jsonl")).unwrap();
    journal.set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(7)).unwrap();
    assert_eq!(store.window(&mut index, &[], &all).0, ["s1", "s0"]);
    assert_eq!(index.sessions["s1"].row.as_ref().unwrap().last_time, Some(7.0));
}

#[test]
fn a_named_conversation_says_which_session_goes_on_with_it() {
    let store = Store::new();
    store.write("a", 1, &json!({"harnessSession": "native-1", "settledSeq": -1}));
    store.write("b", 2, &json!({"imported": {"path": "/t/two.jsonl"}}));
    store.write("c", 3, &json!({"harnessSession": "native-3"}));
    let names = ["native-1", "/t/two.jsonl", "none"].map(str::to_owned).into_iter().collect();
    let found = read_window(store.0.path(), &HashSet::<String>::new(), &Query { names, ..Query::default() }, &|| false).unwrap();
    let mut claimed: Vec<_> = found.claimed.into_iter().map(|row| row.id).collect();
    claimed.sort();
    assert_eq!((claimed, found.rows.len(), found.more, found.total), (vec!["a".to_owned(), "b".to_owned()], 0, 2, 3));
}

#[test]
fn a_scan_given_up_keeps_what_was_known() {
    let (store, mut index) = (Store::new(), Index::default());
    store.write("s0", 1, &json!({}));
    store.window(&mut index, &[], &query(1, false, &[]));
    let fd = open_root(store.0.path()).unwrap().unwrap();
    assert_eq!(index.refresh(store.0.path(), &fd, &|| true).unwrap_err().kind(), io::ErrorKind::Interrupted);
    assert!(index.sessions.contains_key("s0"));
}
