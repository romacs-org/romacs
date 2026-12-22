use super::super::tests::{listed, manifest, none, opened, publish, status};
use super::super::{Group, State, Store};
use super::*;
use serde_json::{Value as Json, json};
use std::fs;
use tempfile::TempDir;

struct Sessions(TempDir);

impl Sessions {
    fn new() -> Self { Self(TempDir::new().unwrap()) }

    /// Session ID, last active AT, with MORE in its manifest.
    fn write(&self, id: &str, at: i64, more: &Json) {
        let mut text = json!({"id": id, "harness": "codex", "provider": "codex", "cwd": "/work/proj",
                              "title": format!("Title {id}"), "created": at});
        text.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        publish(self.0.path(), &format!("{id}/manifest.json"), &text.to_string());
    }

    fn done(&self, id: &str) { publish(self.0.path(), &format!("{id}/status.json"), r#"{"harness": "codex", "state": "idle", "doneSeq": 3}"#); }

    fn store(&self) -> Store { opened(self.0.path()) }
}

/// The ids of the first LIMIT of GROUP that WORDS match beside SKIP, and how many were left out.
fn ask(store: &Store, skip: &[&str], group: Group, limit: usize, words: &[&str]) -> (String, usize) {
    let words: Vec<Term> = words.iter().map(|word| Term::from(*word)).collect();
    let window = store.index().unwrap().window(group, limit, &words, &skip.iter().map(|id| (*id).to_owned()).collect());
    (listed(window.rows).join(" "), window.more)
}

fn is(ids: &str, more: usize) -> (String, usize) { (ids.to_owned(), more) }

#[test]
fn a_window_holds_the_first_matches_and_counts_the_rest() {
    let sessions = Sessions::new();
    for n in 0..5 { sessions.write(&format!("open{n}"), 100 + n, &json!({})); }
    for n in 0..3 { sessions.write(&format!("done{n}"), 200 + n, &json!({"settledSeq": -1})); }
    sessions.write("kid", 900, &json!({"options": {"parent": "open0"}}));
    sessions.write("greek", 50, &json!({"title": "ΝΈΟΣ ΚΌΣΜΟΣ", "provider": "Claude"}));
    let store = sessions.store();
    let open = |skip: &[&str], limit, words: &[&str]| ask(&store, skip, Group::Open, limit, words);
    assert_eq!(open(&[], 2, &[]), is("open4 open3", 4));
    assert_eq!(open(&["open4", "open2"], 2, &[]), is("open3 open1", 2));
    assert_eq!(ask(&store, &[], Group::Settled, 2, &[]), is("done2 done1", 1));
    assert_eq!(open(&[], 9, &["title", "open1"]), is("open1", 0));
    assert_eq!(open(&[], 2, &["TITLE"]), is("open4 open3", 3));
    // In any case, as Lisp's `downcase' has it: a sigma within a word is not
    // the one that ends it.
    for (word, found) in [("κόσμος", "greek"), ("ΚΌΣΜΟΣ", "greek"), ("κόσμοσ", "")] {
        assert_eq!(open(&[], 9, &[word, "claude"]).0, found);
    }
    // A selector is one as typed.
    assert_eq!(open(&[], 9, &["Parent:open0"]), is("", 0));
    assert_eq!(open(&[], 9, &["parent:open0"]), is("kid", 0));
    assert_eq!(open(&["open0"], 9, &["parent:open0"]), is("kid", 0));
    assert_eq!(open(&[], 9, &["parent:open0", "greek"]), is("", 0));
    assert_eq!(open(&[], 9, &["parent:open0", "parent:open1"]), is("", 0));
}

/// An older thread that finished unseen is on the first page.
#[test]
fn the_urgent_are_first_and_a_filter_brings_what_is_open_under_them() {
    let sessions = Sessions::new();
    sessions.write("idle", 300, &json!({"title": "match"}));
    sessions.write("news", 100, &json!({"title": "match", "seenSeq": 1}));
    sessions.done("news");
    sessions.write("kid", 50, &json!({"title": "other", "options": {"parent": "news"}}));
    sessions.write("done-kid", 40, &json!({"title": "other", "settledSeq": -1, "options": {"parent": "news"}}));
    let store = sessions.store();
    assert_eq!(ask(&store, &[], Group::Open, 1, &["match"]), is("news kid", 1));
    assert_eq!(ask(&store, &[], Group::Open, 1, &[]), is("news", 1));
}

#[test]
fn a_child_comes_with_a_loaded_parent_and_a_match_left_out_stays_out() {
    let sessions = Sessions::new();
    let kid = json!({"options": {"parent": "top"}});
    sessions.write("other", 100, &json!({}));
    sessions.write("top", 4, &json!({}));
    for (id, at) in [("old", 1), ("mid", 2), ("new", 3)] { sessions.write(id, at, &kid); }
    // Settled, all in one state: the newest whatever it last said.
    sessions.write("news", 5, &json!({"seenSeq": 1, "settledSeq": -1}));
    sessions.done("news");
    sessions.write("late", 6, &json!({"settledSeq": -1}));
    let store = sessions.store();
    assert_eq!(ask(&store, &["top"], Group::Open, 1, &["other"]), is("other new mid old", 0));
    assert_eq!(ask(&store, &["top"], Group::Open, 1, &["parent:top"]), is("new", 2));
    // What is above a loaded one waits on it.
    assert_eq!(ask(&store, &["new"], Group::Open, 1, &["other"]), is("other top", 0));
    assert_eq!(ask(&store, &[], Group::Settled, 1, &["title"]), is("late", 1));
}

#[test]
fn attention_comes_with_its_ancestors_beside_the_window() {
    let sessions = Sessions::new();
    for n in 0..4 { sessions.write(&format!("open{n}"), 100 + n, &json!({})); }
    sessions.write("top", 1, &json!({"settledSeq": -1}));
    sessions.write("mid", 2, &json!({"options": {"parent": "top"}}));
    sessions.write("asks", 3, &json!({"options": {"parent": "mid"}}));
    status(sessions.0.path(), "asks", "codex", "ask", 5.0, &json!({}));
    let store = sessions.store();
    assert_eq!(ask(&store, &[], Group::Open, 1, &[]), is("open3 asks mid top", 3));
    // One loaded elsewhere is left to it, and ends the walk.
    assert_eq!(ask(&store, &["mid"], Group::Open, 1, &[]), is("open3 asks", 3));
}

/// A settled thread comes with what is open under it: all but the settled,
/// and what ended well under them with no end owed.
#[test]
fn a_settled_root_comes_with_what_is_open_under_it() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path();
    fs::create_dir(root.join("marks")).unwrap();
    for (id, parent, settled, state) in [
        ("kept", None, None, "idle"), ("kept-done", Some("kept"), None, "idle"), ("kept-settled", Some("kept"), Some(-1), "idle"),
        ("over", None, Some(-1), "idle"), ("over-done", Some("over"), None, "idle"), ("over-owes", Some("over"), None, "idle"),
        ("over-deep", Some("over-done"), None, "idle"), ("over-asks", Some("over-deep"), None, "ask"),
        ("over-runs", Some("over"), Some(-1), "running"),
        ("over-waits", Some("over"), None, "idle"), ("over-loaded", Some("over-waits"), None, "idle"),
    ] {
        manifest(root, id, "codex", parent, settled);
        status(root, id, "codex", state, 1.0, &json!({}));
    }
    fs::write(root.join("marks/over-owes.owed"), "").unwrap();
    publish(root, "over-unstarted/manifest.json", r#"{"id": "over-unstarted", "options": {"parent": "over"}}"#);
    let mut store = opened(root);
    assert_eq!(store.ask(root, None, false).unwrap(), State::Ready);
    let index = store.index().unwrap();
    let ids = |group, words: &[Term], skip: &HashSet<String>| {
        let mut ids = listed(index.window(group, usize::MAX, words, skip).rows);
        ids.sort();
        ids
    };
    assert_eq!(ids(Group::Settled, &[], &none()), ["over", "over-asks", "over-deep", "over-done", "over-owes", "over-unstarted"]);
    assert_eq!(ids(Group::Open, &[Term::from("kept")], &none()), ["kept", "kept-done", "over", "over-asks", "over-deep", "over-done", "over-owes", "over-unstarted"]);
    assert_eq!(ids(Group::Open, &[Term::from("parent:over")], &none()), ["over", "over-asks", "over-deep", "over-done", "over-owes", "over-unstarted"]);
    assert_eq!(ids(Group::Active, &[], &none()), ["over-asks", "over-runs"], "settled or not");
    let rows = ids(Group::Settled, &[], &HashSet::from(["over-loaded".to_owned()]));
    assert!(rows.contains(&"over-waits".to_owned()) && !rows.contains(&"over-loaded".to_owned()), "above a loaded one: {rows:?}");
}

#[test]
fn sessions_above_each_other_are_listed_once() {
    let sessions = Sessions::new();
    sessions.write("a", 1, &json!({"options": {"parent": "b"}}));
    sessions.write("b", 2, &json!({"options": {"parent": "a"}}));
    let store = sessions.store();
    assert_eq!(ask(&store, &[], Group::Open, 9, &["parent:a"]), is("b a", 0));
    assert_eq!(ask(&store, &["a"], Group::Settled, 9, &[]), is("b", 0));
}
