//! Scratch directories for a test's small files, in `TMPDIR`: a path short
//! enough for a Unix socket. Heavy artifacts use `disk_tempdir.rs`.

/// A fresh private directory, removed when dropped.
pub(crate) fn fast_tempdir(prefix: &str) -> tempfile::TempDir {
    tempfile::Builder::new().prefix(prefix).tempdir().unwrap()
}
