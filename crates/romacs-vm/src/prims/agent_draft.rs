//! A chat's unsent draft, kept beside its session's records by a worker of
//! its own, in the order asked: a slow disk holds up no key.
use super::{Fault, Value};
use crate::host;
use crate::worker_jobs::Stop;
use std::io::{self, Write};
use std::path::Path;
use std::time::Duration;

/// Whether a draft was written: false where its directory is gone.
pub(crate) struct Kept(pub(crate) io::Result<bool>);

impl Kept {
    pub(crate) fn failed() -> Self {
        Kept(Err(io::Error::other("the write failed")))
    }

    pub(crate) fn value(self) -> Result<Value, Fault> {
        self.0.map(Value::from_bool).map_err(|error| Fault::Error(format!("Agent draft: {error}")))
    }
}

/// Make TEXT, dated AT, what FILE holds, readable only by the user, by a
/// rename: a crash leaves the old or the new. False where its directory is
/// gone; one that cannot be reached is an error.
fn replace(file: &Path, text: &str, at: std::time::SystemTime) -> io::Result<bool> {
    use std::os::unix::fs::OpenOptionsExt;
    let temporary = file.with_extension(format!("{}.tmp", host::pid()));
    // One a crash left: this process has one writer, and the name its own.
    let _ = host::remove_file(&temporary);
    let written = host::open_output(&temporary, host::OpenOptions::new().write(true).create_new(true).mode(0o600))
        // HOST(escape): writes the draft and its date
        .and_then(|mut to| to.write_all(text.as_bytes()).and_then(|()| to.set_modified(at)))
        .and_then(|()| host::rename(&temporary, file));
    if written.is_err() { let _ = host::remove_file(&temporary); }
    match written {
        Err(gone) if gone.kind() == io::ErrorKind::NotFound => Ok(false),
        written => written.map(|()| true),
    }
}

// (romacs--agent-draft-write FILE TEXT AT): make TEXT what FILE holds,
// readable only by the user, by a rename, dated AT, a float time. A worker
// writes it, in the order asked, while the caller's turn waits parked. A
// failed write signals `error' and leaves FILE as it was. Return t, or nil
// when FILE's directory is gone.
defsubr! { name = "romacs--agent-draft-write", gnu = "romacs:agent-draft", effect = Global,
fn agent_draft_write(cx, file: Value, text: Value, at: Value) -> Next {
    let (file, text) = (cx.file_name_path(file)?, cx.string_text(text)?);
    let at = Duration::try_from_secs_f64(cx.float_value(at)?).ok().and_then(|at| std::time::SystemTime::UNIX_EPOCH.checked_add(at))
        .ok_or_else(|| Fault::Error("Agent draft: no such time".into()))?;
    cx.agent_draft_job(move |_: Stop<'_>| Kept(replace(&file, &text, at)))
}}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn a_draft_replaces_the_last_and_makes_no_directory() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("draft.txt");
        let at = std::time::SystemTime::UNIX_EPOCH + Duration::from_millis(1500);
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
}
