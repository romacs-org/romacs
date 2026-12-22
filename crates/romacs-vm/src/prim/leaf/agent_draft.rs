//! A chat's unsent draft, kept beside its session's records by the worker
//! that scans them: a slow disk holds up no key.
use super::{Leaf, Value};
use super::agent_log::{Scanned, gated};
use crate::prim::Next;
use std::fs::OpenOptions;
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

impl Leaf<'_> {
    /// Keep TEXT in FILE, the turn parked meanwhile.
    pub(crate) fn agent_draft_write(&mut self, file: Value, text: Value) -> Next {
        gated()?;
        let (file, text) = (self.file_name_path(file)?, self.string_text(text)?);
        self.agent_rows_scan(&[], move |_| Scanned::Kept(replace(&file, &text)))
    }
}

/// Make TEXT what FILE holds, readable only by the user, by a rename: a
/// crash leaves the old or the new.
fn replace(file: &Path, text: &str) -> io::Result<()> {
    let temporary = file.with_extension(format!("{}.tmp", std::process::id()));
    let written = OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&temporary)
        .and_then(|mut to| to.write_all(text.as_bytes()))
        .and_then(|()| std::fs::rename(&temporary, file));
    if written.is_err() { let _ = std::fs::remove_file(&temporary); }
    written
}

#[test]
fn a_draft_replaces_the_last_and_makes_no_directory() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("draft.txt");
    for text in ["one", "\u{3bb}\n", ""] {
        replace(&file, text).unwrap();
        assert_eq!(std::fs::read_to_string(&file).unwrap(), text);
    }
    assert_eq!(std::fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!(replace(&dir.path().join("gone/draft.txt"), "x").unwrap_err().kind(), io::ErrorKind::NotFound);
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
}
