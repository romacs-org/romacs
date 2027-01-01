//! Shared symbol address lookup in already-open Unix shared libraries.
//!
//! Opening stays with each caller because `dlopen` runs library initializers
//! and each caller vouches for its own loading contract.
use std::ffi::c_void;

/// Resolve NAME in LIBRARY to its raw address without dereferencing or calling it.
pub(crate) fn symbol_address(
    library: &libloading::os::unix::Library,
    name: &[u8],
) -> Result<*mut c_void, libloading::Error> {
    // UNSAFE(libloading's symbol lookup is an unsafe fn)
    // SAFETY: LIBRARY is open, the opener already vouched for running the
    // library's code (including any IFUNC resolver dlsym runs), and the
    // returned address is never dereferenced or called through this type.
    unsafe { library.get::<*mut c_void>(name) }.map(libloading::os::unix::Symbol::as_raw_ptr)
}

#[cfg(test)]
mod tests {
    use crate::foreign::native as foreign;

    #[test]
    fn dynlib_foreign_preserves_success_missing_and_nul_diagnostics() {
        let abs = foreign::symbol(&[], b"abs").expect("process lookup for abs");
        assert_ne!(abs, 0);
        assert_eq!(foreign::symbol(&[], b"abs\0").expect("trailing NUL accepted by libloading"), abs);
        let libm = if cfg!(target_os = "macos") { b"libSystem.B.dylib".to_vec() } else { b"libm.so.6".to_vec() };
        assert_ne!(foreign::symbol(&[b"no-such-romacs-lib.so".to_vec(), libm], b"cos").expect("cos in libm"), 0);
        assert!(foreign::symbol(&[b"no-such-romacs-lib.so".to_vec()], b"abs").is_err());
        assert!(foreign::symbol(&[], b"no_such_romacs_symbol").is_err());
        assert_eq!(
            foreign::symbol(&[], b"a\0b").err().as_deref(),
            Some("could not create a C string from bytes")
        );
        assert_eq!(
            foreign::symbol(&[], b"a\0b\0").err().as_deref(),
            Some("could not create a C string from bytes with trailing null")
        );
    }
}
