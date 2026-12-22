//! Platform operations for world arenas. Darwin uses an unlinked sparse
//! file for builders and the buffered copy and explicit zeroing paths.
use std::os::fd::{BorrowedFd, OwnedFd};

/// World mappings require a supported 64-bit address layout.
#[must_use]
pub const fn images_possible() -> bool {
    cfg!(any(target_os = "linux", all(target_os = "macos", target_arch = "aarch64")))
}

/// Whether `memory_file` works here (`save::saves_possible`).
pub(super) const MEMORY_FILES: bool = cfg!(target_os = "linux");

/// Whether live images can be made here (`save::saves_possible`): where
/// world images can, the save arena being memory on both.
pub(super) const LIVE_SAVES: bool = images_possible();

/// Whether a live image is restored by copying it out of a shared mapping
/// (`restore::adopt_live`): where a memory file cannot be mapped private,
/// as Darwin's POSIX shared memory cannot (`EINVAL`).
pub(super) const LIVE_COPIES: bool = cfg!(target_os = "macos");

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

/// A live image's memory file of LEN bytes, written once, then sealed
/// (`seal`): only this user may open it again, and only to read.
#[cfg(target_os = "linux")]
pub(super) fn live_file(len: u64) -> std::io::Result<OwnedFd> {
    // HOST(rustix::file, pure): in-process memory: an unlinked file no other process sees until it is handed one
    let fd = rustix::fs::memfd_create(c"romacs-live-image", rustix::fs::MemfdFlags::CLOEXEC | rustix::fs::MemfdFlags::ALLOW_SEALING)?;
    // HOST(rustix::file, pure): in-process memory: that file's own mode
    rustix::fs::fchmod(&fd, rustix::fs::Mode::RUSR)?;
    // HOST(rustix::file, pure): in-process memory: that file's own length
    rustix::fs::ftruncate(&fd, len)?;
    Ok(fd)
}

/// Its size is fixed (`romacs_record::fixed_file`); its bytes are not, so a
/// worker copies them (`LIVE_COPIES`).
#[cfg(target_os = "macos")]
pub(super) fn live_file(len: u64) -> std::io::Result<OwnedFd> { romacs_record::fixed_file(len) }

/// Seal the live image FD holds: nobody can write, resize or unseal it.
#[cfg(target_os = "linux")]
pub(super) fn seal(fd: BorrowedFd<'_>) -> std::io::Result<()> {
    Ok(rustix::fs::fcntl_add_seals(fd, LIVE_SEALS)?)
}

/// What `seal` adds.
#[cfg(target_os = "linux")]
pub(super) const LIVE_SEALS: rustix::fs::SealFlags = rustix::fs::SealFlags::WRITE.union(rustix::fs::SealFlags::SHRINK)
    .union(rustix::fs::SealFlags::GROW).union(rustix::fs::SealFlags::SEAL);

/// No seal keeps shared memory from being written: only its size is fixed,
/// which is checked.
#[cfg(target_os = "macos")]
pub(super) fn seal(fd: BorrowedFd<'_>) -> std::io::Result<()> {
    if romacs_record::is_fixed(fd) { Ok(()) } else { Err(std::io::ErrorKind::Unsupported.into()) }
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
