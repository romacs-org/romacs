//! One edition of a document: exactly the bytes its id was opened with.
//! Whoever shows or asks holds this value, and its drop lets the bytes go.

use std::fmt::Write as _;
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

use crate::registry::{Entry, Source};
use crate::{DocId, DocInfo, Error, Lease, artifact::Revision};

const END: u64 = 64 * 1024;

/// An opened edition, held until this drops.
pub struct Edition {
    lease: Lease,
    file: PathBuf,
    private: bool,
    identity: String,
}

impl Edition {
    pub(crate) fn new(lease: Lease, entry: &Entry) -> Result<Self, Error> {
        // Keep the public inode even if its name moves. Private files are
        // already owned by the entry and may be recaptured if cleared.
        if entry.artifact.get().is_none() && entry.file.get().is_none() {
            let file = File::open(&entry.source.path).map_err(|_| Error::Changed)?;
            entry.verify(&file)?;
            let _ = entry.file.set(file);
        }
        let file = entry.path()?;
        let identity = if let Some(known) = entry.identity.get() {
            entry.unchanged()?;
            known.clone()
        } else {
            let read = identity(&file);
            entry.unchanged()?;
            let digest = read.map_err(|e| Error::MuPdf(e.to_string()))?;
            entry.identity.get_or_init(|| digest).clone()
        };
        Ok(Self { lease, file, private: entry.artifact.get().is_some(), identity })
    }

    #[must_use]
    pub fn id(&self) -> DocId {
        self.lease.info().id
    }

    #[must_use]
    pub fn info(&self) -> &DocInfo {
        self.lease.info()
    }

    /// Where its bytes are: a private copy, or the public file if none was made.
    #[must_use]
    pub fn file(&self) -> &Path {
        &self.file
    }

    #[must_use]
    pub fn is_private(&self) -> bool {
        self.private
    }

    /// What notes are kept under: the digest `documents-store-identity` makes.
    #[must_use]
    pub fn identity(&self) -> &str {
        &self.identity
    }
}

impl Entry {
    fn path(&self) -> Result<PathBuf, Error> {
        self.file.get().map_or_else(|| Ok(self.source.path.clone()), |file| {
            descriptor_path(file).map_err(|_| Error::Changed)
        })
    }

    /// Each worker needs its own seek position on the opened inode.
    pub(crate) fn open(
        &self,
        open: impl Fn(&Source) -> Result<mupdf::Document, Error>,
    ) -> Result<mupdf::Document, Error> {
        let Some(file) = self.file.get() else { return open(&self.source) };
        // A replacement can change ctime during open. Compare both revisions now.
        let matches = |path: &Path| {
            matches!(
                (path.metadata(), file.metadata()),
                (Ok(named), Ok(held)) if Revision::from(&named) == Revision::from(&held)
            )
        };
        let mut source = Source { path: self.path()?, ..self.source.clone() };
        let directory;
        let doc = if let Ok(doc) = open(&source) {
            doc
        } else {
            // MuPDF sometimes needs the extension. Hold the directory so
            // swapping it away and back cannot redirect the name mid-open.
            let path = &self.source.path;
            directory = File::open(path.parent().ok_or(Error::Changed)?).map_err(|_| Error::Changed)?;
            source.path = descriptor_path(&directory)
                .map_err(|_| Error::Changed)?
                .join(path.file_name().ok_or(Error::Changed)?);
            if !matches(&source.path) {
                return Err(Error::Changed);
            }
            open(&source)?
        };
        if !matches(&source.path) {
            return Err(Error::Changed);
        }
        Ok(doc)
    }

    /// Check the opened bytes before and after each read, including cache hits.
    pub(crate) fn unchanged(&self) -> Result<(), Error> {
        if let Some(file) = self.file.get() {
            self.verify(file)
        } else if self.artifact.get().is_none() && self.source.has_changed() {
            Err(Error::Changed)
        } else {
            Ok(())
        }
    }

    fn verify(&self, file: &File) -> Result<(), Error> {
        let revision = || file.metadata().map(|m| Revision::from(&m)).map_err(|_| Error::Changed);
        let before = self.source.revision.as_ref().ok_or(Error::Changed)?;
        let now = revision()?;
        if *before == now { return Ok(()); }
        if before.only_ctime_differs(&now)
            && let Some(original) = self.identity.get()
            && identity(&self.path()?).as_ref().is_ok_and(|id| id == original)
            && revision()? == now
        {
            return Ok(());
        }
        Err(Error::Changed)
    }
}

#[cfg(target_os = "linux")]
fn descriptor_path(file: &File) -> io::Result<PathBuf> {
    use std::os::fd::AsRawFd;
    Ok(PathBuf::from(format!("/proc/self/fd/{}", file.as_raw_fd())))
}

#[cfg(target_os = "macos")]
fn descriptor_path(file: &File) -> io::Result<PathBuf> {
    use std::os::unix::ffi::OsStringExt;
    Ok(std::ffi::OsString::from_vec(rustix::fs::getpath(file)?.into_bytes()).into())
}

/// SHA-256 of the length in decimal, a newline, and the two 64 KiB ends.
pub(crate) fn identity(path: &Path) -> io::Result<String> {
    let mut file = File::open(path)?;
    let size = file.metadata()?.len();
    let mut bytes = format!("{size}\n").into_bytes();
    bytes.reserve_exact(usize::try_from(size.min(2 * END)).map_err(io::Error::other)?);
    (&mut file).take(END).read_to_end(&mut bytes)?;
    if size > END {
        file.seek(SeekFrom::Start(END.max(size - END)))?;
        file.take(END).read_to_end(&mut bytes)?;
    }
    Ok(Sha256::digest(&bytes).iter().fold(String::new(), |mut hex, byte| {
        let _ = write!(hex, "{byte:02x}");
        hex
    }))
}
