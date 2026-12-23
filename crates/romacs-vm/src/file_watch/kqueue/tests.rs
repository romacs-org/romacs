use super::*;
use crate::file_watch::worker::tests::{expect_event, subscribe};
use crate::file_watch::{Action, FileWatch};
use std::fs;
use std::os::unix::net::UnixListener;
use std::time::{Duration, Instant};

#[test]
fn fifo_and_socket_do_not_block_or_stop_regular_watches() {
    let tmp = tempfile::tempdir_in("/tmp").unwrap();
    let dir = tmp.path();
    assert!(std::process::Command::new("mkfifo").arg(dir.join("pipe")).status().unwrap().success());
    let _socket = UnixListener::bind(dir.join("sock")).unwrap();
    let (send, receive) = std::sync::mpsc::channel();
    let path = dir.to_owned();
    std::thread::spawn(move || {
        let mut watch = FileWatch::default();
        let id = subscribe(&mut watch, &path, None);
        send.send((watch, id)).unwrap();
    });
    let (mut watch, id) = receive.recv_timeout(Duration::from_secs(5)).unwrap();
    let file = dir.join("child");
    fs::write(&file, "first").unwrap();
    expect_event(&mut watch, id, Action::Created, &file);
    let _later = UnixListener::bind(dir.join("second")).unwrap();
    expect_event(&mut watch, id, Action::Created, &dir.join("second"));
    fs::write(&file, "second").unwrap();
    expect_event(&mut watch, id, Action::Changed, &file);
    watch.remove(id);
    assert!(watch.is_empty());
}

#[test]
fn thousand_children_under_256_descriptors_keep_explicit_watches() {
    use rustix::process::{Resource, getrlimit, setrlimit};
    if !crate::alone_tests::in_child() {
        return;
    }
    let mut limit = getrlimit(Resource::Nofile);
    limit.current = Some(256);
    setrlimit(Resource::Nofile, limit).unwrap();
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    for i in 0..1000 {
        fs::write(dir.join(i.to_string()), "x").unwrap();
    }
    let mut watch = FileWatch::default();
    let id = subscribe(&mut watch, dir, None);
    let explicit = subscribe(&mut watch, dir, Some(b"0"));
    fs::write(dir.join("999"), "updated").unwrap();
    expect_event(&mut watch, id, Action::Changed, &dir.join("999"));
    fs::rename(dir.join("999"), dir.join("moved")).unwrap();
    expect_event(&mut watch, id, Action::Renamed, &dir.join("999"));
    watch.remove(id);
    fs::write(dir.join("0"), "new").unwrap();
    expect_event(&mut watch, explicit, Action::Changed, &dir.join("0"));
    watch.remove(explicit);
    assert!(watch.is_empty());
}

/// Files watched by name are as many as the user opens: past the share
/// they are sampled, and the session can still open what it needs.
#[test]
fn many_explicit_watches_leave_descriptors_and_still_deliver() {
    use rustix::process::{Resource, getrlimit, setrlimit};
    if !crate::alone_tests::in_child() {
        return;
    }
    let mut limit = getrlimit(Resource::Nofile);
    limit.current = Some(256);
    setrlimit(Resource::Nofile, limit).unwrap();
    let tmp = tempfile::tempdir().unwrap();
    let mut watch = FileWatch::default();
    let mut files = Vec::new();
    for i in 0..300 {
        let dir = tmp.path().join(format!("d{}", i % 20));
        fs::create_dir_all(&dir).unwrap();
        let name = format!("f{i}");
        fs::write(dir.join(&name), "x").unwrap();
        files.push((subscribe(&mut watch, &dir, Some(name.as_bytes())), dir.join(name)));
    }
    let open = fs::read_dir("/dev/fd").unwrap().count();
    assert!(open < 160, "{open} descriptors open under a limit of 256");
    let held: Vec<File> = (0..80).map(|_| File::open("/dev/null").unwrap()).collect();
    drop(held);
    for at in [0, 150, 299] {
        let (id, path) = &files[at];
        fs::write(path, "changed").unwrap();
        expect_event(&mut watch, *id, Action::Changed, path);
    }
    // What a closed file held serves another.
    for (id, _) in &files[..200] {
        watch.remove(*id);
    }
    let again = subscribe(&mut watch, tmp.path(), Some(b"d0"));
    assert!(watch.valid(again));
    watch.remove(again);
    for (id, _) in &files[200..] {
        watch.remove(*id);
    }
    assert!(watch.is_empty());
}

#[test]
fn descriptor_pressure_bounds_small_dirs_and_delivers_explicit_samples() {
    use rustix::process::{Resource, getrlimit, setrlimit};
    if !crate::alone_tests::in_child() {
        return;
    }
    let mut limit = getrlimit(Resource::Nofile);
    limit.current = Some(96);
    setrlimit(Resource::Nofile, limit).unwrap();
    let tmp = tempfile::tempdir().unwrap();
    let mut dirs = Vec::new();
    for d in 0..8 {
        let sub = tmp.path().join(format!("d{d}"));
        fs::create_dir(&sub).unwrap();
        for f in 0..16 {
            fs::write(sub.join(format!("f{f}")), "x").unwrap();
        }
        dirs.push(sub);
    }
    let mut watch = FileWatch::default();
    let mut ids = Vec::new();
    for sub in &dirs {
        ids.push(subscribe(&mut watch, sub, None));
    }
    let sampled = dirs[7].join("f14");
    let target = dirs[7].join("f15");
    let explicit = subscribe(&mut watch, &dirs[7], Some(b"f15"));
    fs::write(&sampled, "dir-updated").unwrap();
    expect_event(&mut watch, ids[7], Action::Changed, &sampled);
    fs::write(&target, "explicit-updated").unwrap();
    expect_event(&mut watch, explicit, Action::Changed, &target);
    watch.remove(explicit);
    for id in ids {
        watch.remove(id);
    }
    assert!(watch.is_empty());
}

#[test]
fn refresh_retries_after_temporary_descriptor_pressure_and_delivers_changes() {
    use rustix::process::{Resource, getrlimit, setrlimit};
    if !crate::alone_tests::in_child() {
        return;
    }
    let mut limit = getrlimit(Resource::Nofile);
    limit.current = Some(64);
    setrlimit(Resource::Nofile, limit).unwrap();
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let before = dir.join("before");
    let after = dir.join("after");
    fs::write(&before, "x").unwrap();

    let mut watch = FileWatch::default();
    let dir_id = subscribe(&mut watch, dir, None);
    // Keep an explicit watch on "before" so shedding opportunistic directory
    // children frees zero descriptors, forcing refresh_dir to hit EMFILE.
    let file_id = subscribe(&mut watch, dir, Some(b"before"));

    let mut held = Vec::new();
    loop {
        match File::open("/dev/null") {
            Ok(file) => held.push(file),
            Err(err) if is_fd_pressure(&err) => break,
            Err(err) => panic!("unexpected open error while exhausting descriptors: {err}"),
        }
    }

    // rename(2) opens no file descriptor while triggering kqueue NOTE_WRITE on dir.
    fs::rename(&before, &after).unwrap();

    let wait_limit = Instant::now() + Duration::from_secs(3);
    loop {
        let pending = {
            let shared = watch.worker.as_ref().unwrap().state.lock();
            let wd = shared.table.wd_for_dir(dir.as_os_str().as_bytes()).unwrap();
            let entry = &shared.backend.dirs[&wd];
            entry.refresh_retry.is_pending() && entry.timer_active
        };
        if pending {
            break;
        }
        assert!(Instant::now() < wait_limit, "expected refresh_retry to arm under EMFILE");
        std::thread::sleep(Duration::from_millis(10));
    }

    // Release pressure with no further filesystem events; timer retry must deliver the rename.
    drop(held);
    expect_event(&mut watch, dir_id, Action::Renamed, &before);
    assert!(watch.valid(dir_id));
    assert!(!watch.valid(file_id));
    {
        let shared = watch.worker.as_ref().unwrap().state.lock();
        let wd = shared.table.wd_for_dir(dir.as_os_str().as_bytes()).unwrap();
        let entry = &shared.backend.dirs[&wd];
        assert!(!entry.refresh_retry.is_pending());
        assert!(!entry.timer_active);
    }
    watch.remove(dir_id);
    assert!(watch.is_empty());
}

#[test]
fn old_registration_and_parent_link_count_do_not_notify() {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path();
    fs::write(path.join("a"), "x").unwrap();
    fs::write(path.join("b"), "x").unwrap();
    let mut watch = FileWatch::default();
    let keep = subscribe(&mut watch, path, Some(b"a"));
    let old = subscribe(&mut watch, path, Some(b"b"));
    let (wd, token) = {
        let shared = watch.worker.as_ref().unwrap().state.lock();
        let wd = shared.table.wd_for_dir(path.as_os_str().as_bytes()).unwrap();
        (wd, shared.backend.dirs[&wd].children[b"b".as_slice()].0)
    };
    watch.remove(old);
    let new = subscribe(&mut watch, path, Some(b"b"));
    let shared = watch.worker.as_ref().unwrap().state.lock();
    assert!(shared.table.valid(keep) && shared.table.valid(new));
    assert_eq!(shared.table.wd_for_dir(path.as_os_str().as_bytes()), Some(wd));
    let dir = &shared.backend.dirs[&wd];
    assert_ne!(dir.children[b"b".as_slice()].0, token);
    let mut out = Vec::new();
    let mut dirty = HashSet::new();
    observe(dir, wd, token, libc::NOTE_WRITE, &mut out, &mut dirty);
    observe(dir, wd, 0, libc::NOTE_LINK, &mut out, &mut dirty);
    assert!(out.is_empty() && dirty.is_empty());
}

#[test]
fn directory_revoke_stops_without_delete_and_preserves_delete_or_rename() {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path();
    let mut watch = FileWatch::default();
    subscribe(&mut watch, path, None);
    let shared = watch.worker.as_ref().unwrap().state.lock();
    let wd = shared.table.wd_for_dir(path.as_os_str().as_bytes()).unwrap();
    let dir = &shared.backend.dirs[&wd];

    for (notes, expected) in [
        (libc::NOTE_REVOKE, IN_UNMOUNT),
        (libc::NOTE_REVOKE | libc::NOTE_ATTRIB | libc::NOTE_WRITE, IN_UNMOUNT),
        (libc::NOTE_DELETE | libc::NOTE_REVOKE, IN_DELETE_SELF),
        (libc::NOTE_RENAME | libc::NOTE_REVOKE, IN_DELETE_SELF),
    ] {
        let mut records = Vec::new();
        let mut dirty = HashSet::new();
        observe(dir, wd, 0, notes, &mut records, &mut dirty);
        assert!(dirty.is_empty());
        assert_eq!(records.len(), 1);
        assert_eq!(records[0].mask, expected);
    }
}

#[test]
fn a_directory_watch_that_leaves_closes_all_but_files_watched_by_name() {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path();
    for name in ["a", "b", "c"] {
        fs::write(path.join(name), "x").unwrap();
    }
    let mut watch = FileWatch::default();
    let whole = subscribe(&mut watch, path, None);
    let file = subscribe(&mut watch, path, Some(b"a"));
    let open = |watch: &FileWatch| {
        let shared = watch.worker.as_ref().unwrap().state.lock();
        let wd = shared.table.wd_for_dir(path.as_os_str().as_bytes()).unwrap();
        let mut names: Vec<_> = shared.backend.dirs[&wd].children.keys().cloned().collect();
        names.sort_unstable();
        names
    };
    assert_eq!(open(&watch), [b"a", b"b", b"c"]);
    watch.remove(whole);
    assert_eq!(open(&watch), [b"a"]);
    watch.remove(file);
    assert!(watch.is_empty());
}

#[test]
fn a_queue_that_cannot_be_read_ends_the_loop_with_its_error() {
    let mut watch = FileWatch::default();
    let tmp = tempfile::tempdir().unwrap();
    let id = subscribe(&mut watch, tmp.path(), None);
    let null = || File::open("/dev/null").unwrap();
    let state = &watch.worker.as_ref().unwrap().state;
    assert!(watch_loop(state, &OwnedFd::from(null()), &null()).is_err());
    watch.remove(id);
}

fn rereading(watch: &FileWatch, dir: &Path) -> Rereading {
    let shared = watch.worker.as_ref().unwrap().state.lock();
    let wd = shared.table.wd_for_dir(dir.as_os_str().as_bytes()).unwrap();
    let Directory { device, registered, .. } = shared.backend.dirs[&wd];
    Rereading { wd, path: dir.to_owned(), device, retried: false, registered }
}

/// The listing is read with no lock held, so main can change the watches
/// meanwhile: what it dropped is not told, and what it kept is told once.
#[test]
fn a_listing_read_off_the_lock_reaches_only_the_watches_still_there() {
    let tmp = tempfile::tempdir().unwrap();
    let (kept, dropped) = (tmp.path().join("kept"), tmp.path().join("dropped"));
    let mut watch = FileWatch::default();
    let ids = [&kept, &dropped].map(|dir| {
        fs::create_dir(dir).unwrap();
        subscribe(&mut watch, dir, None)
    });
    let changed = [&kept, &dropped].map(|dir| rereading(&watch, dir)).into();
    watch.remove(ids[1]);
    for dir in [&kept, &dropped] {
        fs::write(dir.join("f"), "x").unwrap();
    }
    reread(&watch.worker.as_ref().unwrap().state, changed);
    expect_event(&mut watch, ids[0], Action::Created, &kept.join("f"));
    assert!(!watch.valid(ids[1]));
    assert!(watch.take_deliveries().iter().all(|d| d.id == ids[0] && d.action != Action::Created));
    watch.remove(ids[0]);
    assert!(watch.is_empty());
}

/// A listing without the file says nothing of a watch added since.
#[test]
fn a_listing_from_before_a_watch_was_added_again_is_refused() {
    let tmp = tempfile::tempdir().unwrap();
    let file = tmp.path().join("f");
    fs::write(&file, "x").unwrap();
    let mut watch = FileWatch::default();
    let whole = subscribe(&mut watch, tmp.path(), None);
    let old = subscribe(&mut watch, tmp.path(), Some(b"f"));
    let mut outdated = vec![rereading(&watch, tmp.path())];
    watch.remove(old);
    let new = subscribe(&mut watch, tmp.path(), Some(b"f"));
    let state = Arc::clone(&watch.worker.as_ref().unwrap().state);
    assert!(!apply(&state, &mut outdated, vec![Ok(Listing::new())]));
    assert!(watch.valid(new) && watch.valid(whole));
    assert!(watch.take_deliveries().is_empty());
    reread(&state, outdated);
    assert!(watch.valid(new), "the listing made since has the file");
    fs::write(&file, "later").unwrap();
    expect_event(&mut watch, new, Action::Changed, &file);
    watch.remove(new);
    watch.remove(whole);
    assert!(watch.is_empty());
}

/// A file replaced by one nobody may read is still watched, by its metadata,
/// and so are the others of its directory. No watch of the whole directory
/// here: it can turn sampling on by itself.
#[test]
fn a_named_file_that_cannot_be_opened_is_sampled_and_stops_no_watch() {
    use std::os::unix::fs::PermissionsExt;
    let tmp = tempfile::tempdir().unwrap();
    let (dir, new) = (tmp.path().join("dir"), tmp.path().join("new"));
    let (named, other) = (dir.join("named"), dir.join("other"));
    fs::create_dir(&dir).unwrap();
    fs::write(&named, "x").unwrap();
    fs::write(&other, "x").unwrap();
    let mut watch = FileWatch::default();
    let file = subscribe(&mut watch, &dir, Some(b"named"));
    let second = subscribe(&mut watch, &dir, Some(b"other"));
    let mut writer = File::create(&new).unwrap();
    writer.set_permissions(fs::Permissions::from_mode(0o000)).unwrap();
    fs::rename(&new, &named).unwrap();
    expect_event(&mut watch, file, Action::Changed, &named);
    watch.take_deliveries();
    std::io::Write::write_all(&mut writer, b"later").unwrap();
    expect_event(&mut watch, file, Action::Changed, &named);
    fs::write(&other, "later").unwrap();
    expect_event(&mut watch, second, Action::Changed, &other);
    assert!(watch.valid(file) && watch.valid(second));
    watch.remove(file);
    watch.remove(second);
    assert!(watch.is_empty());
}
