//! What the client's cache may keep: an answer outlives its time only while
//! the agent tells of every change to it. With no time of their own, entries
//! are served on the agent's promise alone. With `LONG`, only a change that is
//! told or made from here ends them.
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use romacs_remote::FALLBACK_PYTHON_AGENT;
use romacs_remote::client::RemoteManager;
use romacs_remote::client::cache::{CachedDir, RemoteCache};
use romacs_remote::client::conn::RemoteConn;
use romacs_remote::client::link::Link;
use romacs_remote::server::{fs::stat_path, serve_stream};
use romacs_remote_proto::frame::{read_frame, read_handshake, write_frame, write_handshake};
use romacs_remote_proto::msg::{DirEntry, Event, FileAttr, FileKind, Frame, OpenProbeResult, Request, Response, RpcError, WatchEventKind};
use romacs_remote_proto::path::{RemotePath, parse_remote_path};

/// Longer than any test.
const LONG: Duration = Duration::from_mins(5);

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

/// One of each kind of name a directory may hold, in DIR.
fn fill(dir: &Path) {
    fs::write(dir.join("file"), "text").expect("write");
    fs::write(dir.join("linked"), "text").expect("write");
    fs::hard_link(dir.join("linked"), dir.join("again")).expect("link");
    fs::create_dir(dir.join("sub")).expect("mkdir");
    for (target, name) in [("file", "to-file"), ("sub", "to-sub"), ("missing", "to-none")] {
        symlink(target, dir.join(name)).expect("symlink");
    }
}

fn follow(mgr: &RemoteManager, path: &Path) -> Option<FileAttr> {
    mgr.stat(&remote(path), true, &mut || false).expect("stat")
}

/// What NAME in DIR leads to, and the calls it took to tell.
fn followed(mgr: &RemoteManager, dir: &Path, name: &str) -> (Option<FileKind>, u64) {
    let sent = || mgr.summaries()[0].rpcs_sent;
    let before = sent();
    let kind = follow(mgr, &dir.join(name)).map(|attr| attr.kind);
    (kind, sent() - before)
}

#[test]
fn after_a_listing_only_a_link_costs_a_call_to_follow() {
    let (mgr, dir) = (RemoteManager::new(LONG), tempfile::tempdir().expect("tempdir"));
    fill(dir.path());
    mgr.read_dir(&remote(dir.path()), true, &mut || false).expect("listing");
    for (name, kind, calls) in [
        ("file", Some(FileKind::Regular), 0),
        ("linked", Some(FileKind::Regular), 0),
        ("sub", Some(FileKind::Directory), 0),
        ("sub/", Some(FileKind::Directory), 0),
        ("to-file", Some(FileKind::Regular), 1),
        ("to-sub", Some(FileKind::Directory), 1),
        ("to-sub/", Some(FileKind::Directory), 1),
        ("to-none", None, 1),
        ("file/", None, 1),
    ] {
        assert_eq!(followed(&mgr, dir.path(), name), (kind, calls), "{name}");
    }
}

#[test]
fn what_a_link_leads_to_does_not_tell_of_the_link() {
    let (mgr, dir) = (RemoteManager::new(LONG), tempfile::tempdir().expect("tempdir"));
    fill(dir.path());
    let link = dir.path().join("to-file");
    assert_eq!(follow(&mgr, &link).expect("attributes").kind, FileKind::Regular);
    let link = mgr.stat(&remote(&link), false, &mut || false).expect("stat");
    assert_eq!(link.expect("attributes").kind, FileKind::Symlink);
}

/// A listing's word on what its names lead to has no promise, whatever the
/// agent watches.
#[test]
fn a_listing_past_its_time_answers_for_no_name() {
    let (mgr, dir) = (RemoteManager::new(Duration::ZERO), tempfile::tempdir().expect("tempdir"));
    fill(dir.path());
    mgr.read_dir(&remote(dir.path()), true, &mut || false).expect("listing");
    let calls = ["file", "linked", "sub", "sub/"].map(|name| followed(&mgr, dir.path(), name).1);
    assert_eq!(calls, [1; 4]);
}

/// No watch of a directory tells that a file in it got a name in another, nor
/// of a write by that one.
#[test]
fn a_listed_file_given_another_name_elsewhere_is_not_trusted() {
    let (mgr, dir) = (RemoteManager::new(Duration::ZERO), tempfile::tempdir().expect("tempdir"));
    let (here, elsewhere) = (dir.path().join("a/f"), dir.path().join("b/g"));
    for file in [&here, &elsewhere] {
        fs::create_dir(file.parent().expect("parent")).expect("mkdir");
    }
    fs::write(&here, "old").expect("write");
    let listing = mgr.read_dir(&remote(&dir.path().join("a")), true, &mut || false).expect("listing");
    assert_eq!(listing.watched, cfg!(target_os = "linux"), "only Linux has a file watcher");
    fs::hard_link(&here, &elsewhere).expect("link");
    fs::write(&elsewhere, "newer").expect("write");
    assert_eq!(follow(&mgr, &here).map(|attr| (attr.size, attr.nlinks)), Some((5, 2)));
}

/// A connection to an agent of each kind.
fn agents() -> [Arc<RemoteConn>; 2] {
    let (ours, theirs) = UnixStream::pair().expect("socket pair");
    thread::spawn(move || serve_stream(theirs.try_clone().expect("clone"), theirs, 1));
    let (reader, link) = (ours.try_clone().expect("clone"), Link::socket(&ours).expect("link"));
    let native = RemoteConn::from_streams("native".into(), "pair".into(), reader, ours, link, LONG, Arc::new(|_| {}));
    let mut python = Command::new("python3");
    python.args(["-u", "-c", FALLBACK_PYTHON_AGENT]).stdin(Stdio::piped()).stdout(Stdio::piped());
    let mut python = python.spawn().expect("python3");
    let (stdin, stdout) = (python.stdin.take().expect("stdin"), python.stdout.take().expect("stdout"));
    let link = Link::child(python);
    let python = RemoteConn::from_streams("python".into(), "py3".into(), stdout, stdin, link, LONG, Arc::new(|_| {}));
    [native, python].map(|agent| agent.expect("greeting"))
}

#[test]
fn what_a_listing_answers_is_what_either_agent_would() {
    let dir = tempfile::tempdir().expect("tempdir");
    fill(dir.path());
    for agent in agents() {
        let path = dir.path().to_string_lossy().into_owned();
        let listing = agent.call(Request::ReadDir { path: path.clone(), with_attrs: true, watch: true }).expect("listing");
        let Response::DirListing { entries, uid_names, gid_names, watched } = listing else { panic!("no listing") };
        let names: Vec<_> = entries.iter().map(|entry| entry.name.clone()).filter(|name| !name.starts_with('.')).collect();
        agent.cache.lock().expect("cache").put_dir(&path, CachedDir { entries, uid_names, gid_names, watched });
        let mut answered = Vec::new();
        for name in names.iter().flat_map(|name| [name.clone(), format!("{name}/")]) {
            let path = format!("{path}/{name}");
            let Some(known) = agent.cache.lock().expect("cache").get_stat(&path, true) else { continue };
            let told = agent.call(Request::Stat { path, follow_links: true }).expect("stat");
            let Response::Stat { attr, .. } = told else { panic!("no attributes") };
            assert_eq!(known, attr, "{name} from {}", agent.key);
            answered.push(name);
        }
        assert_eq!(answered, ["again", "file", "linked", "sub", "sub/"], "{}", agent.key);
        agent.close();
    }
}

/// What a completion of the names in DIR with a predicate costs in calls.
fn completion(mgr: &RemoteManager, dir: &Path) -> u64 {
    let sent = || mgr.summaries()[0].rpcs_sent;
    let before = sent();
    let listing = mgr.read_dir(&remote(dir), true, &mut || false).expect("listing");
    for entry in listing.entries.iter().filter(|entry| !entry.name.starts_with('.')) {
        let directory = entry.attr.as_ref().is_some_and(|attr| attr.kind == FileKind::Directory);
        let name = if directory { format!("{}/", entry.name) } else { entry.name.clone() };
        assert!(follow(mgr, &dir.join(name)).is_some());
    }
    sent() - before
}

/// Whatever else is changed or doubted, no name costs a call of its own.
#[test]
fn a_completion_costs_one_listing_at_most() {
    let (mgr, dir) = (RemoteManager::new(LONG), tempfile::tempdir().expect("tempdir"));
    let (names, elsewhere) = (dir.path().join("names"), dir.path().join("elsewhere"));
    fs::create_dir(&names).expect("mkdir");
    for i in 0..48 {
        fs::write(names.join(format!("f{i}")), "").expect("write");
    }
    for i in 0..16 {
        fs::create_dir(names.join(format!("d{i}"))).expect("mkdir");
    }
    fs::write(&elsewhere, "").expect("write");
    mgr.ping_us(&remote(&names), &mut || false).expect("connection");
    let (first, again) = (completion(&mgr, &names), completion(&mgr, &names));
    mgr.invalidate(&remote(&elsewhere));
    let doubted_elsewhere = completion(&mgr, &names);
    mgr.invalidate(&remote(&names.join("f0")));
    let doubted_one = completion(&mgr, &names);
    mgr.write_file(&remote(&elsewhere), b"text".to_vec(), None, false, true, None, &mut || false).expect("write");
    let written_elsewhere = completion(&mgr, &names);
    assert_eq!([first, again, doubted_elsewhere, doubted_one, written_elsewhere], [1, 0, 0, 1, 1]);
}

/// A directory has two names, and a change to it may be told by either. One
/// made here may be of any file, so nothing is left of what names lead to.
#[test]
fn a_directory_is_forgotten_by_both_its_names() {
    const PATHS: [&str; 5] = ["/r/d", "/r/d/", "/r/d/f", "/r/d/e/", "/r/dd"];
    let attr = stat_path(Path::new("/"), false).expect("stat");
    let left = |change: &dyn Fn(&mut RemoteCache)| {
        let mut cache = RemoteCache::new(LONG);
        for (path, follow) in PATHS.iter().flat_map(|path| [(path, true), (path, false)]) {
            cache.put_stat(path, follow, attr.clone(), true);
        }
        change(&mut cache);
        [true, false].map(|follow| PATHS.into_iter().filter(|path| cache.get_stat(path, follow).is_some()).collect::<Vec<_>>())
    };
    let others = vec!["/r/d/f", "/r/d/e/", "/r/dd"];
    for name in ["/r/d", "/r/d/"] {
        // A push names a directory for a change to anything in it.
        assert_eq!(left(&|cache| cache.pushed_changes(&[name.to_owned()])), [others.clone(), others.clone()]);
        assert_eq!(left(&|cache| cache.pushed_unwatched(&[name.to_owned()])), [["/r/dd"], ["/r/dd"]]);
        assert_eq!(left(&|cache| cache.invalidate_path(name)), [Vec::new(), others.clone()]);
    }
}

/// Each change is read from the agent as it is told, until it ends what is
/// kept of both names. Silence fails the read.
#[test]
fn a_directory_changed_elsewhere_is_gone_by_both_its_names() {
    type Change = fn(&Path) -> std::io::Result<()>;
    let changes: [Change; 3] = [
        |sub| fs::remove_dir(sub),
        |sub| fs::rename(sub, sub.with_file_name("moved")),
        |sub| fs::remove_dir(sub).and_then(|()| fs::write(sub, "")),
    ];
    for change in changes {
        let dir = tempfile::tempdir().expect("tempdir");
        let sub = dir.path().join("sub");
        fs::create_dir(&sub).expect("mkdir");
        let (mut agent, theirs) = UnixStream::pair().expect("socket pair");
        agent.set_read_timeout(Some(Duration::from_secs(10))).expect("timeout");
        thread::spawn(move || serve_stream(theirs.try_clone().expect("clone"), theirs, 1));
        let (_, codec) = read_handshake(&mut agent).expect("greeting");
        write_handshake(&mut agent, codec).expect("greeting");
        let path = dir.path().to_string_lossy().into_owned();
        let op = Request::ReadDir { path: path.clone(), with_attrs: true, watch: true };
        write_frame(&mut agent, &Frame::Request { id: 1, op }, codec).expect("request");
        let listing = loop {
            let frame = read_frame(&mut agent, codec).expect("listing");
            if let Frame::Response { res: Response::DirListing { entries, uid_names, gid_names, watched }, .. } = frame {
                break CachedDir { entries, uid_names, gid_names, watched };
            }
        };
        assert_eq!(listing.watched, cfg!(target_os = "linux"), "only Linux has a file watcher");
        if !listing.watched {
            return; // Nothing will be told (`server/watch_none.rs`).
        }
        let mut cache = RemoteCache::new(LONG);
        cache.put_dir(&path, listing);
        let names = [format!("{path}/sub"), format!("{path}/sub/")];
        assert!(names.iter().all(|name| cache.get_stat(name, true).is_some()));
        change(&sub).expect("change");
        while names.iter().any(|name| cache.get_stat(name, true).is_some()) {
            if let Frame::Event(Event::CacheInvalidate { paths }) = read_frame(&mut agent, codec).expect("the change is told") {
                cache.pushed_changes(&paths);
            }
        }
    }
}

/// Neither a file nor a link, even to a directory, answers for its name with a
/// slash, nor does anything that was asked about alone.
#[test]
fn only_a_listed_directory_answers_for_its_name_with_a_slash() {
    let dir = tempfile::tempdir().expect("tempdir");
    fill(dir.path());
    let stat: fn(&mut RemoteCache, &str, Option<FileAttr>) = |cache, name, attr| {
        cache.put_stat(&format!("/d/{name}"), false, attr, false);
    };
    let probe: fn(&mut RemoteCache, &str, Option<FileAttr>) = |cache, name, attr| {
        let truename = format!("/d/{name}");
        let probe = OpenProbeResult { attr, truename, readable: true, writable: true, vc_root: None, vc_kind: None };
        cache.put_probe(&format!("/d/{name}"), probe, false);
    };
    let listing: fn(&mut RemoteCache, &str, Option<FileAttr>) = |cache, name, attr| {
        let entries = vec![DirEntry { name: name.to_owned(), attr }];
        cache.put_dir("/d", CachedDir { entries, uid_names: Vec::new(), gid_names: Vec::new(), watched: false });
    };
    for (who, tell, sub) in [("stat", stat, None), ("probe", probe, None), ("listing", listing, Some(FileKind::Directory))] {
        let mut cache = RemoteCache::new(LONG);
        let answers = ["sub", "file", "to-sub", "to-file", "to-none"].map(|name| {
            tell(&mut cache, name, stat_path(&dir.path().join(name), false).expect("stat"));
            cache.get_stat(&format!("/d/{name}/"), true).map(|attr| attr.expect("attributes").kind)
        });
        assert_eq!(answers, [sub, None, None, None, None], "{who}");
    }
}

#[test]
fn a_write_through_a_link_tells_nothing_of_the_link() {
    let (mgr, dir) = (RemoteManager::new(LONG), tempfile::tempdir().expect("tempdir"));
    let (target, link) = (dir.path().join("target"), dir.path().join("link"));
    fs::write(&target, "old").expect("write");
    symlink("target", &link).expect("symlink");
    let (_, attr) = mgr.write_file(&remote(&link), b"newer".to_vec(), None, false, true, None, &mut || false).expect("write");
    assert_eq!(attr.map(|attr| (attr.kind, attr.size)), Some((FileKind::Regular, 5)), "the writer hears of the target");
    let itself = mgr.stat(&remote(&link), false, &mut || false).expect("stat").map(|attr| attr.kind);
    fs::remove_file(&target).expect("remove");
    let led_to = follow(&mgr, &link).map(|attr| attr.kind);
    assert_eq!((itself, led_to), (Some(FileKind::Symlink), None));
}

/// Of a file with two names, a change by one is seen by the other, though what
/// was kept of that one stands and no agent tells.
#[test]
fn a_change_by_another_name_is_seen() {
    type Change = fn(&RemoteManager, &Path) -> Result<(), RpcError>;
    fn write(mgr: &RemoteManager, root: &Path, text: &str, atomic: bool) -> Result<(), RpcError> {
        mgr.write_file(&remote(&root.join("link")), text.into(), None, false, atomic, None, &mut || false).map(drop)
    }
    let changes: [(&str, Change); 7] = [
        ("atomic write", |mgr, root| write(mgr, root, "newer", true)),
        ("write in place", |mgr, root| write(mgr, root, "newer", false)),
        ("second write", |mgr, root| {
            write(mgr, root, "newer", true)?;
            assert_eq!(["sub/f", "link"].map(|path| follow(mgr, &root.join(path)).map(|attr| attr.size)), [Some(5); 2]);
            write(mgr, root, "newest.", true)
        }),
        ("modes", |mgr, root| mgr.set_modes(&remote(&root.join("link")), 0o600, &mut || false)),
        ("times", |mgr, root| mgr.set_times(&remote(&root.join("link")), 1, 0, 1, 0, &mut || false)),
        ("remove", |mgr, root| mgr.remove(&remote(&root.join("to-sub/f")), false, false, &mut || false)),
        ("rename", |mgr, root| mgr.rename(&remote(&root.join("to-sub/f")), &remote(&root.join("g")), false, &mut || false)),
    ];
    let (mgr, dir) = (RemoteManager::new(LONG), tempfile::tempdir().expect("tempdir"));
    let list = |path: &Path| mgr.read_dir(&remote(path), true, &mut || false).expect("listing").watched;
    // Use up what the agent watches.
    for i in 0..256 {
        let path = dir.path().join(i.to_string());
        fs::create_dir(&path).expect("mkdir");
        list(&path);
    }
    let missed = changes.into_iter().filter(|(name, change)| {
        let root = dir.path().join(name);
        fs::create_dir_all(root.join("sub")).expect("mkdir");
        fs::write(root.join("sub/f"), "old").expect("write");
        symlink("sub/f", root.join("link")).expect("symlink");
        symlink("sub", root.join("to-sub")).expect("symlink");
        assert!(!list(&root) && !list(&root.join("sub")), "the agent watches no more");
        let old = stat_path(&root.join("sub/f"), true).expect("stat");
        change(&mgr, &root).expect("change");
        let new = stat_path(&root.join("sub/f"), true).expect("stat");
        assert_ne!(old, new, "{name}");
        ["sub/f", "link"].iter().any(|path| follow(&mgr, &root.join(path)) != new)
    });
    assert_eq!(missed.map(|(name, _)| name).collect::<Vec<_>>(), [""; 0]);
}

/// A listing tells such a name with U+FFFD in it, as another file may have.
/// macOS makes no file of such a name.
#[cfg(target_os = "linux")]
#[test]
fn a_name_that_is_no_utf_8_tells_of_no_other() {
    use std::os::unix::ffi::OsStrExt;
    let (mgr, dir) = (RemoteManager::new(LONG), tempfile::tempdir().expect("tempdir"));
    for name in [&b"bad-\xff"[..], b"good"] {
        fs::write(dir.path().join(std::ffi::OsStr::from_bytes(name)), "").expect("write");
    }
    let listing = mgr.read_dir(&remote(dir.path()), true, &mut || false).expect("listing");
    assert!(listing.entries.iter().any(|entry| entry.name == "bad-\u{FFFD}" && entry.attr.is_some()));
    let found = ["bad-\u{FFFD}", "good"].map(|name| followed(&mgr, dir.path(), name));
    assert_eq!(found, [(None, 1), (Some(FileKind::Regular), 0)]);
}

/// A name that was missing brings what it holds when something takes it, too.
/// The agent, which cannot watch what is missing, does not tell.
#[test]
fn what_a_directory_held_goes_with_it() {
    let (mgr, dir) = (RemoteManager::new(LONG), tempfile::tempdir().expect("tempdir"));
    let (old, new) = (dir.path().join("old"), dir.path().join("new"));
    fs::create_dir(&old).expect("mkdir");
    fs::write(old.join("f"), "").expect("write");
    let known = |path: &Path| ["", "f"].map(|name| follow(&mgr, &path.join(name)).is_some());
    mgr.read_dir(&remote(&old), true, &mut || false).expect("listing");
    assert_eq!((known(&old), known(&new)), ([true; 2], [false; 2]));
    mgr.rename(&remote(&old), &remote(&new), false, &mut || false).expect("rename");
    assert_eq!((known(&old), known(&new)), ([false; 2], [true; 2]));
    mgr.remove(&remote(&new), true, true, &mut || false).expect("remove");
    assert_eq!(known(&new), [false; 2]);
}
