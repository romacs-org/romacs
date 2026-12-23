//! The umask belongs to the whole process, so starting processes must not
//! change it, even for an instant, under the threads that make files.
//! Alone in its binary, as it sets the umask.
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::Duration;

use romacs_remote::client::conn::RemoteConn;
use romacs_remote::client::link::Link;
use romacs_remote::server::serve_stream;
use romacs_remote_proto::msg::Request;

/// Start 100 processes, one after another, over a connection of its own.
fn spawn_many() {
    let (ours, theirs) = UnixStream::pair().unwrap();
    let agent = theirs.try_clone().unwrap();
    thread::spawn(move || serve_stream(agent, theirs, 1));
    let (reader, link) = (ours.try_clone().unwrap(), Link::socket(&ours).unwrap());
    let conn =
        RemoteConn::from_streams("umask".into(), "pair".into(), reader, ours, link, Duration::ZERO, Arc::new(|_| {})).unwrap();
    for _ in 0..100 {
        let spawn = Request::ProcSpawn {
            program: "true".into(),
            args: Vec::new(),
            cwd: "/".into(),
            env: Vec::new(),
            pty: None,
            separate_stderr: false,
        };
        conn.call(spawn).unwrap();
    }
}

#[test]
fn starting_processes_leaves_the_umask_alone() {
    rustix::process::umask(rustix::fs::Mode::from_raw_mode(0o077));
    let dir = tempfile::tempdir().unwrap();
    let done = Arc::new(AtomicBool::new(false));
    let files = {
        let (done, dir) = (Arc::clone(&done), dir.path().to_owned());
        thread::spawn(move || {
            let mut exposed = 0;
            while !done.load(Ordering::Relaxed) {
                let file = std::fs::File::create(dir.join("f")).unwrap();
                exposed += u32::from(file.metadata().unwrap().mode() & 0o077 != 0);
                std::fs::remove_file(dir.join("f")).unwrap();
            }
            exposed
        })
    };
    let spawners: Vec<_> = (0..4).map(|_| thread::spawn(spawn_many)).collect();
    for spawner in spawners {
        spawner.join().unwrap();
    }
    done.store(true, Ordering::Relaxed);
    let exposed = files.join().unwrap();
    let left = rustix::process::umask(rustix::fs::Mode::from_raw_mode(0o077)).bits();
    assert_eq!((exposed, left), (0, 0o077), "files open to others, and the umask afterwards");
}
