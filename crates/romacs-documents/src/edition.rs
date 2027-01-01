//! One edition of a document: exactly the bytes its id was opened with.
//! Whoever shows or asks holds this value, and its drop lets the bytes go.

use std::fmt::Write as _;
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

use crate::{DocId, DocInfo, Error, Lease, registry::Entry};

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
        let identity = if let Some(known) = entry.identity.get() {
            entry.unchanged()?;
            known.clone()
        } else {
            let read = identity(&entry.source.path);
            entry.unchanged()?;
            let digest = read.map_err(|e| Error::MuPdf(e.to_string()))?;
            entry.identity.get_or_init(|| digest).clone()
        };
        Ok(Self { lease, file: entry.source.path.clone(), private: entry.artifact.get().is_some(), identity })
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

/// SHA-256 of the length in decimal, a newline, and the two 64 KiB ends.
pub(crate) fn identity(path: &Path) -> io::Result<String> {
    let mut file = File::open(path)?;
    let size = file.metadata()?.len();
    let mut bytes = format!("{size}\n").into_bytes();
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
