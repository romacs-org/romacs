//! Platform operations for world arenas. Darwin uses an unlinked sparse
//! file for builders and the buffered copy and explicit zeroing paths.
use std::os::fd::{BorrowedFd, OwnedFd};

/// World mappings require a supported 64-bit address layout.
#[must_use]
pub fn images_possible() -> bool {
    cfg!(any(target_os = "linux", all(target_os = "macos", target_arch = "aarch64")))
}

/// Whether `memory_file` works here (`save::saves_possible`).
pub(super) const MEMORY_FILES: bool = cfg!(target_os = "linux");

/// Whether live images can be made here (`save::saves_possible`): where
/// world images can, the save arena being memory on both.
pub(super) const LIVE_SAVES: bool = cfg!(any(target_os = "linux", all(target_os = "macos", target_arch = "aarch64")));

/// Whether a live image is restored by copying it out of a shared mapping
/// (`restore::adopt_live`): where a memory file cannot be mapped private,
/// as Darwin's POSIX shared memory cannot (`EINVAL`).
pub(super) const LIVE_COPIES: bool = cfg!(target_os = "macos");

/// A fresh unlinked memory file of exactly LEN bytes for a live image
/// (`save::write_live`): a memfd here, written by the kernel.
#[cfg(target_os = "linux")]
pub(super) fn live_file(len: usize) -> std::io::Result<OwnedFd> {
    let fd = memory_file(c"romacs-live-image")?;
    // HOST(rustix::file, pure): in-process memory: sizing the live image's unlinked memory file
    rustix::fs::ftruncate(&fd, len as u64)?;
    Ok(fd)
}

/// A fresh unlinked POSIX shared memory object of exactly LEN bytes for a
/// live image (`save::write_live`): Darwin has no memfd, and its shared
/// memory takes one size only, so it is sized once here.
#[cfg(target_os = "macos")]
pub(super) fn live_file(len: usize) -> std::io::Result<OwnedFd> {
    shared_memory(len)
}

/// A fresh POSIX shared memory object of exactly LEN bytes, close-on-exec
/// (`shm_open` sets `FD_CLOEXEC`), whose name exists only between its open
/// and its unlink. Nothing on disk. Compiled everywhere so Linux tests the
/// path Darwin takes.
#[cfg_attr(all(target_os = "linux", not(test)), expect(dead_code, reason = "Darwin's live image file; Linux tests it"))]
pub(super) fn shared_memory(len: usize) -> std::io::Result<OwnedFd> {
    use std::os::fd::FromRawFd;
    const PREFIX: &[u8] = b"/romacs-live-";
    const ALPHABET: &[u8; 32] = b"abcdefghijklmnopqrstuvwxyz234567";
    // Darwin allows 31 bytes of name: the prefix and 16 random letters.
    let mut name = [0_u8; 30];
    for _ in 0..8 {
        let mut entropy = [0_u8; 16];
        if !random(&mut entropy) {
            return Err(std::io::Error::other("no entropy for a live image name"));
        }
        name[..PREFIX.len()].copy_from_slice(PREFIX);
        for (slot, byte) in name[PREFIX.len()..29].iter_mut().zip(entropy) {
            *slot = ALPHABET[usize::from(byte & 31)];
        }
        name[29] = 0;
        let flags = libc::O_CREAT | libc::O_EXCL | libc::O_RDWR;
        // HOST(libc::shm_open, acquisition): a live image's private shared memory, unlinked below
        // UNSAFE(rustix's shm is not a feature of this crate, and Darwin's shm_open is variadic)
        // SAFETY: NAME is NUL-terminated; the mode is passed as c_uint, which
        // is mode_t on Linux and the promoted variadic argument on Darwin.
        let raw = unsafe { libc::shm_open(name.as_ptr().cast(), flags, 0o600 as libc::c_uint) };
        if raw < 0 {
            let error = std::io::Error::last_os_error();
            if error.raw_os_error() == Some(libc::EEXIST) {
                continue;
            }
            return Err(error);
        }
        // UNSAFE(a descriptor from a libc call is adopted unsafely)
        // SAFETY: shm_open returned a fresh descriptor this call alone owns.
        let fd = unsafe { OwnedFd::from_raw_fd(raw) };
        // HOST(libc::shm_unlink, escape): drop the name before anything is written
        // UNSAFE(as shm_open's)
        // SAFETY: NAME is NUL-terminated.
        if unsafe { libc::shm_unlink(name.as_ptr().cast()) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
        // HOST(rustix::file, pure): the one size Darwin's shared memory takes
        rustix::fs::ftruncate(&fd, len as u64)?;
        return Ok(fd);
    }
    Err(std::io::Error::from_raw_os_error(libc::EEXIST))
}

/// Whether FD's file keeps the size STAT gives it: Darwin's shared memory,
/// which has no file type and takes one size only. A file a peer may still
/// shrink could fault a copy from it.
#[cfg(target_os = "macos")]
pub(super) fn fixed_size(stat: &rustix::fs::Stat) -> bool {
    rustix::fs::FileType::from_raw_mode(stat.st_mode) == rustix::fs::FileType::Unknown
}

/// Linux copies no live image from a shared mapping (`LIVE_COPIES`); a
/// regular file of the right size passes for tests.
#[cfg(target_os = "linux")]
pub(super) fn fixed_size(stat: &rustix::fs::Stat) -> bool {
    rustix::fs::FileType::from_raw_mode(stat.st_mode) == rustix::fs::FileType::RegularFile
}

/// Let the system take the whole OS pages of AT..AT+LEN when it needs
/// them (`MADV_FREE`): they may keep their bytes, so the caller treats
/// them as dirty. Whether the advice was taken.
pub(super) fn free_pages(at: usize, len: usize) -> bool {
    let Some((at, len)) = super::map::whole_os_pages(at, len) else { return true };
    // UNSAFE(madvise on memory this module maps has no safe wrapper: rustix's is unsafe)
    // SAFETY: the caller passes pages of its private save arena that no
    // pass holds; MADV_FREE leaves them mapped and readable.
    unsafe { libc::madvise(at as *mut libc::c_void, len, libc::MADV_FREE) == 0 }
}

/// A memory file named NAME, close-on-exec.
#[cfg(target_os = "linux")]
pub(super) fn memory_file(name: &std::ffi::CStr) -> rustix::io::Result<OwnedFd> {
    // HOST(rustix::file, pure): in-process memory: an arena's unlinked memory file, which no other
    // process sees. The name is static, so nothing allocates.
    rustix::fs::memfd_create(name, rustix::fs::MemfdFlags::CLOEXEC)
}

#[cfg(target_os = "linux")]
pub(super) fn builder_file() -> rustix::io::Result<OwnedFd> {
    memory_file(c"romacs-world")
}

#[cfg(target_os = "macos")]
pub(super) fn memory_file(_name: &std::ffi::CStr) -> rustix::io::Result<OwnedFd> {
    Err(rustix::io::Errno::NOSYS)
}

/// Only a world builder may use disk backing. A live session copy can
/// contain private user data and requires memory-only storage. This runs
/// inside the allocator, before any heap allocation is possible.
#[cfg(target_os = "macos")]
pub(super) fn builder_file() -> rustix::io::Result<OwnedFd> {
    let mut path = *b"/private/tmp/romacs-world-XXXXXXXXXXXXXXXXXXXXXXXX\0";
    let mut entropy = [0; 24];
    if !random(&mut entropy) {
        return Err(rustix::io::Errno::IO);
    }
    for (slot, byte) in path[b"/private/tmp/romacs-world-".len()..].iter_mut().zip(entropy) {
        *slot = b"abcdefghijklmnopqrstuvwxyz234567"[usize::from(byte & 31)];
    }
    let path = std::ffi::CStr::from_bytes_with_nul(&path).map_err(|_| rustix::io::Errno::INVAL)?;
    let flags = rustix::fs::OFlags::CREATE | rustix::fs::OFlags::EXCL | rustix::fs::OFlags::CLOEXEC | rustix::fs::OFlags::RDWR;
    // HOST(rustix::file, acquisition): private sparse backing for the builder's first allocation
    let fd = rustix::fs::open(path, flags, rustix::fs::Mode::RUSR | rustix::fs::Mode::WUSR)?;
    // HOST(rustix::file, escape): remove the empty backing before any data is written
    rustix::fs::unlink(path)?;
    Ok(fd)
}

/// Drop LEN bytes of FD's pages from OFFSET, keeping its size: they read
/// as zero again.
#[cfg(target_os = "linux")]
pub(super) fn punch(fd: BorrowedFd<'_>, offset: u64, len: u64) -> rustix::io::Result<()> {
    let punch = rustix::fs::FallocateFlags::PUNCH_HOLE | rustix::fs::FallocateFlags::KEEP_SIZE;
    // HOST(pure): in-process memory: punches holes in an arena's unlinked memory file, which no other process sees
    rustix::fs::fallocate(fd, punch, offset, len)
}

/// Refused: no hole punching here.
#[cfg(target_os = "macos")]
pub(super) fn punch(_fd: BorrowedFd<'_>, _offset: u64, _len: u64) -> rustix::io::Result<()> { Err(rustix::io::Errno::NOSYS) }

/// Up to WANT bytes of FROM at INPUT to TO at OUTPUT, by the kernel.
#[cfg(target_os = "linux")]
pub(super) fn copy_file_range(from: BorrowedFd<'_>, input: &mut u64, to: BorrowedFd<'_>, output: &mut u64, want: usize) -> rustix::io::Result<usize> {
    // HOST(rustix::file, thread, escape): copies the builder arena's backing file into the image file the builder
    // opened through host
    rustix::fs::copy_file_range(from, Some(input), to, Some(output), want)
}

/// Refused: the caller copies through a buffer.
#[cfg(target_os = "macos")]
pub(super) fn copy_file_range(_from: BorrowedFd<'_>, _input: &mut u64, _to: BorrowedFd<'_>, _output: &mut u64, _want: usize) -> rustix::io::Result<usize> {
    Err(rustix::io::Errno::NOSYS)
}

/// Fill BYTES with entropy, allocating nothing: whether it was.
#[cfg(target_os = "linux")]
pub(super) fn random(bytes: &mut [u8]) -> bool {
    // HOST(rustix::query, pure): a random arena address; no Lisp value depends on it
    rustix::rand::getrandom(&mut *bytes, rustix::rand::GetRandomFlags::empty()) == Ok(bytes.len())
}

/// Fill BYTES with entropy (`getentropy`), allocating nothing: whether it was.
#[cfg(target_os = "macos")]
pub(super) fn random(bytes: &mut [u8]) -> bool {
    // A random arena address; no Lisp value depends on it.
    getrandom::fill(bytes).is_ok()
}

/// The flag that maps at an address only where nothing is mapped.
#[cfg(target_os = "linux")]
pub(super) const NO_REPLACE: rustix::mm::MapFlags = rustix::mm::MapFlags::FIXED_NOREPLACE;

/// No flag: macOS has no `MAP_FIXED_NOREPLACE`, so the address is a hint,
/// which replaces nothing, and a mapping placed elsewhere is undone
/// (`map::map`).
#[cfg(target_os = "macos")]
pub(super) const NO_REPLACE: rustix::mm::MapFlags = rustix::mm::MapFlags::empty();

#[test]
fn live_image_memory_files_capability_matches_memory_file() {
    assert_eq!(memory_file(c"romacs-capability-test").is_ok(), MEMORY_FILES);
}
