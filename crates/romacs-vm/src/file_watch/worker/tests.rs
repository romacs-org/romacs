use super::*;
use crate::file_watch::table::{Action, Client, Target};
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::time::{Duration, Instant};

fn spec(path: &Path, name: Option<&[u8]>) -> Spec {
    let dir = path.as_os_str().as_bytes().to_vec();
    let target = match name {
        Some(name) => Target::File { dir, name: name.to_vec() },
        None => Target::Directory(dir),
    };
    Spec { target, change: true, attributes: true, client: Client::Callback }
}

pub(in crate::file_watch) fn subscribe(watch: &mut FileWatch, path: &Path, name: Option<&[u8]>) -> WatchId {
    watch.add(spec(path, name)).unwrap()
}

pub(in crate::file_watch) fn expect_event(watch: &mut FileWatch, id: WatchId, action: Action, path: &Path) {
    let limit = Instant::now() + Duration::from_secs(5);
    loop {
        // Read before taking: a stop seen here was queued under the same lock.
        let live = watch.valid(id);
        let deliveries = watch.take_deliveries();
        if deliveries.iter().any(|d| d.id == id && d.action == action && d.file == path.as_os_str().as_bytes()) {
            return;
        }
        assert!(live && Instant::now() < limit, "missing {action:?} for {path:?}: {deliveries:?}");
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn removing_a_watch_keeps_the_others_in_its_directory() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let (a, b) = (dir.join("a"), dir.join("b"));
    fs::write(&a, "x").unwrap();
    fs::write(&b, "x").unwrap();
    let mut watch = FileWatch::default();
    let whole = subscribe(&mut watch, dir, None);
    let first = subscribe(&mut watch, dir, Some(b"a"));
    let second = subscribe(&mut watch, dir, Some(b"b"));

    watch.remove(whole);
    fs::write(&a, "changed").unwrap();
    expect_event(&mut watch, first, Action::Changed, &a);
    watch.remove(first);
    fs::write(&b, "changed").unwrap();
    expect_event(&mut watch, second, Action::Changed, &b);
    watch.remove(second);
    assert!(watch.is_empty());
}

#[test]
fn a_file_that_leaves_keeps_the_others_in_its_directory() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let (a, b) = (dir.join("a"), dir.join("b"));
    fs::write(&a, "x").unwrap();
    fs::write(&b, "x").unwrap();
    let mut watch = FileWatch::default();
    let first = subscribe(&mut watch, dir, Some(b"a"));
    let second = subscribe(&mut watch, dir, Some(b"b"));

    fs::rename(&a, dir.join("moved")).unwrap();
    expect_event(&mut watch, first, Action::Stopped, &a);
    assert!(!watch.valid(first));
    fs::write(&b, "changed").unwrap();
    expect_event(&mut watch, second, Action::Changed, &b);
    fs::remove_file(&b).unwrap();
    expect_event(&mut watch, second, Action::Stopped, &b);
    assert!(watch.is_empty());
}

#[test]
fn a_failed_reader_stops_every_watch_and_cannot_reach_the_next() {
    let (one, two) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let file = two.path().join("f");
    fs::write(&file, "x").unwrap();
    let mut watch = FileWatch::default();
    let ids = [
        subscribe(&mut watch, one.path(), None),
        subscribe(&mut watch, two.path(), None),
        subscribe(&mut watch, two.path(), Some(b"f")),
    ];
    let state = Arc::clone(&watch.worker.as_ref().unwrap().state);
    state.fail();
    assert!(ids.iter().all(|&id| !watch.valid(id)));
    assert!(watch.is_watching(), "main still has to hear of it");
    assert!(watch.add(spec(two.path(), None)).is_err(), "no watch goes to a dead reader");

    let mut stopped: Vec<_> = watch.take_deliveries().iter().map(|d| (d.id, d.action)).collect();
    stopped.sort_unstable_by_key(|&(id, _)| id);
    assert_eq!(stopped, ids.map(|id| (id, Action::Stopped)));
    assert!(watch.is_empty());
    // Main waits for it only where a fork could follow (`stop_worker`).
    let limit = Instant::now() + Duration::from_secs(5);
    while !crate::host::forks_possible() && Arc::strong_count(&state) > 1 && Instant::now() < limit {
        std::thread::sleep(Duration::from_millis(1));
    }
    assert_eq!(Arc::strong_count(&state), 1, "the old thread has ended");

    let again = subscribe(&mut watch, two.path(), Some(b"f"));
    assert!(again > ids[2]);
    state.fail();
    assert!(watch.valid(again));
    fs::write(&file, "changed").unwrap();
    expect_event(&mut watch, again, Action::Changed, &file);
}

#[test]
fn stopped_reader_without_deliveries_restarts_on_add() {
    let dir = tempfile::tempdir().unwrap();
    let mut watch = FileWatch::default();
    watch.ensure_worker().unwrap();
    let previous = Arc::clone(&watch.worker.as_ref().unwrap().state);
    previous.stop.store(true, Ordering::Release);
    let id = watch
        .add(Spec {
            target: Target::Directory(dir.path().as_os_str().as_bytes().to_vec()),
            change: true,
            attributes: false,
            client: Client::Callback,
        })
        .unwrap();
    assert!(watch.valid(id));
    assert!(!Arc::ptr_eq(&previous, &watch.worker.as_ref().unwrap().state));
    watch.remove(id);
    assert!(watch.is_empty());
}

#[test]
fn watch_ids_never_recycle_across_worker_restarts() {
    let dir = std::env::temp_dir().join(format!("romacs-fw-id-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let dir_bytes = dir.as_os_str().as_bytes().to_vec();
    let spec = || Spec {
        target: Target::Directory(dir_bytes.clone()),
        change: true,
        attributes: false,
        client: Client::Callback,
    };
    let mut fw = FileWatch::default();
    let id1 = fw.add(spec()).unwrap();
    fw.remove(id1);
    assert!(fw.is_empty(), "worker stops when last watch leaves");

    let id2 = fw.add(spec()).unwrap();
    assert!(id2 > id1, "replacement watch must get a fresh VM-lifetime ID");
    // Removing the stale stopped ID must not touch the new watch.
    fw.remove(id1);
    assert!(fw.valid(id2));
    fw.remove(id2);
    let _ = std::fs::remove_dir(&dir);
}
