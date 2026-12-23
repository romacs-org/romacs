//! The store's entry names: each `NAME.gpg` under its directory, as pass(1)
//! lists them.  Hidden files and directories (`.git`, `.gpg-id`,
//! `.extensions`) are not entries; symbolic links are followed, as
//! pass's `tree -l` follows them, except into a directory the walk is
//! already inside.

use crate::host::ReadDir;
use std::io;
use std::os::unix::fs::MetadataExt;
use std::path::Path;

/// The names of the entries under ROOT, sorted, each relative to ROOT,
/// `/`-separated and without `.gpg`.  An unreadable subdirectory has no
/// entries; ROOT itself must be readable.  POLL is asked at each file,
/// and its error ends the walk.
pub(crate) fn entries<E>(root: &Path, poll: impl FnMut() -> Result<(), E>) -> Result<io::Result<Vec<String>>, E> {
    let opened = crate::host::metadata(root).and_then(|meta| Ok(((meta.dev(), meta.ino()), crate::host::read_dir(root)?)));
    let (identity, listing) = match opened {
        Ok(opened) => opened,
        Err(error) => return Ok(Err(error)),
    };
    let mut walk = Walk { ancestors: vec![identity], found: Vec::new(), poll };
    walk.directory(listing, "")?;
    walk.found.sort_unstable();
    Ok(Ok(walk.found))
}

struct Walk<P> {
    /// The directories the walk is inside, by device and inode, so a link
    /// back to one of them is not followed.
    ancestors: Vec<(u64, u64)>,
    found: Vec<String>,
    poll: P,
}

impl<E, P: FnMut() -> Result<(), E>> Walk<P> {
    /// LISTING's entries under PREFIX.
    fn directory(&mut self, listing: ReadDir, prefix: &str) -> Result<(), E> {
        for item in listing.flatten() {
            (self.poll)()?;
            let name = item.file_name();
            let Some(name) = name.to_str().filter(|name| !name.starts_with('.')) else { continue };
            let path = item.path();
            // Through a link to what it names, as `tree -l'.
            let Ok(meta) = crate::host::metadata(&path) else { continue };
            if meta.file_type().is_dir() {
                let identity = (meta.dev(), meta.ino());
                if self.ancestors.contains(&identity) { continue; }
                let Ok(listing) = crate::host::read_dir(&path) else { continue };
                self.ancestors.push(identity);
                self.directory(listing, &format!("{prefix}{name}/"))?;
                self.ancestors.pop();
            } else if let Some(stem) = name.strip_suffix(".gpg").filter(|stem| !stem.is_empty()) {
                self.found.push(format!("{prefix}{stem}"));
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn entries_are_the_gpg_files_by_relative_name() {
        let root = std::env::temp_dir().join(format!("romacs-pass-store-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        for dir in ["email", "xmpp/chat.example.org", ".git/objects", "empty"] {
            std::fs::create_dir_all(root.join(dir)).unwrap();
        }
        for file in ["email/a.gpg", "xmpp/chat.example.org/me.gpg", "top.gpg", ".gpg-id",
                     "notes.txt", ".git/objects/x.gpg", ".hidden.gpg", ".gpg"] {
            std::fs::write(root.join(file), b"").unwrap();
        }
        std::os::unix::fs::symlink(root.join("email"), root.join("mail-link")).unwrap();
        // A link back into the walk is not followed.
        std::os::unix::fs::symlink(&root, root.join("email/loop")).unwrap();
        let mut polls = 0;
        let names = entries(&root, || { polls += 1; Ok::<_, ()>(()) }).unwrap().unwrap();
        // A press ends the walk at the next file.
        let mut left = polls - 1;
        let quit = entries(&root, || { left -= 1; if left == 0 { Err("quit") } else { Ok(()) } });
        assert_eq!((quit.unwrap_err(), left), ("quit", 0));
        std::fs::remove_dir_all(&root).unwrap();
        assert_eq!(names, ["email/a", "mail-link/a", "top", "xmpp/chat.example.org/me"]);
        assert!(entries(Path::new("/nonexistent-romacs-pass-store"), || Ok::<_, ()>(())).unwrap().is_err());
    }
}
