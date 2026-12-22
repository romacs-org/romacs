//! Validate and map the image a process adopts.
use super::loaded::executable;
use super::map::{self, ALIGN, WINDOW};
use super::{
    ADOPTED, ARENA, AsFd, BorrowedFd, Guard, Header, IMAGE_ARENA, ImageFields, Locked, MAGIC, ROUTE,
    Restore, reserve, state,
};
use romacs_allocator::file_heap;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU8, Ordering};

/// How the image this process asked for fared (`Restore`).
static RESTORE: AtomicU8 = AtomicU8::new(Restore::None as u8);
/// What became of the builder's executable range in the adopting process
/// (`Guard`).
static GUARD: AtomicU8 = AtomicU8::new(Guard::None as u8);
/// What refused the image's range (`Restore::Map`): the step (an index in
/// STEPS) and the error; and whether the range was within the reservation.
static MAP_STEP: AtomicU8 = AtomicU8::new(0);
static MAP_ERRNO: AtomicI32 = AtomicI32::new(0);
static MAP_RESERVED: AtomicBool = AtomicBool::new(false);
const STEPS: [&str; 6] = ["", "no arena", "adopted already", "address-space limit", "image", "rest of the range"];

/// Whether the file heap this process asked for started (`start_heap_file`); unset when it asked for none.
static HEAP_FILE: std::sync::OnceLock<Result<(), file_heap::Refused>> = std::sync::OnceLock::new();

/// Allocate from the image in FILE from now on: map it where it was made,
/// over this process's reservation of the window, or where nothing is when
/// the window is not reserved (`place`), when it is a whole image of this
/// format. Once per process; the first arena keeps the blocks allocated
/// before. Refused, `map_failure` says at which step and why.
#[must_use]
pub fn adopt(file: &std::fs::File) -> Restore {
    adopt_from(file.as_fd(), None)
}

/// Adopt the live image FILE holds, as `adopt` does, when it is one of the
/// world KEY (`Restore::Format` otherwise): the memory file a session
/// published (`save::write_live`) and handed to this process. Where a
/// memory file maps private (Linux) it is mapped copy-on-write. Where it
/// cannot (Darwin's shared memory), its header is read once through a
/// read-only shared mapping and checked, the image is copied into private
/// anonymous memory at its address, under the allocator's lock, and the
/// copy's header must equal what was checked: the arena never aliases
/// memory its sender can still write.
#[must_use]
pub fn adopt_live(file: &std::fs::File, key: &[u8; 32]) -> Restore {
    adopt_from(file.as_fd(), Some(key))
}

/// `adopt`, of the live image of world KEY when one is given.
fn adopt_from(fd: BorrowedFd<'_>, key: Option<&[u8; 32]>) -> Restore {
    if state() != ARENA {
        return refuse(1, 0, false);
    }
    // The first image stays this process's: what became of it stays said.
    if IMAGE_ARENA.get().is_some() {
        return refuse(2, 0, false);
    }
    let Some(outcome) = map_image_fd(fd, key) else { return refuse(2, 0, false) };
    // A failure is said only while no image is adopted: one adopted at the
    // same time by another thread keeps what became of it. Under the lock
    // its publication took, so the two cannot interleave.
    let locked = Locked::take();
    if outcome == Restore::Mapped || IMAGE_ARENA.get().is_none() {
        RESTORE.store(outcome as u8, Ordering::Release);
    }
    drop(locked);
    outcome
}

/// The image's range is refused at STEP (an index in STEPS) with ERRNO;
/// RESERVED says whether the range was within the reservation.
fn refuse(step: u8, errno: i32, reserved: bool) -> Restore {
    MAP_ERRNO.store(errno, Ordering::Relaxed);
    MAP_RESERVED.store(reserved, Ordering::Relaxed);
    MAP_STEP.store(step, Ordering::Release);
    Restore::Map
}

/// What refused the image's range, once `adopt` has (`Restore::Map`): the
/// step, the error number of the moment, 0 for none, and whether the range
/// was within this process's reservation of the window.
pub fn map_failure() -> Option<(&'static str, i32, bool)> {
    let step = MAP_STEP.load(Ordering::Acquire);
    (step != 0).then(|| (STEPS[step as usize], MAP_ERRNO.load(Ordering::Relaxed), MAP_RESERVED.load(Ordering::Relaxed)))
}

/// The key of the image FILE names, read from its header before anything of
/// it is adopted: None when it is no image of this format. Where a live
/// image's memory file takes no read (Darwin's shared memory), its header
/// is copied once out of a read-only shared mapping of it (`live_source`).
#[must_use]
pub fn image_key(file: &std::fs::File) -> Option<[u8; 32]> {
    let image = read_header(file.as_fd()).or_else(|| mapped_header(file.as_fd()))?;
    (image.magic == MAGIC).then_some(image.image.key)
}

/// FD's header copied out of a read-only shared mapping, where live images
/// are copied (`LIVE_COPIES`) and FD keeps its size.
fn mapped_header(fd: BorrowedFd<'_>) -> Option<Header> {
    if !super::sys::LIVE_COPIES {
        return None;
    }
    // HOST(rustix::file, pure): the size of a live image's memory file, read before its header
    let stat = rustix::fs::fstat(fd).ok()?;
    live_source(fd, &stat).ok()?.header()
}

fn read_header(fd: BorrowedFd<'_>) -> Option<Header> {
    let mut bytes = [0u8; size_of::<Header>()];
    // HOST(pure): reads an image or arena file, a regular file
    let read = rustix::io::pread(fd, &mut bytes, 0).ok()?;
    (read == bytes.len()).then(|| bytemuck::pod_read_unaligned(&bytes))
}

/// A truncated or extended file is no image. Mapping it could fault.
fn fits(image: &Header, size: i64) -> bool {
    let (base, len) = (image.base, image.image.len);
    image.magic == MAGIC && len != 0 && len.is_multiple_of(map::os_page())
        && usize::try_from(size) == Ok(len) && base.is_multiple_of(ALIGN)
        && base >= WINDOW.0 && base.saturating_add(len) <= WINDOW.1
        && (base..=base + len).contains(&image.top)
}

/// A live image's memory file mapped shared and read-only, to be copied
/// from (`adopt_live`): only where memory files cannot map private, and
/// only of a file whose size no peer can change, as a copy from one that
/// shrank would fault.
fn live_source(fd: BorrowedFd<'_>, stat: &rustix::fs::Stat) -> Result<map::Shared, Restore> {
    if !romacs_record::is_fixed(fd) {
        return Err(Restore::Format);
    }
    let len = usize::try_from(stat.st_size).map_err(|_| Restore::Format)?;
    map::Shared::map(fd, len, false).map_err(|_| Restore::Unreadable)
}

/// Whether HEADER, read from a file of SIZE bytes, is a whole image of
/// this format and, when KEY is given, of that world.
fn admits(header: &Header, size: i64, key: Option<&[u8; 32]>) -> bool {
    fits(header, size) && key.is_none_or(|key| header.image.key == *key)
}

/// FD's image mapped where it was made, as `adopt` and `adopt_live` say;
/// None when another thread adopted one first, whose outcome stays said.
fn map_image_fd(fd: BorrowedFd<'_>, key: Option<&[u8; 32]>) -> Option<Restore> {
    // HOST(rustix::file, pure): the allocator checks the image is whole before it adopts it
    let Ok(stat) = rustix::fs::fstat(fd) else { return Some(Restore::Unreadable) };
    let source = if key.is_some() && super::sys::LIVE_COPIES {
        match live_source(fd, &stat) {
            Ok(source) => Some(source),
            Err(outcome) => return Some(outcome),
        }
    } else {
        None
    };
    let image = match &source {
        Some(source) => source.header(),
        None => read_header(fd),
    };
    let Some(image) = image else { return Some(Restore::Unreadable) };
    if !admits(&image, stat.st_size, key) {
        return Some(Restore::Format);
    }
    let (base, len) = (image.base, image.image.len);
    let reserve = match reserve() {
        Some(reserve) if len < reserve && base + reserve <= WINDOW.1 => reserve,
        _ => return Some(refuse(3, 0, false)),
    };
    // From here to publication under the lock: a thread adopting at the
    // same time finds the image published, never a placement that
    // replaces it. Nothing below allocates.
    let mut locked = Locked::take();
    if IMAGE_ARENA.get().is_some() {
        return None;
    }
    // Over the reservation, unless the range reaches this process's first
    // arena (an image made under another address-space limit could): then
    // only where nothing is, which refuses it (`map::place`). What a
    // failure leaves is given up: only what this module mapped, never what
    // refused it, which the launch's source boot may be using.
    let place = map::place(base, reserve);
    let placed = match source {
        Some(source) => copy_image(&place, source, &image, reserve),
        None => map_image(&place, fd, base, len, reserve),
    };
    if let Err(outcome) = placed {
        return Some(outcome);
    }
    IMAGE_ARENA.publish(base, reserve);
    if let Some(mut heap) = locked.heap(&IMAGE_ARENA) {
        // This process's reservation, not the builder's.
        heap.reserve = reserve;
    }
    ROUTE.fetch_or(ADOPTED, Ordering::Release);
    drop(locked);
    GUARD.store(guard_executable(image.image.executable) as u8, Ordering::Release);
    start_heap_file(reserve);
    Some(Restore::Mapped)
}

/// FD's first LEN bytes mapped copy-on-write at BASE, fresh memory after
/// them to RESERVE, as PLACE says; what a failure leaves is given up.
fn map_image(place: &map::Place, fd: BorrowedFd<'_>, base: usize, len: usize, reserve: usize) -> Result<(), Restore> {
    let mapped = map::map(place, base, len, &map::Of::File { fd, shared: false })
        .map_err(|refused| refuse(4, refused.errno, refused.over_reservation))?;
    match map::map(place, base + len, reserve - len, &map::Of::Memory) {
        Ok(rest) => rest.keep(),
        Err(refused) => {
            mapped.undo();
            return Err(refuse(5, refused.errno, refused.over_reservation));
        }
    }
    // The kernel reads the file ahead while the process starts.
    mapped.will_need();
    mapped.keep();
    Ok(())
}

/// IMAGE, checked as read from SOURCE, copied into fresh private memory at
/// its base, RESERVE bytes, as PLACE says: what its sender writes from now
/// on reaches nothing of this process. The copy's header must equal IMAGE,
/// as the sender may have changed it since it was read.
fn copy_image(place: &map::Place, source: map::Shared, image: &Header, reserve: usize) -> Result<(), Restore> {
    let (base, len) = (image.base, image.image.len);
    let mapped = map::map(place, base, reserve, &map::Of::Memory)
        .map_err(|refused| refuse(4, refused.errno, refused.over_reservation))?;
    // UNSAFE(a raw copy out of memory the sender may still write)
    // SAFETY: BASE's LEN bytes are the fresh private mapping above, which
    // nothing else refers to yet, and the source holds LEN bytes (`fits`
    // read its size).
    unsafe { source.copy_out(base, len) };
    drop(source);
    // UNSAFE(the header is read from memory this module just mapped and wrote)
    // SAFETY: BASE starts the private copy, which holds a header's bytes;
    // the header is plain words, read unaligned.
    let copied = unsafe { (base as *const Header).read_unaligned() };
    if bytemuck::bytes_of(&copied) != bytemuck::bytes_of(image) {
        mapped.undo();
        return Err(Restore::Format);
    }
    mapped.keep();
    Ok(())
}

/// With `ROMACS_HEAP_FILE=1`, start the file heap, LEN bytes as an arena
/// has, for the calling thread: the one that adopted the image, which runs
/// the VM.
fn start_heap_file(len: usize) {
    // HOST(std::env::var_os, pure): whether the file heap is asked for (ROMACS_HEAP_FILE), read once as
    // the image is adopted; not through host.rs, so that a process that asks for none records no
    // host read; no world holds it, and Lisp sees it only through romacs--arena-census
    if std::env::var_os("ROMACS_HEAP_FILE").is_some_and(|asked| asked == "1") {
        let _ = HEAP_FILE.set(file_heap::start(len));
    }
}

/// The file heap's counts, when this process asked for one
/// (`ROMACS_HEAP_FILE`) as it adopted its image; or why it was refused.
#[must_use]
pub fn heap_file() -> Option<Result<file_heap::Stats, file_heap::Refused>> {
    HEAP_FILE.get().map(|started| started.map(|()| file_heap::stats()))
}

/// What became of the builder's executable range (`Guard`).
pub fn executable_guard() -> Guard {
    match GUARD.load(Ordering::Acquire) {
        1 => Guard::Reserved,
        2 => Guard::Taken,
        3 => Guard::Unknown,
        _ => Guard::None,
    }
}

/// Reserve, inaccessible, the range the executable of the process that made
/// the image lay in at OLD (the same binary: the image's key binds it),
/// when nothing of this process lies there.
fn guard_executable(old: usize) -> Guard {
    let Some((_, span)) = executable() else { return Guard::Unknown };
    let (at, len) = (old + span.start, span.end - span.start);
    match map::map(&map::place(at, len), at, len, &map::Of::Nothing) {
        Ok(guard) => {
            guard.keep();
            Guard::Reserved
        }
        Err(_) => Guard::Taken,
    }
}

/// How the image this process adopted fared.
pub fn restore_outcome() -> Restore {
    match RESTORE.load(Ordering::Acquire) {
        1 => Restore::Mapped,
        2 => Restore::Unreadable,
        3 => Restore::Format,
        4 => Restore::Map,
        _ => Restore::None,
    }
}

/// The fields of the image this process mapped.
#[must_use]
pub fn mapped_image() -> Option<ImageFields> {
    if restore_outcome() != Restore::Mapped {
        return None;
    }
    Locked::take().heap(&IMAGE_ARENA).map(|heap| heap.image)
}

/// Copy the adopted image into this process's own memory, but for the free
/// runs it gave back, returning how many of its bytes are; for a thread
/// beside the VM's, which goes on meanwhile. The kernel drops a file's
/// pages first when memory is short, and reading one again waits behind
/// the disk's other work: seconds on a busy machine, in the middle of a key
/// or a collection.
#[must_use]
pub fn own_image() -> usize {
    const STEP: usize = 4 << 20;
    let (Some((base, _)), Some(image)) = (IMAGE_ARENA.get(), mapped_image()) else { return 0 };
    let owned = (0..image.len).step_by(STEP).take_while(|at| map::own_pages(base + at, STEP.min(image.len - at))).count();
    (owned * STEP).min(image.len).saturating_sub(super::reclaim::discard_released())
}

#[test]
fn an_image_must_fill_its_file_and_fit_its_address_window() {
    use bytemuck::Zeroable;
    let mut header = Header::zeroed();
    header.magic = MAGIC;
    header.base = WINDOW.0;
    header.image.len = map::os_page();
    header.top = header.base + header.image.len;
    let size = i64::try_from(header.image.len).unwrap();
    assert!(fits(&header, size));
    for wrong in [-1, 0, size - 1, size + 1, i64::MAX] {
        assert!(!fits(&header, wrong));
    }
    header.top += 1;
    assert!(!fits(&header, size));
    header.base = usize::MAX - ALIGN + 1;
    header.top = header.base;
    assert!(!fits(&header, size));
}

#[cfg(test)]
mod live {
    use super::super::write;
    use super::{Header, MAGIC, WINDOW, admits, live_source, map};
    use std::os::fd::AsFd;

    /// An image of LEN bytes whose first DATA bytes hold a header for KEY
    /// and a pattern; the rest zero, as an arena's untouched pages are.
    fn image(len: usize, data: usize, key: [u8; 32]) -> Vec<u8> {
        let mut header: Header = bytemuck::Zeroable::zeroed();
        header.magic = MAGIC;
        header.base = WINDOW.0;
        header.top = WINDOW.0 + data;
        header.image.len = len;
        header.image.key = key;
        let mut bytes: Vec<u8> = (0..len).map(|i| if i < data { u8::try_from(i % 251).unwrap() | 1 } else { 0 }).collect();
        bytes[..size_of::<Header>()].copy_from_slice(bytemuck::bytes_of(&header));
        bytes
    }

    #[test]
    fn a_live_image_round_trips_through_fresh_shared_memory_by_copies() {
        let page = map::os_page();
        let (len, data, key) = (4 * page, 2 * page + 64, [9; 32]);
        let source = image(len, data, key);
        let shm = romacs_record::fixed_file(len as u64).unwrap();
        // UNSAFE(the writers take raw arena addresses)
        // SAFETY: SOURCE's bytes are this test's, and nothing writes them.
        unsafe { write::copy_mapped(source.as_ptr() as usize, write::touched(source.as_ptr() as usize, source.as_ptr() as usize + data, len), shm.as_fd(), len) }.unwrap();
        let stat = rustix::fs::fstat(&shm).unwrap();
        assert_eq!(usize::try_from(stat.st_size).unwrap(), len, "sized exactly once");
        let shared = live_source(shm.as_fd(), &stat).ok().unwrap();
        let header = shared.header().unwrap();
        assert!(admits(&header, stat.st_size, Some(&key)));
        assert!(admits(&header, stat.st_size, None));
        assert!(!admits(&header, stat.st_size, Some(&[8; 32])), "another world's image is refused");
        assert!(!admits(&header, stat.st_size - 1, Some(&key)), "a size other than the image's is refused");
        let mut copy = vec![0xAA_u8; len];
        // UNSAFE(the copy takes a raw address)
        // SAFETY: COPY is this test's, LEN bytes.
        unsafe { shared.copy_out(copy.as_mut_ptr() as usize, len) };
        assert!(copy == source, "the private copy holds the image, its untouched tail zero");
    }

    #[test]
    fn a_live_image_without_its_magic_is_refused() {
        let page = map::os_page();
        let mut source = image(page, 128, [1; 32]);
        source[0] ^= 1;
        let header: Header = bytemuck::pod_read_unaligned(&source[..size_of::<Header>()]);
        assert!(!admits(&header, i64::try_from(page).unwrap(), Some(&[1; 32])));
    }

    #[test]
    fn a_private_arena_writes_a_regular_file_with_a_hole_above_its_data() {
        let page = map::os_page();
        let (len, data) = (3 * page, page + 10);
        let source = image(len, data, [2; 32]);
        let dir = std::env::temp_dir().join(format!("romacs-arena-write-raw-{}", std::process::id()));
        let file = std::fs::File::options().read(true).write(true).create_new(true).open(&dir).unwrap();
        std::fs::remove_file(&dir).unwrap();
        let base = source.as_ptr() as usize;
        // UNSAFE(the writers take raw arena addresses)
        // SAFETY: SOURCE's bytes are this test's, and nothing writes them.
        unsafe { write::write_raw(base, write::touched(base, base + data, len), file.as_fd(), len) }.unwrap();
        let mut back = vec![0_u8; len];
        rustix::io::pread(&file, &mut back, 0).unwrap();
        assert_eq!(file.metadata().unwrap().len(), len as u64);
        assert!(back == source);
    }

    #[test]
    fn only_touched_pages_are_copied() {
        let page = map::os_page();
        assert_eq!(write::touched(WINDOW.0, WINDOW.0, 4 * page), 0);
        assert_eq!(write::touched(WINDOW.0, WINDOW.0 + 1, 4 * page), page);
        assert_eq!(write::touched(WINDOW.0, WINDOW.0 + 2 * page, 4 * page), 2 * page);
        assert_eq!(write::touched(WINDOW.0, WINDOW.0 + 9 * page, 4 * page), 4 * page, "never past the image");
    }

    #[test]
    fn a_resizable_file_is_no_live_source_where_copies_are_made() {
        // Linux's stand-in admits a regular file; a socket is no image file.
        let (socket, _) = std::os::unix::net::UnixStream::pair().unwrap();
        let stat = rustix::fs::fstat(&socket).unwrap();
        assert!(live_source(socket.as_fd(), &stat).is_err());
    }
}
