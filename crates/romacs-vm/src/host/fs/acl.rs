//! Darwin's extended ACLs (sys/acl.h), which are not extended attributes:
//! the system keeps them in the file's security descriptor and enforces
//! them. GNU's calls, as fileio.c and gnulib's get- and set-permissions
//! make them there: `acl_get_file` asks only `ACL_TYPE_EXTENDED` (the POSIX
//! types answer EINVAL), and `acl_set_file` sets the one ACL whichever type
//! it is given. A file with no extended ACL answers ENOENT.
use std::ffi::{CStr, c_char, c_int, c_void};
use std::fs::File;
use std::io;
use std::os::fd::AsRawFd;
use std::path::Path;
use std::ptr::NonNull;

use super::path_c_string;
use crate::host::bytes;
use crate::host::record::{building, encoded, errno, gate, probed};
use serde_json::json;

/// sys/acl.h's `acl_type_t` values GNU passes.
const ACL_TYPE_EXTENDED: c_int = 0x100;
const ACL_TYPE_ACCESS: c_int = 0;
/// sys/acl.h's `ACL_FIRST_ENTRY`.
const ACL_FIRST_ENTRY: c_int = 0;

/// `struct _acl`, which only the C library sees inside.
#[repr(C)]
struct RawAcl {
    _private: [u8; 0],
}

// UNSAFE(no crate in Cargo.lock binds Darwin's sys/acl.h: the libc crate declares none of it)
// SAFETY: these are sys/acl.h's own declarations, `acl_type_t` and
// `acl_entry_id_t` being C enums of int size: each takes a NUL-terminated
// path or text, a descriptor, or an ACL handle the library allocated,
// returns NULL or -1 with errno set on failure, and `acl_free` gives back
// an ACL or a string the library allocated.
unsafe extern "C" {
    fn acl_get_file(path: *const c_char, kind: c_int) -> *mut RawAcl;
    fn acl_get_fd(fd: c_int) -> *mut RawAcl;
    fn acl_set_file(path: *const c_char, kind: c_int, acl: *mut RawAcl) -> c_int;
    fn acl_set_fd(fd: c_int, acl: *mut RawAcl) -> c_int;
    fn acl_from_text(text: *const c_char) -> *mut RawAcl;
    fn acl_to_text(acl: *mut RawAcl, len: *mut isize) -> *mut c_char;
    fn acl_init(count: c_int) -> *mut RawAcl;
    fn acl_get_entry(acl: *mut RawAcl, entry_id: c_int, entry: *mut *mut c_void) -> c_int;
    fn acl_free(object: *mut c_void) -> c_int;
}

/// An extended ACL the C library allocated, freed on drop.
pub struct Acl(NonNull<RawAcl>);

impl Drop for Acl {
    // HOST(pure): frees memory the C library allocated, touching no file
    fn drop(&mut self) {
        // UNSAFE(no crate in Cargo.lock binds Darwin's sys/acl.h)
        // SAFETY: the library allocated this ACL and nothing else frees it.
        unsafe { acl_free(self.0.as_ptr().cast()) };
    }
}

impl Acl {
    /// `acl_from_text`: TEXT's ACL, in the form `acl_to_text` writes.
    ///
    /// # Errors
    /// Returns the conversion's errno (EINVAL for text it cannot read).
    // HOST(pure): parses text into a value, touching no file
    pub fn from_text(text: &CStr) -> io::Result<Self> {
        // UNSAFE(no crate in Cargo.lock binds Darwin's sys/acl.h)
        // SAFETY: TEXT is NUL-terminated and outlives the call.
        owned(unsafe { acl_from_text(text.as_ptr()) })
    }

    /// `acl_init (0)`: an ACL with no entries, which removes a file's.
    ///
    /// # Errors
    /// Returns the allocation's errno.
    // HOST(pure): builds a value, touching no file
    pub fn empty() -> io::Result<Self> {
        // UNSAFE(no crate in Cargo.lock binds Darwin's sys/acl.h)
        // SAFETY: acl_init takes a count and returns a new ACL or NULL.
        owned(unsafe { acl_init(0) })
    }

    /// Whether the ACL has no entry: gnulib's `acl_extended_nontrivial`
    /// negated (`acl_get_entry` answers -1 at the end).
    // HOST(pure): reads a value, touching no file
    #[must_use]
    pub fn is_empty(&self) -> bool {
        let mut entry = std::ptr::null_mut();
        // UNSAFE(no crate in Cargo.lock binds Darwin's sys/acl.h)
        // SAFETY: the ACL is live; ENTRY is a valid place for the entry.
        unsafe { acl_get_entry(self.0.as_ptr(), ACL_FIRST_ENTRY, &raw mut entry) != 0 }
    }

    /// `acl_to_text`: the ACL in Darwin's text form, a user or group named
    /// as the membership service names it.
    ///
    /// # Errors
    /// Returns the conversion's errno.
    fn text(&self) -> io::Result<Vec<u8>> {
        // UNSAFE(no crate in Cargo.lock binds Darwin's sys/acl.h)
        // SAFETY: the ACL is live; a NULL length pointer is allowed.
        let text = unsafe { acl_to_text(self.0.as_ptr(), std::ptr::null_mut()) };
        if text.is_null() {
            return Err(io::Error::last_os_error());
        }
        // UNSAFE(no crate in Cargo.lock binds Darwin's sys/acl.h)
        // SAFETY: acl_to_text returned a NUL-terminated string the library
        // allocated, copied here before acl_free gives it back once.
        let bytes = unsafe { CStr::from_ptr(text) }.to_bytes().to_vec();
        // UNSAFE(no crate in Cargo.lock binds Darwin's sys/acl.h)
        // SAFETY: as above; TEXT is not used after this.
        unsafe { acl_free(text.cast()) };
        Ok(bytes)
    }
}

/// RAW as an owned ACL, or the errno a NULL result left.
fn owned(raw: *mut RawAcl) -> io::Result<Acl> {
    NonNull::new(raw).map(Acl).ok_or_else(io::Error::last_os_error)
}

/// An ACL read's answer: None for ENOENT, which on Darwin is a file with no
/// extended ACL as well as a missing one.
fn present(acl: io::Result<Acl>) -> io::Result<Option<Acl>> {
    match acl {
        Ok(acl) => Ok(Some(acl)),
        Err(e) if e.raw_os_error() == Some(libc::ENOENT) => Ok(None),
        Err(e) => Err(e),
    }
}

/// The extended ACL of the file PATH names, following a symlink, in
/// `acl_to_text`'s form; None when it has none or is missing. A keyed
/// probe, Linux's `posix_acl` probe kind.
///
/// # Errors
/// Returns path conversion, `acl_get_file` or `acl_to_text` errors.
// HOST(pure): a stat, a listing or a path query
pub fn extended_acl_text(path: &Path) -> io::Result<Option<Vec<u8>>> {
    let result = (|| {
        let name = path_c_string(path)?;
        // UNSAFE(no crate in Cargo.lock binds Darwin's sys/acl.h)
        // SAFETY: NAME is NUL-terminated and outlives the call.
        let acl = present(owned(unsafe { acl_get_file(name.as_ptr(), ACL_TYPE_EXTENDED) }))?;
        acl.map(|acl| acl.text()).transpose()
    })();
    if building() {
        let observed = match &result { Ok(Some(text)) => encoded(text), Ok(None) => json!(null), Err(e) => errno(e) };
        probed("acl", path, observed);
    }
    crate::host_calls::counted("acl", || result)
}

/// The extended ACL of the open FILE (`acl_get_fd`), None when it has none.
///
/// # Errors
/// Returns the `acl_get_fd` errno.
// HOST(pure): a stat, a listing or a path query
pub fn descriptor_acl(file: &File) -> io::Result<Option<Acl>> {
    // UNSAFE(no crate in Cargo.lock binds Darwin's sys/acl.h)
    // SAFETY: FILE's descriptor is open for the call.
    crate::host_calls::counted("acl-fd", || present(owned(unsafe { acl_get_fd(file.as_raw_fd()) })))
}

/// Set the extended ACL of the file PATH names to ACL, as GNU's
/// `set-file-acl` does (`acl_set_file` with `ACL_TYPE_ACCESS`, which
/// Darwin takes as its one extended ACL).
///
/// # Errors
/// A world build returns `EPERM`. Otherwise returns a path conversion or
/// `acl_set_file` error.
// HOST(escape): changes a file's metadata others see
pub fn set_extended_acl(path: &Path, acl: &Acl) -> io::Result<()> {
    gate(|| format!("set ACL of {}", bytes(path)))?;
    let name = path_c_string(path)?;
    crate::host_calls::counted("set-acl", || {
        // UNSAFE(no crate in Cargo.lock binds Darwin's sys/acl.h)
        // SAFETY: NAME is NUL-terminated and ACL is live for the call.
        let status = unsafe { acl_set_file(name.as_ptr(), ACL_TYPE_ACCESS, acl.0.as_ptr()) };
        if status == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
    })
}

/// Set the extended ACL of the open output FILE to ACL (`acl_set_fd`):
/// `copy-file`'s, on a descriptor its open already gated.
///
/// # Errors
/// Returns the `acl_set_fd` errno.
// HOST(escape): changes a file's metadata others see
pub fn set_descriptor_acl(file: &File, acl: &Acl) -> io::Result<()> {
    crate::host_calls::counted("set-acl-fd", || {
        // UNSAFE(no crate in Cargo.lock binds Darwin's sys/acl.h)
        // SAFETY: FILE's descriptor is open and ACL is live for the call.
        let status = unsafe { acl_set_fd(file.as_raw_fd(), acl.0.as_ptr()) };
        if status == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    /// A disposable file under a fresh directory, with `chmod +a`'s ACL
    /// when ENTRY is given: an allow entry, which never stops the
    /// directory's removal.
    fn fixture(dir: &tempfile::TempDir, name: &str, entry: Option<&str>) -> std::path::PathBuf {
        let path = dir.path().join(name);
        std::fs::write(&path, b"x").unwrap();
        if let Some(entry) = entry {
            assert!(Command::new("/bin/chmod").arg("+a").arg(entry).arg(&path).status().unwrap().success());
        }
        path
    }

    #[test]
    fn a_file_without_an_extended_acl_or_missing_answers_none() {
        let dir = tempfile::tempdir().unwrap();
        let plain = fixture(&dir, "plain", None);
        assert_eq!(extended_acl_text(&plain).unwrap(), None);
        assert_eq!(extended_acl_text(&dir.path().join("missing")).unwrap(), None);
        assert!(descriptor_acl(&File::open(&plain).unwrap()).unwrap().is_none());
    }

    #[test]
    fn an_extended_acl_round_trips_through_text_path_and_descriptor() {
        let dir = tempfile::tempdir().unwrap();
        let source = fixture(&dir, "source", Some("everyone allow read"));
        let text = extended_acl_text(&source).unwrap().expect("chmod +a set an ACL");
        assert!(text.starts_with(b"!#acl 1\n"), "{}", String::from_utf8_lossy(&text));
        assert!(String::from_utf8_lossy(&text).contains("allow:read"));

        let by_path = fixture(&dir, "by-path", None);
        let acl = Acl::from_text(&std::ffi::CString::new(text.clone()).unwrap()).unwrap();
        assert!(!acl.is_empty());
        set_extended_acl(&by_path, &acl).unwrap();
        assert_eq!(extended_acl_text(&by_path).unwrap().as_ref(), Some(&text));

        let by_fd = fixture(&dir, "by-fd", None);
        let source_acl = descriptor_acl(&File::open(&source).unwrap()).unwrap().unwrap();
        set_descriptor_acl(&File::options().write(true).open(&by_fd).unwrap(), &source_acl).unwrap();
        assert_eq!(extended_acl_text(&by_fd).unwrap().as_ref(), Some(&text));

        let empty = Acl::empty().unwrap();
        assert!(empty.is_empty());
        set_descriptor_acl(&File::options().write(true).open(&by_fd).unwrap(), &empty).unwrap();
        assert!(descriptor_acl(&File::open(&by_fd).unwrap()).unwrap().is_none_or(|acl| acl.is_empty()));
    }

    #[test]
    fn unreadable_acl_text_is_refused() {
        assert!(Acl::from_text(c"not an acl").is_err());
    }
}
