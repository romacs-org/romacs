//! Private copies for document generations. A generation holds one engine
//! lease. A display or question takes another, including on deferred opens.
//! Reaping only considers inodes named by our own private directory.

use std::fs::{self, File, Metadata};
use std::io::{self, Read, Seek, SeekFrom};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use crate::{DocId, Engine, Error, Lease};

pub(crate) struct Artifact {
    path: PathBuf,
    file: File,
    claimed: AtomicBool,
}

fn identity(m: &Metadata) -> (u64, u64) {
    (m.dev(), m.ino())
}

fn revision(m: &Metadata) -> ((u64, u64), u64, i64, i64, i64, i64) {
    (
        identity(m),
        m.len(),
        m.mtime(),
        m.mtime_nsec(),
        m.ctime(),
        m.ctime_nsec(),
    )
}

fn private_name(m: &Metadata) -> String {
    format!("view-{}.pdf", m.ino())
}

impl Drop for Artifact {
    fn drop(&mut self) {
        if let (Ok(here), Ok(ours)) = (self.path.symlink_metadata(), self.file.metadata())
            && identity(&here) == identity(&ours)
        {
            let _ = fs::remove_file(&self.path);
        }
    }
}

fn directory() -> io::Result<PathBuf> {
    let home =
        std::env::var_os("HOME").ok_or_else(|| io::Error::other("No home for document cache"))?;
    let root = std::env::var_os("XDG_CACHE_HOME")
        .map_or_else(|| PathBuf::from(home).join(".cache"), PathBuf::from);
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

pub(crate) fn reap(dir: &Path) -> io::Result<()> {
    for entry in fs::read_dir(dir)?.flatten() {
        let path = entry.path();
        if let Ok(meta) = path.symlink_metadata()
            && meta.is_file()
            && meta.nlink() == 1
            && entry.file_name() == private_name(&meta).as_str()
            && let Ok(file) = File::open(&path)
            && file.try_lock().is_ok()
            && file
                .metadata()
                .is_ok_and(|m| identity(&m) == identity(&meta))
        {
            drop(Artifact {
                path,
                file,
                claimed: AtomicBool::default(),
            });
        }
    }
    Ok(())
}

fn copy_file(source: &mut File, dir: &Path) -> io::Result<Artifact> {
    let mut copy = Artifact::create(dir, private_file)?;
    io::copy(source, &mut copy.file)?;
    Ok(copy)
}

fn private_file(path: &Path) -> io::Result<File> {
    File::options()
        .create_new(true)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(path)
}

// No byte-copy fallback on an ordinary visit, even across filesystems.
#[cfg(target_os = "linux")]
fn clone_file(source: &mut File, dir: &Path) -> io::Result<Artifact> {
    let copy = Artifact::create(dir, private_file)?;
    rustix::fs::ioctl_ficlone(&copy.file, source)?;
    Ok(copy)
}

#[cfg(target_os = "macos")]
fn clone_file(source: &mut File, dir: &Path) -> io::Result<Artifact> {
    use rustix::fs::{CWD, CloneFlags, fclonefileat};
    use std::os::unix::fs::PermissionsExt;
    Artifact::create(dir, |path| {
        fclonefileat(source, CWD, path, CloneFlags::empty())?;
        let result = fs::set_permissions(path, fs::Permissions::from_mode(0o600))
            .and_then(|()| File::open(path));
        if result.is_err() {
            let _ = fs::remove_file(path);
        }
        result
    })
}

type Capture = fn(&mut File, &Path) -> io::Result<Artifact>;

impl Artifact {
    pub(crate) fn release(&self) -> bool {
        self.claimed.swap(false, Ordering::Relaxed)
    }

    fn create(dir: &Path, create: impl FnOnce(&Path) -> io::Result<File>) -> io::Result<Self> {
        let token = std::thread::current().id();
        let path = dir.join(format!("new-{}-{token:?}", std::process::id()));
        let file = create(&path)?;
        let mut artifact = Self {
            path,
            file,
            claimed: AtomicBool::default(),
        };
        artifact.file.try_lock().map_err(io::Error::other)?;
        let name = dir.join(private_name(&artifact.file.metadata()?));
        fs::hard_link(&artifact.path, &name)?;
        fs::remove_file(&artifact.path)?;
        artifact.path = name;
        Ok(artifact)
    }

    fn capture(
        path: &Path,
        dir: &Path,
        copy: impl FnOnce(&mut File, &Path) -> io::Result<Self>,
    ) -> io::Result<Self> {
        let mut source = File::open(path)?;
        let before = source.metadata()?;
        if !before.is_file() {
            return Err(io::Error::other("Expected a regular PDF file"));
        }
        let mut artifact = copy(&mut source, dir)?;
        let count = artifact.file.metadata()?.len();
        if count != before.len()
            || revision(&before) != revision(&path.metadata()?)
            || revision(&before) != revision(&source.metadata()?)
        {
            return Err(io::Error::other("PDF changed while copying, retry revert"));
        }
        check_tail(&mut artifact.file, count)?;
        Ok(artifact)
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
    ) -> Result<(Lease, Option<PathBuf>), Error> {
        if !path
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("pdf"))
        {
            return self.lease(path, password).map(|lease| (lease, None));
        }
        if let Some(lease) = self.existing_snapshot(path, password) {
            return Ok((lease, None));
        }
        match self.capture_pdf(path, password, clone_file) {
            Ok((lease, file)) => Ok((lease, Some(file))),
            Err(_) => self.lease(path, password).map(|lease| (lease, None)),
        }
    }

    fn capture_pdf(
        &self,
        path: &Path,
        password: Option<&str>,
        capture: Capture,
    ) -> Result<(Lease, PathBuf), Error> {
        let failure = |e: io::Error| Error::MuPdf(e.to_string());
        let dir = directory().map_err(failure)?;
        self.reap_once(&dir);
        // File to File allows the kernel to share extents on copy-on-write
        // filesystems. The portable fallback also runs on a document worker.
        let copy = Artifact::capture(path, &dir, capture).map_err(failure)?;
        let lease = self.lease(&copy.path, password)?;
        let info = lease.info();
        if info.pages == 0 {
            return Err(Error::MuPdf("PDF has no pages".into()));
        }
        let id = info.id;
        let file = copy.path.clone();
        let entry = self.entry(id)?;
        entry
            .artifact
            .set(copy)
            .map_err(|_| Error::MuPdf("Duplicate PDF snapshot".into()))?;
        Ok((lease, file))
    }

    /// Capture and validate one private PDF, retaining it until release.
    ///
    /// # Errors
    /// I/O, a changing source, incomplete trailer or unreadable document.
    pub fn snapshot(&self, path: &Path, password: Option<&str>) -> Result<(DocId, PathBuf), Error> {
        let (lease, file) = if let Some(lease) = self.existing_snapshot(path, password) {
            let file = self.entry(lease.info().id)?.source.path.clone();
            (lease, file)
        } else {
            self.capture_pdf(path, password, copy_file)?
        };
        let id = lease.info().id;
        let entry = self.entry(id)?;
        let artifact = entry.artifact.get().ok_or(Error::NotOpen(id))?;
        if artifact.claimed.swap(true, Ordering::Relaxed) {
            return Err(Error::MuPdf("PDF generation already claimed".into()));
        }
        self.pin_snapshot(&entry.source);
        Ok((id, file))
    }
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::PermissionsExt;
    use super::*;

    #[test]
    fn replacement_during_copy_and_reaping_live_or_foreign_files() {
        let dir = std::env::temp_dir().join(format!("document-copy-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let source = dir.join("book.pdf");
        let bytes = b"%PDF-1.7\nstartxref\n9\n%%EOF\n";
        fs::write(&source, bytes).unwrap();
        let result = Artifact::capture(&source, &dir, |from, to| {
            let other = dir.join("other");
            fs::write(&other, bytes)?;
            fs::rename(other, &source)?;
            copy_file(from, to)
        });
        assert!(result.is_err());
        let live = Artifact::capture(&source, &dir, copy_file).unwrap();
        assert_eq!(live.file.metadata().unwrap().mode() & 0o777, 0o600);
        assert_eq!(
            live.path.file_name().unwrap(),
            format!("view-{}.pdf", live.file.metadata().unwrap().ino()).as_str()
        );
        let dead = Artifact::create(&dir, private_file).unwrap();
        let gone = dead.path.clone();
        dead.file.unlock().unwrap();
        reap(&dir).unwrap();
        assert!(!gone.exists());
        assert_eq!(fs::read(&live.path).unwrap(), bytes);
        fs::rename(&source, &live.path).unwrap();
        let replacement = live.path.clone();
        drop(live);
        reap(&dir).unwrap();
        assert_eq!(fs::read(replacement).unwrap(), bytes);
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(private_directory(&dir).is_err());
        fs::remove_dir_all(dir).unwrap();
    }
}
