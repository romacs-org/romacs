use super::*;
use serde_json::{Value as Json, json};
use std::cell::Cell;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{TryRecvError, channel};
use std::time::{Duration, Instant, SystemTime};
use std::{fs, io, path::Path};
use tempfile::TempDir;

thread_local! { static AHEAD: Cell<Duration> = const { Cell::new(Duration::ZERO) }; }

fn monotonic() -> Instant { Instant::now() + AHEAD.get() }

/// Have TIMES `SAMPLED` gone by: at one a look is due, at three the last
/// answers no more.
fn age(times: u32) { AHEAD.set(AHEAD.get() + super::store::SAMPLED * times); }

/// This process's clocks, and a thread for each look.
const SYSTEM: System = System { monotonic, clock: SystemTime::now, alive: romacs_keeper::process::alive, start };

struct GivenUp(Arc<AtomicBool>);

impl Drop for GivenUp {
    fn drop(&mut self) { self.0.store(true, Ordering::Release); }
}

#[expect(clippy::unnecessary_wraps, reason = "the type of `System::start`")]
fn start(job: Job) -> io::Result<Taking> {
    let (answer, answers) = channel();
    let asker = GivenUp(Arc::default());
    let (given_up, ahead) = (Arc::clone(&asker.0), AHEAD.get());
    std::thread::spawn(move || {
        AHEAD.set(ahead);
        let (root, stop) = (job.root().to_owned(), || given_up.load(Ordering::Acquire));
        let _ = answer.send(job.run(&|| { hold(&root, &stop); stop() }));
    });
    Ok(Box::new(move || {
        let _held = &asker;
        match answers.try_recv() {
            Ok(found) => Some(found),
            Err(TryRecvError::Empty) => None,
            Err(TryRecvError::Disconnected) => Some(Err(io::Error::other("the scan failed"))),
        }
    }))
}

/// A slow look or listing: under a root named `held*`, each session waits
/// until its parent holds `release` or the work is given up.
fn hold(root: &Path, stop: crate::Stop<'_>) {
    let Some(release) = root.parent().map(|p| p.join("release")) else { return };
    let end = Instant::now() + Duration::from_secs(20);
    while root.file_name().is_some_and(|n| n.to_string_lossy().starts_with("held"))
        && !release.exists() && !stop() && Instant::now() < end {
        std::thread::sleep(Duration::from_millis(1));
    }
}

/// Rename TEXT into place, as every writer of a session's files does.
pub(super) fn publish(root: &Path, file: &str, text: &str) {
    let path = root.join(file);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let temp = path.with_extension("tmp");
    fs::write(&temp, text).unwrap();
    fs::rename(temp, path).unwrap();
}

pub(super) fn manifest(root: &Path, id: &str, harness: &str, parent: Option<&str>, settled: Option<i64>) {
    let text = json!({"id": id, "harness": harness, "title": id, "created": 100.0, "seenSeq": 3, "settledSeq": settled,
                      "options": {"parent": parent, "clientRequestId": format!("ask-{id}")}});
    publish(root, &format!("{id}/manifest.json"), &text.to_string());
}

pub(super) fn status(root: &Path, id: &str, harness: &str, state: &str, updated: f64, host: &Json) {
    let run = "r1";
    let mut host = host.clone();
    host["hostRun"] = json!(run);
    publish(root, &format!("{id}/host.json"), &host.to_string());
    let text = json!({"harness": harness, "hostRun": run, "state": state, "turnSeq": 4, "doneSeq": 4, "updated": updated});
    publish(root, &format!("{id}/status.json"), &text.to_string());
}

/// Ask until the store is read, SINCE then where it is not watched.
fn ready_since(store: &mut Store, root: &Path, since: Option<Instant>) {
    let end = Instant::now() + Duration::from_secs(20);
    while store.ask(root, since, false).unwrap() == State::Reading {
        assert!(Instant::now() < end, "the store was never read");
        std::thread::sleep(Duration::from_millis(1));
    }
}

/// Ask until the store is read with all written before now. On Linux its
/// feed alone must tell of that; elsewhere only a look begun since can.
fn ready(store: &mut Store, root: &Path) {
    ready_since(store, root, cfg!(not(target_os = "linux")).then(monotonic));
}

pub(super) fn opened(root: &Path) -> Store {
    let mut store = Store::new(SYSTEM);
    ready(&mut store, root);
    store.reads.clear();
    store
}

pub(super) fn listed(rows: Vec<SessionRow>) -> Vec<String> { rows.into_iter().map(|row| row.id).collect() }

fn window(store: &mut Store, root: &Path, limit: usize) -> Vec<String> {
    ready(store, root);
    listed(store.index().unwrap().window(Group::Open, limit, &[], &Beside::default()).rows)
}

fn children(store: &mut Store, root: &Path, parent: &str) -> Vec<String> {
    ready(store, root);
    under(store, parent)
}

/// PARENT's children as the index has them, asking nothing.
fn under(store: &Store, parent: &str) -> Vec<String> {
    listed(store.index().unwrap().rows(Some(parent), usize::MAX, |_| false))
}

fn requested(store: &mut Store, root: &Path, parent: Option<&str>, request: &str) -> Option<String> {
    let asked = monotonic();
    while store.ask(root, Some(asked), false).unwrap() == State::Reading { std::thread::sleep(Duration::from_millis(1)); }
    store.index().unwrap().requested(parent, request, |_| false)
}

fn changed(store: &mut Store, root: &Path, place: &mut i64) -> Vec<String> {
    ready(store, root);
    let index = store.index().unwrap();
    let ids = index.since(*place);
    *place = index.place_now();
    ids
}

/// Ring and journal sessions of every harness, made, finished, settled and
/// deleted by others: each change is known at the next question, by its
/// own session's files alone.
#[test]
fn an_outside_change_reads_its_own_session_only() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path();
    for n in 0..64 {
        manifest(root, &format!("old-{n:02}"), "claude", (n % 4 > 0).then_some("old-00"), None);
    }
    let mut store = opened(root);
    let mut place = store.place(root, false).unwrap();
    for harness in ["claude", "codex", "agy"] {
        for ring in [true, false] {
            let id = format!("{harness}-{ring}");
            manifest(root, &id, harness, None, None);
            let state = |store: &mut Store| {
                ready(store, root);
                store.index().unwrap().row(&id).unwrap().state.clone()
            };
            if ring {
                status(root, &id, harness, "running", 5000.0, &json!({"ring": true}));
                assert_eq!(state(&mut store), "running");
                assert_eq!(changed(&mut store, root, &mut place), [id.as_str()]);
                status(root, &id, harness, "idle", 6000.0, &json!({"ring": true}));
                assert_eq!(window(&mut store, root, 1), [id.as_str()], "the newest root");
            } else {
                assert_eq!(changed(&mut store, root, &mut place), [id.as_str()]);
                let mut journal = fs::File::create(root.join(&id).join("journal.jsonl")).unwrap();
                ready(&mut store, root);
                place = store.place(root, false).unwrap();
                // Its writer keeps the file open: growth alone dates it.
                std::io::Write::write_all(&mut journal, b"{}\n").unwrap();
                assert_eq!(changed(&mut store, root, &mut place), [id.as_str()]);
                assert!(store.index().unwrap().row(&id).unwrap().last_time.unwrap() > 1e9);
            }
            assert_eq!(state(&mut store), "idle");
            fs::write(root.join(&id).join("stopped"), "").unwrap();
            assert_eq!(state(&mut store), "ended");
            manifest(root, &id, harness, None, Some(-1));
            assert!(!window(&mut store, root, 99).contains(&id), "settled");
            changed(&mut store, root, &mut place);
            fs::remove_dir_all(root.join(&id)).unwrap();
            assert_eq!(changed(&mut store, root, &mut place), [id.as_str()], "gone");
            assert!(store.index().unwrap().row(&id).is_none());
            assert!(changed(&mut store, root, &mut place).is_empty());
        }
    }
    assert!(store.reads.iter().all(|id| !id.starts_with("old-")), "{:?}", store.reads);
}

/// Appending to a journal whose host writes a status is no event at all.
#[cfg(target_os = "linux")]
#[test]
fn a_busy_session_s_journal_is_no_change() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path();
    manifest(root, "a", "codex", None, None);
    status(root, "a", "codex", "running", 1.0, &json!({}));
    let mut journal = fs::File::create(root.join("a/journal.jsonl")).unwrap();
    let mut store = opened(root);
    let mut place = store.place(root, false).unwrap();
    for _ in 0..100 { std::io::Write::write_all(&mut journal, b"{}\n").unwrap(); }
    assert!(changed(&mut store, root, &mut place).is_empty());
    assert!(store.reads.is_empty());
}

#[test]
fn retries_track_new_tied_replaced_removed_and_renamed_manifests() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path();
    let ask = |dir: &str, request: &str, time: u64| {
        let new = root.join(dir).join("new");
        fs::create_dir_all(root.join(dir)).unwrap();
        fs::write(&new, json!({"options": {"parent": "lead", "clientRequestId": request}}).to_string()).unwrap();
        fs::File::open(&new).unwrap().set_modified(std::time::UNIX_EPOCH + Duration::from_secs(time)).unwrap();
        fs::rename(new, root.join(dir).join("manifest.json")).unwrap();
    };
    let mut store = Store::new(SYSTEM);
    let mut found = |request: &str| requested(&mut store, root, Some("lead"), request);
    assert_eq!(found("r"), None);
    ask("a", "r", 100);
    ask("b", "r", 100);
    assert_eq!(found("r").as_deref(), Some("b"), "a tie goes by name");
    ask("a", "r", 200);
    assert_eq!(found("r").as_deref(), Some("a"));
    ask("a", "s", 200);
    assert_eq!((found("r").as_deref(), found("s").as_deref()), (Some("b"), Some("a")));
    for (from, to) in [("a", "c"), ("c", "a")] {
        fs::rename(root.join(from), root.join(to)).unwrap();
        assert_eq!(found("s").as_deref(), Some(to));
    }
    fs::remove_dir_all(root.join("b")).unwrap();
    assert_eq!(found("r"), None);
}

/// What is written while the store is read is there once it is, and a look
/// given up leaves nothing behind.
#[test]
fn a_change_during_the_first_look_is_in_its_answer() {
    let tmp = TempDir::new().unwrap();
    let root = &tmp.path().join("held-store");
    for id in ["a", "b", "c"] { manifest(root, id, "claude", None, None); }
    let mut given_up = Store::new(SYSTEM);
    assert_eq!(given_up.ask(root, None, false).unwrap(), State::Reading);
    drop(given_up);
    let mut store = Store::new(SYSTEM);
    assert_eq!(store.ask(root, None, false).unwrap(), State::Reading);
    std::thread::sleep(Duration::from_millis(50));
    let place = store.place(root, false).unwrap();
    manifest(root, "a", "claude", Some("b"), None);
    fs::remove_dir_all(root.join("c")).unwrap();
    manifest(root, "d", "claude", None, None);
    assert!(store.index().is_none(), "no part of a look is answered from");
    assert_eq!(store.one(root, "a").unwrap().unwrap().parent.as_deref(), Some("b"), "its own files are read");
    fs::write(tmp.path().join("release"), "").unwrap();
    assert_eq!(window(&mut store, root, 9), ["d", "b"]);
    assert_eq!(children(&mut store, root, "b"), ["a"]);
    let since = store.index().unwrap().since(place);
    assert!(["a", "d"].iter().all(|id| since.iter().any(|seen| seen == id)), "{since:?}");
}

/// Events lost, or never to be had: the files compared say what changed.
#[test]
fn a_lost_or_absent_feed_compares_and_reads_only_what_moved() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path();
    for n in 0..20 { manifest(root, &format!("s{n:02}"), "claude", None, None); }
    let mut store = opened(root);
    let mut place = store.place(root, false).unwrap();
    store.lost = true;
    manifest(root, "s03", "claude", None, Some(-1));
    fs::remove_dir_all(root.join("s04")).unwrap();
    assert_eq!(changed(&mut store, root, &mut place), ["s03", "s04"]);
    assert!(store.reads.iter().all(|id| id == "s03"), "{:?}", store.reads);

    store.reads.clear();
    store.feed = None;
    manifest(root, "s05", "claude", Some("s01"), None);
    assert_eq!(store.one(root, "s05").unwrap().unwrap().parent.as_deref(), Some("s01"), "asked for, it is looked at");
    manifest(root, "s06", "claude", Some("s01"), None);
    assert_eq!(requested(&mut store, root, Some("s01"), "ask-s06").as_deref(), Some("s06"), "none is said only of a look since");
    store.feed = None;
    manifest(root, "s07", "claude", Some("s01"), None);
    age(3);
    ready_since(&mut store, root, None);
    assert_eq!(under(&store, "s01"), ["s07", "s06", "s05"], "too old to answer from");
    assert!(store.reads.iter().all(|id| ["s05", "s06", "s07"].contains(&id.as_str())), "{:?}", store.reads);
}

/// A view that opens has an unwatched store compared, and only what moved
/// is read for it.
#[test]
fn a_view_s_comparison_reads_only_what_moved() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path();
    for n in 0..3 { manifest(root, &format!("s{n}"), "claude", None, None); }
    let mut store = opened(root);
    store.feed = None;
    manifest(root, "s3", "claude", None, None);
    assert_eq!(store.ask(root, None, false).unwrap(), State::Ready);
    assert!(store.reads.is_empty() && store.behind().is_none(), "a question alone compares nothing");
    store.compare(root, false).unwrap();
    let asked = store.behind();
    assert!(asked.is_some());
    ready_since(&mut store, root, asked);
    assert_eq!(store.reads, ["s3"]);
}

/// Unwatched, a look's answers stand for their time, then once more while
/// the next is made, and no longer.
#[test]
fn a_sampled_answer_stands_until_the_look_after_it() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path();
    for id in ["lead", "old"] { manifest(root, id, "claude", None, None); }
    let mut store = opened(root);
    let mut place = store.place(root, false).unwrap();
    store.feed = None;
    manifest(root, "new", "claude", Some("lead"), None);
    assert_eq!(store.ask(root, None, false).unwrap(), State::Ready);
    assert!(store.reading.is_none() && under(&store, "lead").is_empty(), "no look is due");

    age(1);
    assert_eq!(store.ask(root, None, false).unwrap(), State::Ready);
    assert!(store.reading.is_some() && under(&store, "lead").is_empty(), "answered while the next is made");
    let end = Instant::now() + Duration::from_secs(20);
    while under(&store, "lead").is_empty() {
        assert!(Instant::now() < end, "the look was never taken");
        std::thread::sleep(Duration::from_millis(1));
        assert_eq!(store.ask(root, None, false).unwrap(), State::Ready);
    }
    assert_eq!(store.index().unwrap().since(place), ["new"]);
    assert_eq!(store.reads, ["new"]);

    place = store.index().unwrap().place_now();
    store.feed = None;
    fs::remove_dir_all(root.join("new")).unwrap();
    age(3);
    assert_eq!(store.ask(root, None, false).unwrap(), State::Reading, "too old to answer from");
    ready_since(&mut store, root, None);
    assert_eq!(store.index().unwrap().since(place), ["new"], "gone");
    assert_eq!(store.reads, ["new"], "nothing else is read");
}

/// A look stands from its end, however long it then waited to be taken:
/// after an idle hour its answer is an hour old.
#[test]
fn a_look_ages_while_nobody_takes_it() {
    use std::os::unix::fs::PermissionsExt;
    // Over before the asker goes on.
    let system = System { start: |job| {
        let found = std::sync::Mutex::new(Some(job.run(&|| false)));
        Ok(Box::new(move || found.lock().unwrap().take()))
    }, ..SYSTEM };
    let tmp = TempDir::new().unwrap();
    let root = tmp.path();
    manifest(root, "lead", "claude", None, None);
    // A directory that cannot be read cannot be watched.
    fs::create_dir(root.join("marks")).unwrap();
    fs::set_permissions(root.join("marks"), fs::Permissions::from_mode(0o300)).unwrap();
    let mut store = Store::new(system);
    ready_since(&mut store, root, None);
    assert!(store.feed.is_none(), "the store is not watched here");
    age(1);
    assert_eq!(store.ask(root, None, false).unwrap(), State::Ready);
    assert!(store.reading.is_some(), "a look is due");
    manifest(root, "new", "claude", Some("lead"), None);
    age(3);
    ready_since(&mut store, root, None);
    assert_eq!(under(&store, "lead"), ["new"], "looked at again");
}

#[test]
fn files_written_elsewhere_are_compared_at_each_question() {
    let tmp = TempDir::new().unwrap();
    let (root, other) = (&tmp.path().join("root"), &tmp.path().join("other"));
    manifest(root, "linked", "claude", None, None);
    manifest(other, "target", "claude", None, None);
    manifest(root, "plain", "claude", None, None);
    fs::remove_file(root.join("linked/manifest.json")).unwrap();
    std::os::unix::fs::symlink(other.join("target/manifest.json"), root.join("linked/manifest.json")).unwrap();
    let mut store = opened(root);
    manifest(other, "target", "claude", Some("plain"), None);
    assert_eq!(children(&mut store, root, "plain"), ["target"]);
    assert!(store.reads.iter().all(|id| id == "linked"));
}

/// A host killed writes nothing: its process is asked after.
#[test]
fn a_dead_host_ends_its_session() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path();
    let mut host = std::process::Command::new("sleep").arg("60").spawn().unwrap();
    for id in ["asked", "listed"] {
        manifest(root, id, "codex", None, None);
        status(root, id, "codex", "ask", 1.0, &json!({"pid": host.id()}));
    }
    let mut store = opened(root);
    let mut place = store.place(root, false).unwrap();
    assert_eq!(store.index().unwrap().row("listed").unwrap().state, "waiting-approval");
    host.kill().unwrap();
    host.wait().unwrap();
    assert_eq!(store.one(root, "asked").unwrap().unwrap().state, "ended", "at once by its id");
    store.hosts_at = None;
    assert_eq!(changed(&mut store, root, &mut place), ["asked", "listed"]);
    assert_eq!(store.index().unwrap().row("listed").unwrap().state, "ended");
    assert!(store.reads.is_empty());
}

#[test]
fn a_window_holds_what_waits_the_sessions_above_it_and_the_newest_roots() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path();
    for n in 0..6 {
        manifest(root, &format!("r{n}"), "claude", None, (n == 5).then_some(4));
        status(root, &format!("r{n}"), "claude", "idle", 1000.0 + f64::from(n), &json!({}));
    }
    manifest(root, "child", "codex", Some("r5"), None);
    status(root, "child", "codex", "ask", 10.0, &json!({}));
    manifest(root, "quiet", "codex", Some("r0"), None);
    fs::create_dir(root.join("unrecorded")).unwrap();
    fs::create_dir(root.join("marks")).unwrap();
    fs::write(root.join("marks/quiet.owed"), "").unwrap();
    let mut store = opened(root);
    assert_eq!(window(&mut store, root, 2), ["r5", "r4", "r3", "child"]);
    let index = store.index().unwrap();
    let skip = Beside { loaded: ["r4", "child", "unknown"].map(str::to_owned).into(), ..Beside::default() };
    let skipped = |group, limit| { let w = index.window(group, limit, &[], &skip); (listed(w.rows).join(" "), w.more, w.total) };
    assert_eq!(skipped(Group::Open, 2), ("r3 r2".into(), 2, 4));
    assert_eq!(skipped(Group::Roots, 2), ("r5 r3".into(), 3, 5));
    assert_eq!(skipped(Group::All, 2), ("r5 r3".into(), 4, 6));
    assert_eq!(skipped(Group::Delegated, 2), ("quiet".into(), 0, 1));
    assert_eq!(skipped(Group::Active, 2), (String::new(), 0, 0));
    assert_eq!(index.window(Group::Open, 5, &[], &Beside::default()).more, 0);
    assert_eq!(listed(index.rows(None, 3, |id| skip.loaded.contains(id))), ["r5", "r3", "r2"]);
    assert!(index.row("quiet").unwrap().owed);
    let ids = |prefixes: Option<&[&str]>, unrecorded| {
        let prefixes = prefixes.map(|texts| super::super::Prefixes::new(texts.iter().map(ToString::to_string).collect()));
        index.ids(&IdQuery { prefixes, unrecorded })
    };
    assert_eq!(ids(Some(&["r1", "r", "un", "zz"]), false), ["r0", "r1", "r2", "r3", "r4", "r5"]);
    assert_eq!(ids(Some(&["un"]), true), ["unrecorded"]);
    assert_eq!((ids(None, false).len(), ids(None, true).len()), (8, 9));
    fs::remove_file(root.join("marks/quiet.owed")).unwrap();
    assert!(!store.one(root, "quiet").unwrap().unwrap().owed);
}

/// Any order of changes leaves what reading the store anew would say.
#[test]
fn a_kept_index_says_what_a_new_one_does() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path();
    let mut store = opened(root);
    let mut seed = 0x2545_f491_4f6c_dd1d_u64;
    let mut pick = |n: u64| { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; seed % n };
    for step in 0..400_u32 {
        let id = format!("s{:02}", pick(24));
        let harness = ["claude", "codex", "agy"][usize::try_from(pick(3)).unwrap()];
        let parent = format!("s{:02}", pick(24));
        match pick(8) {
            0 | 1 => manifest(root, &id, harness, (pick(2) == 0).then_some(parent.as_str()), [None, Some(-1), Some(4)][usize::try_from(pick(3)).unwrap()]),
            2 | 3 if root.join(&id).exists() => {
                let state = ["idle", "ask", "running", "exited"][usize::try_from(pick(4)).unwrap()];
                status(root, &id, harness, state, f64::from(step), &json!({"notesOnly": pick(5) == 0}));
            }
            4 if root.join(&id).exists() => fs::write(root.join(&id).join("stopped"), ["", "reaped"][usize::try_from(pick(2)).unwrap()]).unwrap(),
            5 => { let _ = fs::remove_file(root.join(&id).join("stopped")); }
            6 => { let _ = fs::remove_dir_all(root.join(&id)); }
            _ => if !root.join(&parent).exists() { let _ = fs::rename(root.join(&id), root.join(&parent)); }
        }
        if step == 200 { store.lost = true; }
        if step % 5 > 0 { continue; }
        let mut fresh = opened(root);
        ready(&mut store, root);
        let (kept, anew) = (store.index().unwrap(), fresh.index().unwrap());
        assert_eq!(kept.rows(None, 30, |_| false), anew.rows(None, 30, |_| false), "step {step}");
        for group in [Group::All, Group::Open, Group::Settled, Group::Roots, Group::Delegated] {
            let window = |index: &Index| { let w = index.window(group, 4, &[], &Beside::default()); (w.rows, w.more, w.total) };
            assert_eq!(window(kept), window(anew), "step {step}: {group:?}");
        }
        for n in 0..24 {
            let id = format!("s{n:02}");
            assert_eq!(kept.rows(Some(&id), 30, |_| false), anew.rows(Some(&id), 30, |_| false), "step {step}: under {id}");
            let ask = |index: &Index| (index.requested(Some(&id), &format!("ask-{id}"), |_| false), index.named(Name::Title, &id));
            assert_eq!(ask(kept), ask(anew));
        }
        fresh.reads.clear();
    }
}

#[test]
fn a_session_added_after_an_empty_sample_is_a_change() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path();
    let mut store = opened(root);
    let place = store.index().unwrap().place_now();
    store.feed = None;
    manifest(root, "first", "claude", None, None);
    ready_since(&mut store, root, Some(monotonic()));
    assert_eq!(store.index().unwrap().since(place), ["first"]);
}
