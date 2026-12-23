//! Files the daemon writes for a client to open: long bodies, parts, pages.
//! They are in a directory it makes, so that all in it is the daemon's own.

use crate::model::MailError;
use std::io::{ErrorKind, Write as _};
use std::os::unix::fs::{DirBuilderExt as _, MetadataExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

/// The daemon's directory in the one it is given, which can be the user's.
const DIR: &str = "romacs-mail-files";

/// How long a file is kept, for what may still show it.
const KEPT: Duration = Duration::from_hours(7 * 24);

static SEQ: AtomicU64 = AtomicU64::new(1);

/// Whether `dir` is a directory as [`own_dir`] makes it, no link to one.
fn is_own(dir: &Path) -> bool {
    std::fs::symlink_metadata(dir)
        .is_ok_and(|at| at.is_dir() && at.uid() == rustix::process::geteuid().as_raw() && at.mode() & 0o777 == 0o700)
}

/// The daemon's directory in `parent`, made when there is none.
fn own_dir(parent: &Path) -> Result<PathBuf, MailError> {
    std::fs::create_dir_all(parent)?;
    let dir = parent.join(DIR);
    match std::fs::DirBuilder::new().mode(0o700).create(&dir) {
        Err(err) if err.kind() != ErrorKind::AlreadyExists => Err(err.into()),
        _ if is_own(&dir) => Ok(dir),
        _ => Err(MailError::Internal(format!("{} is not a directory of the mail daemon's own (0700)", dir.display()))),
    }
}

/// Write `bytes` to a private (0600) file in the daemon's directory in
/// `parent` that was not there: what an earlier daemon wrote is still open
/// somewhere, and by its numbers can be other mail's.
///
/// # Errors
/// Returns `MailError::Io`, or `MailError::Internal` when that directory is
/// not the daemon's.
pub fn write(parent: &Path, stem: &str, tail: &str, bytes: &[u8]) -> Result<PathBuf, MailError> {
    let dir = own_dir(parent)?;
    let pid = std::process::id();
    for _ in 0..1024 {
        let seq = SEQ.fetch_add(1, Ordering::Relaxed);
        let path = dir.join(format!("{stem}-{pid}-{seq}{tail}"));
        match std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path) {
            Ok(mut file) => {
                file.write_all(bytes)?;
                return Ok(path);
            }
            Err(err) if err.kind() == ErrorKind::AlreadyExists => {}
            Err(err) => return Err(err.into()),
        }
    }
    Err(MailError::Internal("could not allocate a unique temp file".into()))
}

/// Remove the files in the daemon's directory in `parent` that are over a
/// week old.
pub fn remove_old(parent: &Path) {
    let dir = parent.join(DIR);
    if !is_own(&dir) {
        return;
    }
    for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        // Of a symlink itself, not of what it names.
        let old = |at: std::fs::Metadata| at.is_file() && at.modified().is_ok_and(|at| at.elapsed().is_ok_and(|age| age > KEPT));
        if entry.metadata().is_ok_and(old) {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn files_are_private_and_never_written_over() {
        let dir = tempfile::tempdir().expect("tempdir");
        let pid = std::process::id();
        let next_seq = SEQ.load(Ordering::Relaxed);
        let pre = own_dir(dir.path()).expect("own").join(format!("html-42-{pid}-{next_seq}.html"));
        std::fs::write(&pre, b"existing").expect("seed existing");
        let p1 = write(dir.path(), "html-42", ".html", b"<p>one</p>").expect("first");
        let p2 = write(dir.path(), "html-42", ".html", b"<p>two</p>").expect("second");
        assert_ne!(p1, pre);
        assert_ne!(p1, p2);
        assert_eq!(std::fs::read(&pre).expect("read pre"), b"existing");
        assert_eq!(std::fs::read(&p1).expect("read p1"), b"<p>one</p>");
        assert_eq!(std::fs::read(&p2).expect("read p2"), b"<p>two</p>");
        let mode = std::fs::metadata(&p1).expect("meta").permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }
}
