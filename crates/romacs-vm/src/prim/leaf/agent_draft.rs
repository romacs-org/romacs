//! A chat's unsent draft, kept beside its session's records by the worker
//! that scans them: a slow disk holds up no key.
use super::{Fault, Leaf, Value};
use super::agent_log::{Scanned, gated};
use crate::prim::Next;
use std::fs::OpenOptions;
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

impl Leaf<'_> {
    /// Keep TEXT in FILE, dated AT, the turn parked meanwhile.
    pub(crate) fn agent_draft_write(&mut self, file: Value, text: Value, at: Value) -> Next {
        gated()?;
        let (file, text) = (self.file_name_path(file)?, self.string_text(text)?);
        let at = self.float_value(at)?;
        let at = Duration::try_from_secs_f64(at).ok().and_then(|at| UNIX_EPOCH.checked_add(at))
            .ok_or_else(|| Fault::Error("Agent draft: no such time".into()))?;
        self.agent_rows_scan(&[], move |_| Scanned::Kept(replace(&file, &text, at)))
    }
}

/// Make TEXT, dated AT, what FILE holds, readable only by the user, by a
/// rename: a crash leaves the old or the new.  False where its directory is
/// gone; one that cannot be reached is an error.
fn replace(file: &Path, text: &str, at: SystemTime) -> io::Result<bool> {
    let temporary = file.with_extension(format!("{}.tmp", std::process::id()));
    // One a crash left: this process has one writer, and the name its own.
    let _ = std::fs::remove_file(&temporary);
    let written = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&temporary)
        .and_then(|mut to| to.write_all(text.as_bytes()).and_then(|()| to.set_modified(at)))
        .and_then(|()| std::fs::rename(&temporary, file));
    if written.is_err() { let _ = std::fs::remove_file(&temporary); }
    match written {
        Err(gone) if gone.kind() == io::ErrorKind::NotFound => Ok(false),
        written => written.map(|()| true),
    }
}

#[test]
fn a_draft_replaces_the_last_and_makes_no_directory() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("draft.txt");
    let at = UNIX_EPOCH + Duration::from_millis(1500);
    for text in ["one", "\u{3bb}\n", ""] {
        assert!(replace(&file, text, at).unwrap());
        assert_eq!(std::fs::read_to_string(&file).unwrap(), text);
    }
    assert_eq!(std::fs::metadata(&file).unwrap().modified().unwrap(), at);
    assert_eq!(std::fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
    assert!(!replace(&dir.path().join("gone/draft.txt"), "x", at).unwrap());
    // Not gone, out of reach: as a directory without search permission is, to root too.
    assert!(replace(&file.join("draft.txt"), "x", at).is_err());
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
}
