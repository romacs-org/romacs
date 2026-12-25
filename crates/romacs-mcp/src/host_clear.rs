//! `--clear-sockets`: remove the sockets hosts killed at rest left behind.

use super::{Json, USAGE, open_lock};
use std::os::unix::net::UnixStream;
use std::path::Path;

/// Remove the socket of each (DIR, SOCKET) of PAIRS whose host was killed
/// before it could.  Each is asked of under its session's lock, which a host
/// holds from before it binds until it ends: one starting, busy or running is
/// passed by, and none binds there meanwhile.  So is a session with work left
/// (`at_rest`).
pub(super) fn clear_sockets(pairs: &[String]) -> Result<i32, String> {
    let (pairs, []) = pairs.as_chunks::<2>() else { return Err(USAGE.into()) };
    for [dir, socket] in pairs { clear_socket(Path::new(dir), Path::new(socket)); }
    Ok(0)
}

fn clear_socket(dir: &Path, socket: &Path) {
    use std::os::unix::fs::FileTypeExt;
    if !socket.symlink_metadata().is_ok_and(|node| node.file_type().is_socket()) { return; }
    // A session removed has no lock, nor any host to come.
    let lock = match open_lock(dir) {
        Ok(file) => Some(file),
        Err(_) if !dir.exists() => None,
        Err(_) => return,
    };
    if lock.as_ref().is_some_and(|file| file.try_lock().is_err() || !at_rest(dir)) { return; }
    // Refused: bound by a process that ended.  Any other error tells nothing.
    if UnixStream::connect(socket).is_err_and(|e| e.kind() == std::io::ErrorKind::ConnectionRefused) {
        let _ = std::fs::remove_file(socket);
    }
}

/// Whether the status in DIR, of a session no host runs, says nothing is at
/// work, asked or failed.  A server finds the rest by the socket left.  Its
/// journal may go on past the status: what a harness says once its turn
/// ended is no work.
fn at_rest(dir: &Path) -> bool {
    let status = std::fs::read_to_string(dir.join("status.json")).ok().and_then(|text| serde_json::from_str::<Json>(&text).ok());
    let Some(status) = status else { return false };
    let none = |key: &str| status[key].as_u64().unwrap_or(0) == 0;
    status["state"] == "idle" && none("attention") && none("asksBytes") && status["failed"].is_null()
}

#[cfg(test)]
mod tests {
    use super::super::{create_private, lock_session};
    use super::*;
    use std::os::unix::net::UnixListener;
    use std::path::PathBuf;

    #[test]
    fn only_a_killed_hosts_socket_is_cleared() {
        let base = std::env::temp_dir().join(format!("romacs-clear-{}", std::process::id()));
        let make = |name: &str| {
            let dir = base.join(name);
            create_private(&dir).unwrap();
            std::fs::write(dir.join("status.json"), r#"{"state":"idle","seq":4,"attention":0,"failed":null}"#).unwrap();
            (dir.clone(), dir.join("host.sock"))
        };
        let clear = |(dir, socket): &(PathBuf, PathBuf)| {
            clear_sockets(&[dir, socket].map(|path| path.to_str().unwrap().to_owned())).unwrap();
            socket.exists()
        };
        let (dead, live, starting, plain) = (make("dead"), make("live"), make("starting"), make("plain"));
        drop(UnixListener::bind(&dead.1).unwrap());
        let listener = UnixListener::bind(&live.1).unwrap();
        // Bound, not listening yet: nothing answers, but its lock is held.
        drop(UnixListener::bind(&starting.1).unwrap());
        let held = lock_session(&starting.0).unwrap();
        std::fs::write(&plain.1, "").unwrap();
        assert!(clear(&live) && clear(&starting) && clear(&plain));
        assert!(!clear(&dead));
        // Killed at work: a server finds it by the socket.
        let cut = make("cut");
        drop(UnixListener::bind(&cut.1).unwrap());
        for status in [r#"{"state":"running","seq":4}"#, r#"{"state":"idle","seq":4,"attention":1}"#,
                       r#"{"state":"idle","seq":4,"failed":"exited 1"}"#, "{"] {
            std::fs::write(cut.0.join("status.json"), status).unwrap();
            assert!(clear(&cut), "{status}");
        }
        std::fs::write(cut.0.join("status.json"), r#"{"state":"idle","seq":4}"#).unwrap();
        std::fs::write(cut.0.join("journal.jsonl"), "{\"out\":{\"type\":\"system\"},\"seq\":5,\"t\":1.5}\n").unwrap();
        assert!(!clear(&cut));
        drop((listener, held));
        // Its session removed: no lock is made for it.
        let gone = (base.join("gone"), live.1);
        assert!(!clear(&gone) && !gone.0.exists());
        assert!(clear_sockets(&["odd".into()]).is_err());
        let _ = std::fs::remove_dir_all(&base);
    }
}
