//! What the client's cache may keep: an answer outlives its time only while
//! the agent tells of every change to it. Entries expire at once here, so
//! whatever the cache still serves, it serves on the agent's promise.
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::Path;
use std::thread;
use std::time::{Duration, Instant};

use romacs_remote::client::RemoteManager;
use romacs_remote_proto::msg::WatchEventKind;
use romacs_remote_proto::path::{RemotePath, parse_remote_path};

fn remote(path: &Path) -> RemotePath {
    parse_remote_path(&format!("/mock:cache:{}", path.display())).expect("remote name")
}

fn size(mgr: &RemoteManager, path: &Path) -> Option<u64> {
    mgr.stat(&remote(path), false, &mut || false).expect("stat").map(|attr| attr.size)
}

/// Wait for a push: a change made here takes a moment to be told.
fn soon(what: &str, mut holds: impl FnMut() -> bool) {
    let end = Instant::now() + Duration::from_secs(5);
    while !holds() {
        assert!(Instant::now() < end, "{what}");
        thread::sleep(Duration::from_millis(10));
    }
}

/// Let the pushes of earlier changes arrive, as only a quiet call is kept.
fn settle() {
    thread::sleep(Duration::from_millis(250));
}

#[test]
fn a_watched_file_costs_one_call_until_it_changes() {
    let (mgr, dir) = (RemoteManager::new(Duration::ZERO), tempfile::tempdir().expect("tempdir"));
    let file = dir.path().join("f");
    fs::write(&file, "1").expect("write");
    let sent = |mgr: &RemoteManager| mgr.summaries()[0].rpcs_sent;
    assert_eq!(size(&mgr, &file), Some(1));
    let once = sent(&mgr);
    assert_eq!(size(&mgr, &file), Some(1));
    assert_eq!(sent(&mgr) == once, cfg!(target_os = "linux"), "only an agent that watches makes a promise");
    fs::write(&file, "12").expect("write");
    soon("the change is told", || size(&mgr, &file) == Some(2));
}

#[test]
fn a_directory_past_the_watch_limit_is_not_trusted() {
    let (mgr, dir) = (RemoteManager::new(Duration::ZERO), tempfile::tempdir().expect("tempdir"));
    let files: Vec<_> = (0..300).map(|i| dir.path().join(i.to_string()).join("f")).collect();
    for file in &files {
        fs::create_dir(file.parent().expect("parent")).expect("mkdir");
        fs::write(file, "1").expect("write");
    }
    for file in &files {
        assert_eq!(size(&mgr, file), Some(1));
    }
    fs::write(&files[299], "12").expect("write");
    soon("a change nobody watches is seen", || size(&mgr, &files[299]) == Some(2));
}

#[test]
fn a_directory_made_anew_is_watched_anew() {
    let (mgr, dir) = (RemoteManager::new(Duration::ZERO), tempfile::tempdir().expect("tempdir"));
    let (sub, moved) = (dir.path().join("sub"), dir.path().join("moved"));
    let file = sub.join("f");
    for remake in [&(|| fs::remove_dir_all(&sub)) as &dyn Fn() -> _, &|| fs::rename(&sub, &moved)] {
        fs::create_dir_all(&sub).expect("mkdir");
        fs::write(&file, "1").expect("write");
        soon("the first one is seen", || size(&mgr, &file) == Some(1));
        remake().expect("replace");
        fs::create_dir(&sub).expect("mkdir");
        fs::write(&file, "12").expect("write");
        soon("the new one is seen", || size(&mgr, &file) == Some(2));
        settle();
        assert_eq!(size(&mgr, &file), Some(2));
        fs::write(&file, "123").expect("write");
        soon("a change in the new one is told", || size(&mgr, &file) == Some(3));
        fs::write(&file, "1").expect("write");
    }
}

#[test]
fn a_file_behind_a_link_is_not_trusted() {
    let (mgr, dir) = (RemoteManager::new(Duration::ZERO), tempfile::tempdir().expect("tempdir"));
    let (real, link) = (dir.path().join("real"), dir.path().join("links/link"));
    fs::create_dir(dir.path().join("links")).expect("mkdir");
    fs::write(&real, "old").expect("write");
    symlink(&real, &link).expect("symlink");
    let text = || mgr.read_file(&remote(&link), 0, None, &mut || false).expect("read").0;
    assert_eq!(text(), b"old");
    fs::write(&real, "new!").expect("write");
    soon("the target's change is seen", || text() == b"new!");
    let followed = mgr.stat(&remote(&link), true, &mut || false).expect("stat").expect("attributes");
    assert_eq!(followed.size, 4);
}

#[test]
fn a_directorys_own_attributes_are_not_trusted_from_above() {
    let (mgr, dir) = (RemoteManager::new(Duration::ZERO), tempfile::tempdir().expect("tempdir"));
    let sub = dir.path().join("sub");
    fs::create_dir(&sub).expect("mkdir");
    let changed = |mgr: &RemoteManager| {
        let attr = mgr.stat(&remote(&sub), false, &mut || false).expect("stat").expect("attributes");
        (attr.mtime_sec, attr.mtime_nsec)
    };
    mgr.read_dir(&remote(dir.path()), true, &mut || false).expect("listing");
    let before = changed(&mgr);
    settle();
    fs::write(sub.join("new"), "").expect("write");
    soon("its new time is seen", || changed(&mgr) != before);
}

#[test]
fn a_watch_of_the_clients_own_leaves_the_cache_its_events() {
    let (mgr, dir) = (RemoteManager::new(Duration::ZERO), tempfile::tempdir().expect("tempdir"));
    let file = dir.path().join("f");
    fs::write(&file, "1").expect("write");
    let mode = |mgr: &RemoteManager| mgr.stat(&remote(&file), false, &mut || false).expect("stat").expect("attributes").mode & 0o777;
    fs::set_permissions(&file, fs::Permissions::from_mode(0o644)).expect("chmod");
    assert_eq!(mode(&mgr), 0o644);
    if mgr.watch_add(&remote(dir.path()), false, &mut || false).is_err() {
        return; // No file watcher on this system (`server/watch_none.rs`).
    }
    fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).expect("chmod");
    soon("the mode change is told", || mode(&mgr) == 0o600);
    settle();
    assert!(mgr.drain_watch_events().is_empty(), "the client asked for no attribute changes");
}

#[test]
fn a_file_with_another_name_is_not_trusted() {
    let (mgr, dir) = (RemoteManager::new(Duration::ZERO), tempfile::tempdir().expect("tempdir"));
    let (here, elsewhere) = (dir.path().join("a/f"), dir.path().join("b/g"));
    for file in [&here, &elsewhere] {
        fs::create_dir(file.parent().expect("parent")).expect("mkdir");
    }
    fs::write(&here, "old").expect("write");
    fs::hard_link(&here, &elsewhere).expect("link");
    let text = || mgr.read_file(&remote(&here), 0, None, &mut || false).expect("read").0;
    assert_eq!((size(&mgr, &here), text()), (Some(3), b"old".to_vec()));
    fs::write(&elsewhere, "newer").expect("write");
    assert_eq!((size(&mgr, &here), text()), (Some(5), b"newer".to_vec()));
    // Nor are the attributes that a listing tells.
    mgr.read_dir(&remote(&dir.path().join("a")), true, &mut || false).expect("listing");
    fs::write(&elsewhere, "newest").expect("write");
    assert_eq!(size(&mgr, &here), Some(6));
}

#[test]
fn a_file_given_another_name_is_no_longer_trusted() {
    let (mgr, dir) = (RemoteManager::new(Duration::ZERO), tempfile::tempdir().expect("tempdir"));
    let (here, elsewhere) = (dir.path().join("f"), dir.path().join("b/g"));
    fs::create_dir(dir.path().join("b")).expect("mkdir");
    fs::write(&here, "old").expect("write");
    settle();
    assert_eq!(size(&mgr, &here), Some(3));
    let target = here.to_string_lossy();
    mgr.hard_link(&target, &remote(&elsewhere), false, &mut || false).expect("link");
    fs::write(&elsewhere, "newer").expect("write");
    assert_eq!(size(&mgr, &here), Some(5));
}

/// Each connection's agent numbers its own watches.
#[test]
fn a_watch_of_a_lost_connection_is_not_a_later_one() {
    let (mgr, dir) = (RemoteManager::new(Duration::ZERO), tempfile::tempdir().expect("tempdir"));
    let watch = || mgr.watch_add(&remote(dir.path()), false, &mut || false);
    let Ok((key, old)) = watch() else {
        return; // No file watcher on this system (`server/watch_none.rs`).
    };
    assert!(mgr.disconnect(&key));
    let (_, new) = watch().expect("watch");
    assert_ne!(old, new);
    mgr.watch_remove(&key, old);
    mgr.ping_us(&remote(dir.path()), &mut || false).expect("the removal is done");
    fs::write(dir.path().join("f"), "").expect("write");
    soon("the new watch lives on", || mgr.drain_watch_events().iter().any(|event| event.watch_id == new));
}

/// Whoever ends the connection, its watches hear of it last and once.
#[test]
fn a_lost_connection_stops_its_watches() {
    let (mgr, dir) = (RemoteManager::new(Duration::ZERO), tempfile::tempdir().expect("tempdir"));
    let watch = || mgr.watch_add(&remote(dir.path()), false, &mut || false);
    let Ok((key, removed)) = watch() else {
        return; // No file watcher on this system (`server/watch_none.rs`).
    };
    mgr.watch_remove(&key, removed);
    let (_, lost) = watch().expect("watch");
    assert!(mgr.disconnect(&key));
    let mut events = Vec::new();
    soon("the watch is stopped", || {
        events.extend(mgr.drain_watch_events());
        !events.is_empty()
    });
    settle();
    events.extend(mgr.drain_watch_events());
    let told: Vec<_> = events.iter().map(|event| (event.watch_id, event.kind, event.path.as_str())).collect();
    assert_eq!(told, [(lost, WatchEventKind::Stopped, dir.path().to_str().expect("path"))]);
}
