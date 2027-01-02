//! Private copies for document generations, in a directory of this session's
//! own. Leaving removes that directory whole, half-made copies included.
//! Its lock tells the next session whether one left by a crash is in use.

use std::fs::{self, File, Metadata};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

use tempfile::{NamedTempFile, TempPath};

use crate::registry::Source;
use crate::{Engine, Error, edition::Edition};

/// A private file, removed with its last reader.
pub(crate) struct Artifact {
    pub(crate) path: TempPath,
    /// The edition on disk this clones, so reopening that finds it warm.
    /// None for a full copy, which takes its own room and goes at once.
    pub(crate) clone_of: Option<Source>,
}

/// The same evidence guards a copy and identifies a warm engine handle.
#[derive(Clone, PartialEq, Eq, Hash, Debug)]
pub(crate) struct Revision {
    inode: (u64, u64),
    size: u64,
    modified: (i64, i64),
    changed: (i64, i64),
}

impl Revision {
    pub(crate) fn only_ctime_differs(&self, other: &Self) -> bool {
        self.inode == other.inode && self.size == other.size && self.modified == other.modified
    }
}

impl From<&Metadata> for Revision {
    fn from(m: &Metadata) -> Self {
        Self {
            inode: (m.dev(), m.ino()),
            size: m.len(),
            modified: (m.mtime(), m.mtime_nsec()),
            changed: (m.ctime(), m.ctime_nsec()),
        }
    }
}

/// Only a locked session writes the marker that lets another session
/// reap it. A lock error during reaping means leave it alone.
pub(crate) struct Session {
    dir: PathBuf,
    lock: File,
}

const MARKER: &[u8] = b"Romacs PDF cache\n";

impl Drop for Session {
    fn drop(&mut self) {
        if self.owns_directory() {
            // Revoke the name before scanning. A worker that already got
            // the directory can no longer create a file behind the scan.
            let closing = self.dir.with_extension("closing");
            if fs::rename(&self.dir, &closing).is_ok() {
                remove_session(&closing);
            } else {
                remove_session(&self.dir);
            }
        }
    }
}

impl Session {
    fn start(root: &Path) -> io::Result<Self> {
        reap(root)?;
        // A concurrent reaper can lock the empty file first or unlink it
        // just before we lock it. Try one fresh directory in either case.
        for _ in 0..2 {
            if let Some(session) = Self::try_start(root)? {
                return Ok(session);
            }
        }
        Err(io::Error::other("Document cache was cleared during startup"))
    }

    fn try_start(root: &Path) -> io::Result<Option<Self>> {
        let fresh = tempfile::Builder::new()
            .prefix("session-")
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir_in(root)?;
        let mut lock = File::options()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(fresh.path().join("lock"))?;
        match lock.try_lock() {
            Ok(()) => (),
            Err(fs::TryLockError::WouldBlock) => return Ok(None),
            Err(fs::TryLockError::Error(e)) => return Err(e),
        }
        lock.write_all(MARKER)?;
        let session = Self {
            dir: fresh.keep(),
            lock,
        };
        Ok(session.owns_directory().then_some(session))
    }

    fn owns_directory(&self) -> bool {
        let path = self.dir.join("lock");
        self.lock.metadata().is_ok_and(|held| {
            path.symlink_metadata()
                .is_ok_and(|named| (held.dev(), held.ino()) == (named.dev(), named.ino()))
        })
    }

    pub(crate) fn for_copy(
        session: &mut Option<Self>,
        cache_home: Option<&Path>,
    ) -> io::Result<PathBuf> {
        if let Some(current) = session
            && current.owns_directory()
        {
            return Ok(current.dir.clone());
        }
        let new = Self::start(&directory(cache_home)?)?;
        Ok(session.insert(new).dir.clone())
    }
}

fn directory(cache_home: Option<&Path>) -> io::Result<PathBuf> {
    let root = cache_home
        .map(Path::to_owned)
        .or_else(|| {
            std::env::var_os("XDG_CACHE_HOME")
                .filter(|p| !p.is_empty())
                .map(PathBuf::from)
        })
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".cache")))
        .ok_or_else(|| io::Error::other("No home for document cache"))?;
    let dir = root.join("romacs/document-generations");
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&dir)?;
    private_directory(&dir)
}

fn private_directory(dir: &Path) -> io::Result<PathBuf> {
    let meta = dir.symlink_metadata()?;
    if !meta.is_dir() || meta.mode() & 0o077 != 0 {
        return Err(io::Error::other("Document cache is not private"));
    }
    fs::canonicalize(dir)
}

/// Only remove our files. Keep the lock until the last copy has gone,
/// so a session killed during cleanup can still be reaped.
fn remove_session(dir: &Path) {
    let Ok(files) = fs::read_dir(dir) else { return };
    for file in files.flatten() {
        let name = file.file_name();
        let name = name.to_string_lossy();
        if private_name(&name, "copy-", ".pdf") && fs::remove_file(file.path()).is_err() {
            return;
        }
    }
    let _ = fs::remove_file(dir.join("lock"));
    let _ = fs::remove_dir(dir);
}

fn private_name(name: &str, prefix: &str, suffix: &str) -> bool {
    name.strip_prefix(prefix)
        .and_then(|s| s.strip_suffix(suffix))
        .is_some_and(|id| id.len() == 6 && id.bytes().all(|b| b.is_ascii_alphanumeric()))
}

fn reap(root: &Path) -> io::Result<()> {
    for entry in fs::read_dir(root)?.flatten() {
        let dir = entry.path();
        let mut marker = [0; MARKER.len()];
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if private_name(
            name.strip_suffix(".closing").unwrap_or(&name),
            "session-",
            "",
        ) && entry.file_type().is_ok_and(|t| t.is_dir())
            && dir
                .join("lock")
                .symlink_metadata()
                .is_ok_and(|m| m.is_file())
            && let Ok(mut lock) = File::options()
                .read(true)
                .write(true)
                .open(dir.join("lock"))
            && lock.try_lock().is_ok()
        {
            if lock.read_exact(&mut marker).is_ok() && marker == MARKER {
                remove_session(&dir);
            } else if lock
                .metadata()
                .is_ok_and(|m| m.len() == 0 && m.mode() & 0o777 == 0o600)
                && dir.metadata().is_ok_and(|m| m.mode() & 0o777 == 0o700)
                && fs::read_dir(&dir).is_ok_and(|mut entries| entries.nth(1).is_none())
            {
                // A crash before writing the marker cannot have made any copies.
                let _ = fs::remove_file(dir.join("lock"));
                let _ = fs::remove_dir(dir);
            }
        }
    }
    Ok(())
}

fn private_file() -> tempfile::Builder<'static, 'static> {
    let mut builder = tempfile::Builder::new();
    builder.prefix("copy-").suffix(".pdf");
    builder
}

fn copy_file(
    source: &mut File,
    dir: &Path,
    cancelled: &dyn Fn() -> bool,
) -> io::Result<NamedTempFile> {
    // The final name exists before the first byte. No link or rename
    // after copying, even when the kernel can share the extents.
    const CHUNK: u64 = 1024 * 1024;
    let mut copy = private_file().tempfile_in(dir)?;
    loop {
        if cancelled() {
            return Err(io::Error::other("Document copy cancelled"));
        }
        if io::copy(&mut source.take(CHUNK), copy.as_file_mut())? < CHUNK {
            break;
        }
    }
    Ok(copy)
}

// No byte-copy fallback on an ordinary visit, even across filesystems.
#[cfg(target_os = "linux")]
fn clone_file(source: &mut File, dir: &Path) -> io::Result<NamedTempFile> {
    let copy = private_file().tempfile_in(dir)?;
    rustix::fs::ioctl_ficlone(copy.as_file(), source)?;
    Ok(copy)
}

#[cfg(target_os = "macos")]
fn clone_file(source: &mut File, dir: &Path) -> io::Result<NamedTempFile> {
    use rustix::fs::{CWD, CloneFlags, fclonefileat};
    let copy = private_file().make_in(dir, |path| {
        fclonefileat(&*source, CWD, path, CloneFlags::empty())?;
        File::open(path)
    })?;
    copy.as_file()
        .set_permissions(fs::Permissions::from_mode(0o600))?;
    Ok(copy)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Make {
    Clone,
    Copy,
}

impl Make {
    fn file(
        self,
        source: &mut File,
        dir: &Path,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<NamedTempFile> {
        match self {
            Make::Copy => copy_file(source, dir, cancelled),
            Make::Clone => clone_file(source, dir),
        }
    }
}

impl Artifact {
    /// `path`'s bytes in `dir`, and the revision of `path` they are.
    fn capture(
        path: &Path,
        dir: &Path,
        copy: impl FnOnce(&mut File, &Path) -> io::Result<NamedTempFile>,
    ) -> io::Result<(Self, Revision)> {
        let mut source = File::open(path)?;
        let before = source.metadata()?;
        if !before.is_file() {
            return Err(io::Error::other("Expected a regular PDF file"));
        }
        let (mut copied, file) = copy(&mut source, dir)?.into_parts();
        let count = copied.metadata()?.len();
        let revision = Revision::from(&before);
        if count != before.len()
            || revision != Revision::from(&path.metadata()?)
            || revision != Revision::from(&source.metadata()?)
        {
            return Err(io::Error::other("PDF changed while copying, retry revert"));
        }
        check_tail(&mut copied, count)?;
        Ok((
            Self {
                path: file,
                clone_of: None,
            },
            revision,
        ))
    }
}

/// `MuPDF` repairs truncated files, including ones missing their entire tail.
/// Require the final startxref, its offset inside the file and the EOF marker.
fn check_tail(file: &mut File, len: u64) -> io::Result<()> {
    let mut tail = [0; 4096];
    let size = usize::try_from(len).unwrap_or(usize::MAX).min(tail.len());
    file.seek(SeekFrom::Start(len - size as u64))?;
    file.read_exact(&mut tail[..size])?;
    // Printers may append padding or a job trailer after the PDF.
    let tail = &tail[..size];
    let marker = b"startxref";
    let complete = tail
        .windows(marker.len())
        .rposition(|w| w == marker)
        .is_some_and(|at| {
            let rest = &tail[at + marker.len()..];
            let number = rest.trim_ascii_start();
            let digits = number.iter().take_while(|b| b.is_ascii_digit()).count();
            let offset = std::str::from_utf8(&number[..digits])
                .ok()
                .and_then(|s| s.parse::<u64>().ok());
            rest.first().is_some_and(u8::is_ascii_whitespace)
                && offset.is_some_and(|n| n > 0 && n < len)
                && number.get(digits).is_some_and(u8::is_ascii_whitespace)
                && number[digits..].trim_ascii_start().starts_with(b"%%EOF")
        });
    if !complete {
        return Err(io::Error::other("Incomplete PDF trailer, retry revert"));
    }
    Ok(())
}

impl Engine {
    /// Initial displays capture on the existing asynchronous open thread.
    /// A staged view already has a private file, and leases it directly.
    ///
    /// # Errors
    /// The file could not be opened or the PDF failed validation.
    pub fn view(
        &self,
        path: &Path,
        password: Option<&str>,
    ) -> Result<Edition, Error> {
        let pdf = path
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("pdf"));
        if pdf && let Some(copy) = self.existing_copy(path, password)? {
            return Ok(copy);
        }
        if pdf && let Ok(copy) = self.capture_pdf(path, password, Make::Clone, &|| false) {
            return Ok(copy);
        }
        // A writer can replace the file while it opens: take the next edition.
        self.public(path, password)
            .or_else(|e| if e == Error::Changed { self.public(path, password) } else { Err(e) })
    }

    /// The public file itself. Its id answers only while the file is unchanged.
    fn public(&self, path: &Path, password: Option<&str>) -> Result<Edition, Error> {
        let lease = self.lease(path, password)?;
        let entry = self.entry(lease.info().id)?;
        Edition::new(lease, &entry)
    }

    fn capture_pdf(
        &self,
        path: &Path,
        password: Option<&str>,
        make: Make,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Edition, Error> {
        let failure = |e: io::Error| Error::MuPdf(e.to_string());
        let dir = self.copy_directory().map_err(failure)?;
        let (mut copy, revision) =
            Artifact::capture(path, &dir, |from, to| make.file(from, to, cancelled))
                .map_err(failure)?;
        if make == Make::Clone {
            copy.clone_of = Some(Source {
                revision: Some(revision),
                ..Self::source(path, password)
            });
        }
        let file = copy.path.to_path_buf();
        let lease = self.lease(&file, password)?;
        if lease.info().pages == 0 {
            return Err(Error::MuPdf("PDF has no pages".into()));
        }
        if self.attach(lease.info().id, copy)? {
            let entry = self.entry(lease.info().id)?;
            return Edition::new(lease, &entry);
        }
        // Another open cloned this edition first. Ours never had a second name.
        self.close(lease.info().id);
        self.existing_copy(path, password)?.ok_or(Error::Changed)
    }

    /// Capture and validate one private PDF, retaining it until release.
    ///
    /// # Errors
    /// I/O, a changing source, incomplete trailer or unreadable document.
    pub fn snapshot(&self, path: &Path, password: Option<&str>) -> Result<Edition, Error> {
        self.snapshot_until(path, password, &|| false)
    }

    /// Like [`Self::snapshot`], polling for cancellation between chunks.
    ///
    /// # Errors
    /// The copy failed validation or the caller stopped it.
    pub fn snapshot_until(
        &self,
        path: &Path,
        password: Option<&str>,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Edition, Error> {
        self.capture_pdf(path, password, Make::Copy, cancelled)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PDF: &[u8] = b"%PDF-1.7\nstartxref\n9\n%%EOF\n";

    #[test]
    fn cancellation_drops_a_partly_written_copy() {
        let dir = tempfile::tempdir().unwrap();
        let mut source = tempfile::tempfile().unwrap();
        source.set_len(8 * 1024 * 1024).unwrap();
        let polls = std::cell::Cell::new(0);
        let result = copy_file(&mut source, dir.path(), &|| {
            polls.set(polls.get() + 1);
            polls.get() > 1
        });
        assert!(result.is_err());
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 0);
    }

    #[test]
    fn a_source_replaced_during_the_copy_is_refused_and_nothing_stays() {
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("book.pdf");
        fs::write(&source, PDF).unwrap();
        let result = Artifact::capture(&source, dir.path(), |from, to| {
            let other = dir.path().join("other");
            fs::write(&other, PDF)?;
            fs::rename(other, &source)?;
            copy_file(from, to, &|| false)
        });
        assert!(result.is_err());
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
    }

    #[test]
    fn a_reload_uses_the_original_private_name_without_linking_a_descriptor() {
        let root = tempfile::tempdir().unwrap();
        let source = root.path().join("paper.pdf");
        fs::write(&source, PDF).unwrap();
        let session = Session::start(root.path()).unwrap();
        let mut name = PathBuf::new();
        let (copy, _) = Artifact::capture(&source, &session.dir, |from, dir| {
            let file = Make::Copy.file(from, dir, &|| false)?;
            // An anonymous descriptor would need linkat(AT_EMPTY_PATH) here.
            name = file.path().to_path_buf();
            assert_eq!(fs::read(&name)?, PDF);
            assert_eq!(file.as_file().metadata()?.nlink(), 1);
            Ok(file)
        })
        .unwrap();
        assert_eq!(copy.path.to_path_buf(), name);
        assert_eq!(name.metadata().unwrap().mode() & 0o777, 0o600);
        assert_eq!(session.dir.metadata().unwrap().mode() & 0o777, 0o700);
        drop(copy);
        assert!(!name.exists());
    }

    #[test]
    fn a_dead_session_goes_whole_and_a_live_one_or_foreign_file_stays() {
        let root = tempfile::tempdir().unwrap();
        let live = Session::start(root.path()).unwrap();
        let kept = live.dir.join("copy-Kept01.pdf");
        fs::write(&kept, PDF).unwrap();
        let crashed = Session::start(root.path()).unwrap();
        let left = crashed.dir.clone();
        fs::write(left.join("copy-Half01.pdf"), &PDF[..9]).unwrap();
        // Simulate process death without running Session::drop.
        crashed.lock.unlock().unwrap();
        let foreign = root.path().join("session-notes");
        fs::create_dir(&foreign).unwrap();
        fs::write(foreign.join("mine.pdf"), PDF).unwrap();
        let next = Session::start(root.path()).unwrap();
        assert!(!left.exists());
        assert!(kept.exists() && foreign.join("mine.pdf").exists() && next.dir.exists());
        fs::set_permissions(root.path(), fs::Permissions::from_mode(0o755)).unwrap();
        assert!(private_directory(root.path()).is_err());
    }

    #[test]
    fn only_a_vacant_unmarked_lock_can_be_reaped() {
        let root = tempfile::tempdir().unwrap();
        let early = Session::start(root.path()).unwrap();
        early.lock.set_len(0).unwrap();
        reap(root.path()).unwrap();
        assert!(early.dir.exists());
        early.lock.unlock().unwrap();
        reap(root.path()).unwrap();
        assert!(!early.dir.exists());
    }

    #[test]
    fn a_foreign_name_marker_or_file_never_authorizes_deletion() {
        let root = tempfile::tempdir().unwrap();
        for (name, marker, file) in [
            ("other-Ab1234", MARKER, "copy-Ab1234.pdf"),
            ("session-backup-long", MARKER, "copy-Ab1234.pdf"),
            ("session-Ab1234", b"unrelated", "copy-Ab1234.pdf"),
            ("session-Ab1235", MARKER, "paper.pdf"),
            ("session-Ab1236", MARKER, "copy-of-paper.pdf"),
        ] {
            let dir = root.path().join(name);
            fs::create_dir(&dir).unwrap();
            fs::write(dir.join("lock"), marker).unwrap();
            fs::write(dir.join(file), PDF).unwrap();
            reap(root.path()).unwrap();
            assert_eq!(fs::read(dir.join(file)).unwrap(), PDF);
        }
    }
}
