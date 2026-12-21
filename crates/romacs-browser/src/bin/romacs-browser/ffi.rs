//! The helper's unsafe operations, each in one small safe function.
//!
//! cef-rs wraps libcef's API safely, except where C hands back a raw
//! string; the helper also asks libcef for its version (a function the
//! bindings leave out) and adopts the control socket by descriptor number.

use std::ffi::{CStr, c_char, c_int};
use std::os::fd::{FromRawFd, OwnedFd};

// The helper's one link to libcef, the build's stub at link time. It is
// named here, not by the build script, so that rustc puts it before libc:
// libcef interposes `close` and finds libc's through `dlsym(RTLD_NEXT)`,
// which looks only at libraries loaded after it ("close symbol missing").
// Verbatim, the linker gets `-l:libcef.so`: a wrapper that adds the
// directory of each `-lNAME` it resolves to the rpath (nixpkgs' bintools
// wrapper, with NIX_STORE unset) would otherwise point the binary at the
// stub.
#[cfg_attr(target_os = "linux", link(name = "libcef.so", kind = "dylib", modifiers = "+verbatim"))]
// SAFETY: UNSAFE(a libcef export the bindings leave out; no crate in Cargo.lock declares it)
// the signature is `cef_version_info.h`'s.
unsafe extern "C" {
    /// `cef_version_info.h`: entry 0-2 CEF's major, minor, patch, 3 its
    /// commit number, 4-7 Chromium's major, minor, build, patch.
    fn cef_version_info(entry: c_int) -> c_int;
}

/// `cef_api_hash(VERSION, ENTRY)`: libcef's hash of that API, or `None`
/// when it does not serve VERSION. The first call fixes the version the
/// library serves the process.
pub fn api_hash(version: i32, entry: i32) -> Option<String> {
    let hash: *const c_char = cef::api_hash(version, entry);
    if hash.is_null() {
        return None;
    }
    // A raw C string is the API's answer, and no crate turns one into a
    // Rust string without trusting the pointer.
    // SAFETY: UNSAFE(a libcef-owned C string; no crate in Cargo.lock reads one safely)
    // a non-null return is a NUL-terminated string the library owns for the
    // life of the process (`cef_api_hash.h`).
    Some(unsafe { CStr::from_ptr(hash) }.to_string_lossy().into_owned())
}

/// The library's eight version entries (see [`cef_version_info`]).
pub fn version_info() -> [i32; 8] {
    std::array::from_fn(|entry| {
        let entry = c_int::try_from(entry).unwrap_or_default();
        // SAFETY: UNSAFE(calling the libcef export declared above)
        // `int cef_version_info(int entry)` takes and returns plain integers,
        // and libcef has exported it since CEF 3.
        unsafe { cef_version_info(entry) }
    })
}

/// The control socket the session left at descriptor FD.
///
/// # Errors
/// FD is not open.
pub fn adopt(fd: i32) -> std::io::Result<OwnedFd> {
    // HOST(fcntl, pure): validate the inherited number before taking ownership.
    // SAFETY: UNSAFE(rustix requires an already valid borrowed descriptor)
    // F_GETFD takes no third argument and reports EBADF for an invalid fd.
    if unsafe { libc::fcntl(fd, libc::F_GETFD) } < 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: UNSAFE(adopting an inherited descriptor by number; no crate in Cargo.lock can)
    // FD is open, checked above before any thread ran, and the session
    // started the helper with its control socket there for this process
    // alone.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

#[cfg(target_os = "macos")]
// SAFETY: UNSAFE(AppKit and the scoped CEF sandbox have no safe Rust bindings)
// Signatures match application.m, with C bool and no borrowed arguments.
unsafe extern "C" {
    fn romacs_load_framework() -> bool;
    fn romacs_application();
}

#[cfg(target_os = "macos")]
pub fn load_framework() {
    // SAFETY: UNSAFE(the staged framework must be loaded before any CEF call)
    // Called once from main, before dispatching to CEF or starting threads.
    if !unsafe { romacs_load_framework() } {
        std::process::exit(romacs_browser_proto::exit::INIT);
    }
}

#[cfg(target_os = "macos")]
pub fn application() {
    // SAFETY: UNSAFE(CEF requires an NSApplication implementing CefAppProtocol)
    // Only the browser process calls this once, on its main thread.
    unsafe { romacs_application() }
}
