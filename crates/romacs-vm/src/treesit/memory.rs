//! What the runtime holds, counted for the thread that asked: a parse is
//! given up past a ceiling (`super::bound`), which no count of its steps
//! gives, as one step can allocate any amount. The runtime's allocator, which
//! `native` gives it, is libc's with that count.

use std::cell::Cell;
use std::ffi::c_void;

thread_local! {
    /// The bytes the runtime took on this thread less those it freed here:
    /// only its change over a parse means anything, as a tree is freed
    /// wherever it is dropped.
    static HELD: Cell<isize> = const { Cell::new(0) };
}

/// The bytes the runtime holds, as this thread counts them.
pub(super) fn held() -> isize {
    HELD.with(Cell::get)
}

/// The bytes of the block AT, none for null.
fn size(at: *mut c_void) -> isize {
    #[cfg(target_os = "macos")]
    // SAFETY: AT is null or a live block of libc's.
    // UNSAFE(no safe crate asks libc for a block's size)
    let size = unsafe { libc::malloc_size(at) };
    #[cfg(not(target_os = "macos"))]
    // SAFETY: as above.
    // UNSAFE(no safe crate asks libc for a block's size)
    let size = unsafe { libc::malloc_usable_size(at) };
    size.cast_signed()
}

/// A block just made of WANTED bytes, counted; the process ends without
/// one, as it does under the runtime's own allocator.
fn made(at: *mut c_void, wanted: usize) -> *mut c_void {
    if at.is_null() && wanted > 0 {
        std::alloc::handle_alloc_error(std::alloc::Layout::array::<u8>(wanted).unwrap_or(std::alloc::Layout::new::<u8>()));
    }
    HELD.with(|held| held.set(held.get() + size(at)));
    at
}

pub(super) extern "C" fn malloc(wanted: usize) -> *mut c_void {
    // SAFETY: any size is libc's to answer.
    // UNSAFE(the runtime's blocks are libc's)
    made(unsafe { libc::malloc(wanted) }, wanted)
}
pub(super) extern "C" fn calloc(count: usize, each: usize) -> *mut c_void {
    // SAFETY: any size is libc's to answer.
    // UNSAFE(the runtime's blocks are libc's)
    made(unsafe { libc::calloc(count, each) }, count.saturating_mul(each))
}
/// # Safety
/// AT is null or a live block of `malloc`, `calloc` or `realloc`.
// UNSAFE(the runtime calls it through a C pointer, with a block of its own)
pub(super) unsafe extern "C" fn realloc(at: *mut c_void, wanted: usize) -> *mut c_void {
    HELD.with(|held| held.set(held.get() - size(at)));
    // SAFETY: the runtime passes null or a live block of `malloc`'s.
    // UNSAFE(the runtime's blocks are libc's)
    made(unsafe { libc::realloc(at, wanted) }, wanted)
}
/// # Safety
/// AT is null or a live block of `malloc`, `calloc` or `realloc`.
// UNSAFE(the runtime calls it through a C pointer, with a block of its own)
pub(super) unsafe extern "C" fn free(at: *mut c_void) {
    HELD.with(|held| held.set(held.get() - size(at)));
    // SAFETY: the runtime passes null or a live block of `malloc`'s.
    // UNSAFE(the runtime's blocks are libc's)
    unsafe { libc::free(at) }
}
