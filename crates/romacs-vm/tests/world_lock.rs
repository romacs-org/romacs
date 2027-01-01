//! Starts of every kind against the world store's locks, in processes of
//! this test binary: none waits for the store-wide lock, which a `prune`
//! or a `reset` may hold for as long as a slow disk takes, and none runs on
//! a world that is being deleted.
//!
//! Linux's, as the world images are (`tests/world_image.rs`).
#![cfg(target_os = "linux")]
#[path = "support/disk_tempdir.rs"]
mod disk_tempdir;
#[path = "support/reaped_child.rs"]
mod reaped_child;
use disk_tempdir::disk_tempdir;
use reaped_child::ReapedChild;
use romacs_vm::Vm;
use romacs_vm::world::arena::Arena;
use romacs_vm::world::store::{Launch, World};
use serde_json::{Value, json};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};
include!("support/hex.rs");

#[global_allocator]
static ALLOCATOR: Arena = Arena;

const ROLE: &str = "ROMACS_WORLD_LOCK_TEST";
const STORE: &str = "ROMACS_WORLD_LOCK_TEST_STORE";
/// Set in a builder: the file whose appearance lets it end.
const BUILD_UNTIL: &str = "ROMACS_WORLD_LOCK_TEST_BUILD_UNTIL";
const HELD: &str = "no_start_waits_for_the_store_lock";
const BETWEEN: &str = "a_launch_does_not_wait_for_a_prune_stopped_between_a_worlds_locks";
const HANDOFF: &str = "a_launch_whose_builder_ended_does_not_wait_for_the_prune_that_took_its_lock";
const STRESS: &str = "a_launch_beside_prunes_restores_a_whole_world_or_boots_from_source";
/// How long a start may take before it counts as waiting: a loaded host's
/// build, not a figure of its speed.
const PATIENCE: Duration = Duration::from_mins(1);

/// A world of this test's one family, which VARIANT tells apart.
fn recipe(variant: &str) -> Vec<String> {
    vec!["consumer world-lock-test".into(), format!("variant {variant}")]
}

/// This binary again, running test NAME as ROLE on STORE.
fn child(name: &str, role: &str, store: &Path) -> Command {
    let mut command = Command::new(std::env::current_exe().unwrap());
    command.args(["--exact", name, "--nocapture", "--test-threads=1"]).env(ROLE, role).env(STORE, store);
    command
}

/// Act in the role a parent gave this process, if any: true when it did.
fn act_in_role() -> bool {
    let Some(store) = std::env::var_os(STORE).map(PathBuf::from) else { return false };
    let outcome = match std::env::var(ROLE).as_deref() {
        Ok("launch") => launch(&store, "a"),
        Ok("launch-missing") => launch(&store, "missing"),
        Ok("worker") => {
            let restored = World::keyed(&store, recipe("a")).unwrap().restore_only::<u64>();
            restored.map_or_else(|reason| json!({"reason": reason}), |(_, carry)| json!({"mode": "restored", "carry": carry}))
        }
        Ok("census") => {
            let restored = World::restore_read_only::<u64>(&store, recipe("a"));
            restored.map_or_else(|reason| json!({"reason": reason}), |(_, _, carry)| json!({"mode": "restored", "carry": carry}))
        }
        Ok("prune") => json!(World::new(store.clone(), recipe("pruner")).unwrap().prune_family_to_current().unwrap()),
        _ => return false,
    };
    println!("WORLD-LOCK {outcome}");
    true
}

/// Launch VARIANT's world: restored, with whether all its files are there
/// while this process runs on it, or why it boots from source.
fn launch(store: &Path, variant: &str) -> Value {
    let world = World::new(store.to_owned(), recipe(variant)).unwrap();
    let waiting = |_: &Value| std::fs::write(store.with_file_name("waiting"), "").unwrap();
    match world.launch::<u64>(|| std::env::args_os().skip(1).collect(), true, waiting) {
        Launch::Restored { vm, carry, .. } => {
            std::thread::sleep(Duration::from_millis(20));
            let whole = ["json", "rwi", "use"].iter().all(|suffix| store.join(format!("{}.{suffix}", hex(&world.key))).exists());
            drop(vm);
            json!({"mode": "restored", "carry": carry, "whole": whole})
        }
        Launch::Build => {
            world.begin_build().unwrap();
            let built = world.build(|| {
                if let Some(end) = std::env::var_os(BUILD_UNTIL).map(PathBuf::from) {
                    std::fs::write(store.with_file_name("building"), "").unwrap();
                    appears(&end);
                }
                let mut vm = Vm::new();
                vm.world_begin();
                Ok((vm, 42_u64, json!({})))
            });
            std::process::exit(i32::from(built.is_err()))
        }
        Launch::Chain { reason } => json!({"mode": "source", "reason": reason}),
    }
}

/// What COMMAND printed of its outcome; it is killed, and fails the test,
/// once it ran for `PATIENCE`.
fn outcome(what: &str, command: &mut Command) -> Value {
    ended(what, ReapedChild::spawn(command.process_group(0).stdout(Stdio::piped()).stderr(Stdio::piped())))
}

/// Whether CHILD has not ended. It is not reaped.
fn runs(child: &ReapedChild) -> bool {
    use rustix::process::{Pid, WaitId, WaitIdOptions, waitid};
    let options = WaitIdOptions::EXITED | WaitIdOptions::NOHANG | WaitIdOptions::NOWAIT;
    waitid(WaitId::Pid(Pid::from_child(child)), options).unwrap().is_none()
}

/// `outcome` of CHILD, which runs already.
fn ended(what: &str, child: ReapedChild) -> Value {
    let started = Instant::now();
    while runs(&child) {
        assert!(started.elapsed() <= PATIENCE, "{what} still waits after {} s", PATIENCE.as_secs());
        std::thread::sleep(Duration::from_millis(10));
    }
    let output = child.wait_with_output().unwrap();
    let text = String::from_utf8_lossy(&output.stdout);
    let said = text.lines().find_map(|line| line.split_once("WORLD-LOCK ")).map(|(_, said)| said);
    serde_json::from_str(said.unwrap_or_else(|| panic!("{what}: {text}{}", String::from_utf8_lossy(&output.stderr)))).unwrap()
}

/// Wait until there is a file at PATH.
fn appears(path: &Path) {
    let started = Instant::now();
    while !path.exists() {
        assert!(started.elapsed() < PATIENCE, "no {}", path.display());
        std::thread::sleep(Duration::from_millis(5));
    }
}

/// A fresh scratch directory for test NAME, and its guard.
fn scratch(name: &str) -> (tempfile::TempDir, PathBuf) {
    let temp = disk_tempdir(&format!("world-lock-{name}-"));
    let scratch = temp.path().to_path_buf();
    (temp, scratch)
}

/// The store lock, held alone as another process's prune holds it.
fn hold_store(store: &Path) -> std::fs::File {
    let lock = std::fs::File::options().create(true).truncate(false).write(true).open(store.join("store.lock")).unwrap();
    rustix::fs::flock(&lock, rustix::fs::FlockOperation::NonBlockingLockExclusive).unwrap();
    lock
}

#[test]
fn no_start_waits_for_the_store_lock() {
    if act_in_role() { return }
    let (_temp, scratch) = scratch("held");
    let store = scratch.join("store");
    let whole = json!({"mode": "restored", "carry": 42, "whole": true});
    assert_eq!(outcome("the first launch", &mut child(HELD, "launch", &store)), whole);
    let held = hold_store(&store);
    let waited: Vec<String> = std::thread::scope(|scope| {
        let starts = ["launch", "worker", "census", "launch-missing"].map(|role| {
            let store = &store;
            (role, scope.spawn(move || outcome(role, &mut child(HELD, role, store))))
        });
        starts.into_iter().filter_map(|(role, start)| match start.join() {
            Ok(said) if said["mode"] == "restored" => None,
            Ok(said) => Some(format!("{role}: {said}")),
            Err(_) => Some(format!("{role}: waited")),
        }).collect()
    });
    assert_eq!(waited, Vec::<String>::new());
    // A prune beside it gives up its turn, as a builder runs one first.
    let (sent, done) = std::sync::mpsc::channel();
    let pruner = World::new(store.clone(), recipe("pruner")).unwrap();
    std::thread::spawn(move || sent.send(pruner.prune_family_to_current().unwrap()));
    assert_eq!(done.recv_timeout(PATIENCE).expect("the prune waits"), Vec::<String>::new());
    drop(held);
}

/// A prune stopped after it took the first of a world's locks: a launch that
/// must build the world does not take it for a builder and wait for it.
#[test]
fn a_launch_does_not_wait_for_a_prune_stopped_between_a_worlds_locks() {
    if act_in_role() { return }
    let (_temp, scratch) = scratch("between");
    let (store, pause) = (scratch.join("store"), scratch.join("pause"));
    std::fs::create_dir_all(&pause).unwrap();
    let whole = json!({"mode": "restored", "carry": 42, "whole": true});
    assert_eq!(outcome("the first launch", &mut child(BETWEEN, "launch", &store)), whole);
    let key = hex(&World::new(store.clone(), recipe("a")).unwrap().key);
    // An image its manifest does not bind: the next launch builds the world.
    let image = store.join(format!("{key}.rwi"));
    std::fs::remove_file(&image).unwrap();
    std::fs::write(&image, "another").unwrap();
    let pruner = ReapedChild::spawn(child(BETWEEN, "prune", &store).env("ROMACS_WORLD_TEST_PAUSE_DELETE", &pause).stdout(Stdio::null()));
    appears(&pause.join("paused"));
    let said = outcome("a launch", &mut child(BETWEEN, "launch", &store));
    let stopped = runs(&pruner);
    std::fs::write(pause.join("resume"), "").unwrap();
    assert!(pruner.wait_with_output().unwrap().status.success());
    assert!(stopped, "the launch outlasted the prune: {said}");
    assert!(said["mode"] == "source" && said.to_string().contains("deletes this world"), "{said}");
    assert_eq!(outcome("a later launch", &mut child(BETWEEN, "launch", &store)), whole);
}

/// A builder ends, and a prune takes the world's locks before the launch
/// waiting for that builder looks again: it does not wait for the prune.
#[test]
fn a_launch_whose_builder_ended_does_not_wait_for_the_prune_that_took_its_lock() {
    use rustix::process::{Pid, Signal, kill_process};
    if act_in_role() { return }
    let (_temp, scratch) = scratch("handoff");
    let (store, pause, end) = (scratch.join("store"), scratch.join("pause"), scratch.join("end"));
    std::fs::create_dir_all(&pause).unwrap();
    let builder = ReapedChild::spawn(child(HANDOFF, "launch", &store).env("ROMACS_WORLD_BUILD", &store).env(BUILD_UNTIL, &end).stdout(Stdio::null()));
    appears(&scratch.join("building"));
    let waiting = ReapedChild::spawn(child(HANDOFF, "launch", &store).process_group(0).stdout(Stdio::piped()).stderr(Stdio::piped()));
    appears(&scratch.join("waiting"));
    // Stopped between two looks at the lock while the prune takes it.
    kill_process(Pid::from_child(&waiting), Signal::STOP).unwrap();
    std::fs::write(&end, "").unwrap();
    assert!(builder.wait_with_output().unwrap().status.success());
    let pruner = ReapedChild::spawn(child(HANDOFF, "prune", &store).env("ROMACS_WORLD_TEST_PAUSE_DELETING", &pause).stdout(Stdio::null()));
    appears(&pause.join("paused"));
    kill_process(Pid::from_child(&waiting), Signal::CONT).unwrap();
    let said = ended("the launch", waiting);
    let stopped = runs(&pruner);
    std::fs::write(pause.join("resume"), "").unwrap();
    assert!(pruner.wait_with_output().unwrap().status.success());
    assert!(stopped, "the launch outlasted the prune: {said}");
    assert!(said["mode"] == "source" && said.to_string().contains("deletes this world"), "{said}");
}

/// Launches of one world while another process prunes it, whenever no
/// launch holds it, and resets the store's failure records.
#[test]
fn a_launch_beside_prunes_restores_a_whole_world_or_boots_from_source() {
    if act_in_role() { return }
    let (_temp, scratch) = scratch("stress");
    let store = scratch.join("store");
    let pruner = World::new(store.clone(), recipe("pruner")).unwrap();
    let running = std::sync::atomic::AtomicBool::new(true);
    let deleted = std::sync::atomic::AtomicUsize::new(0);
    let met = || deleted.load(std::sync::atomic::Ordering::Relaxed) >= 3;
    let said = std::thread::scope(|scope| {
        let work = scope.spawn(|| {
            // Apart by up to 60 ms, so prunes meet launches at every step.
            for round in 0_u64.. {
                if !running.load(std::sync::atomic::Ordering::Relaxed) { break }
                romacs_vm::world::store::reset(&store, false).unwrap();
                deleted.fetch_add(pruner.prune_family_to_current().unwrap().len(), std::sync::atomic::Ordering::Relaxed);
                std::thread::sleep(Duration::from_millis(round * 7 % 61));
            }
        });
        // Four at once, the next four when all have ended, so that a prune
        // finds the world unheld; more rounds where a busy host let none in.
        let mut ended = vec![];
        for round in 0..60 {
            if (round >= 12 && met()) || ended.iter().any(Result::is_err) { break }
            let launches = [(); 4].map(|()| scope.spawn(|| outcome("a launch", &mut child(STRESS, "launch", &store))));
            ended.extend(launches.map(std::thread::ScopedJoinHandle::join));
        }
        // The prunes stop before a failed launch is told.
        running.store(false, std::sync::atomic::Ordering::Relaxed);
        work.join().unwrap();
        ended.into_iter().map(Result::unwrap).collect::<Vec<Value>>()
    });
    let restored = said.iter().filter(|said| said["mode"] == "restored").count();
    println!("{restored} of {} launches restored, {deleted:?} worlds pruned", said.len());
    let broken: Vec<_> = said.iter().filter(|said| said["mode"] == "restored" && said["whole"] != true).collect();
    assert!(broken.is_empty(), "{broken:?}");
    assert!(restored > 0 && met(), "{restored} restored, {deleted:?} pruned: {said:?}");
}

/// The launcher hands off only stdin. Neither another live descriptor
/// nor a malformed marker may select a lock or request a fresh one.
#[test]
fn the_builder_accepts_only_the_stdin_handoff() {
    use std::os::unix::ffi::OsStrExt;
    use rustix::fs::{flock, FlockOperation::NonBlockingLockExclusive};
    const TEST: &str = "the_builder_accepts_only_the_stdin_handoff";
    const MARKER: &str = "ROMACS_WORLD_LOCK_FD";
    if let Some(store) = std::env::var_os(STORE) {
        let store = PathBuf::from(store);
        let world = World::new(store.clone(), recipe("handoff")).unwrap();
        let before = rustix::io::fcntl_getfd(std::io::stderr()).unwrap();
        let result = world.begin_build();
        assert_eq!(rustix::io::fcntl_getfd(std::io::stderr()).unwrap(), before);
        match std::env::var(ROLE).unwrap().as_str() {
            "invalid" => assert_eq!(result.unwrap_err().kind(), std::io::ErrorKind::InvalidInput),
            "busy" => assert_eq!(result.unwrap_err().kind(), std::io::ErrorKind::Other),
            role => {
                result.unwrap();
                if role == "handed" {
                    assert!(rustix::io::fcntl_getfd(std::io::stdin()).unwrap().contains(rustix::io::FdFlags::CLOEXEC));
                }
                let lock = store.join(format!("{}.lock", hex(&world.key)));
                let other = std::fs::File::open(&lock).unwrap();
                assert_eq!(flock(&other, NonBlockingLockExclusive), Err(rustix::io::Errno::WOULDBLOCK));
                let status = Command::new("sh").args(["-c", r#"for f in /proc/self/fd/*; do if test "$f" -ef "$1"; then exit 1; fi; done; exit 0"#, "sh"])
                    .arg(lock).status().unwrap();
                assert!(status.success(), "a lock survived exec");
            }
        }
        println!("WORLD-LOCK true");
        return;
    }
    let (_temp, store) = scratch("stdin");
    let world = World::new(store.clone(), recipe("handoff")).unwrap();
    let path = store.join(format!("{}.lock", hex(&world.key)));
    let open = || std::fs::File::options().create(true).truncate(false).write(true).open(&path).unwrap();
    for value in [b"x".as_slice(), b"00", b"2", b"\xff"] {
        assert_eq!(outcome("invalid", child(TEST, "invalid", &store).env(MARKER, std::ffi::OsStr::from_bytes(value)).stdin(open())), true);
    }
    let held = open();
    flock(&held, NonBlockingLockExclusive).unwrap();
    assert_eq!(outcome("busy", child(TEST, "busy", &store).env(MARKER, "0").stdin(open())), true);
    assert_eq!(outcome("handed", child(TEST, "handed", &store).env(MARKER, "0").stdin(held)), true);
    assert_eq!(outcome("unheld", child(TEST, "handed", &store).env(MARKER, "0").stdin(open())), true);
    assert_eq!(outcome("owned", child(TEST, "owned", &store).env_remove(MARKER)), true);
    flock(open(), NonBlockingLockExclusive).unwrap();
}
