//! The save arena: where a copy of the live VM is made (`world::save`), to
//! be written as a session image. It is reserved as a builder's arena is,
//! in BUILD. On Linux it is a shared mapping of a memory file, so its image
//! is copied from the file by the kernel (`write_save`, `write_live`). On
//! Darwin, whose shared memory maps neither private nor sparse, it is
//! private anonymous memory, and its image is copied out of it only into a
//! fresh shared memory object (`write_live`): `write_save` refuses it, as
//! a file could be a disk's and the copy holds private data. It is mapped
//! once and kept for the session; each pass holds it empty, and
//! gives it back by dropping the pages it touched (from the file, or by
//! `MADV_FREE`, which may keep their bytes), on a thread of its own.
//!
//! Only a thread that asks allocates there (`Routing`): the VM's thread
//! while a copy steps, the writer's while it settles the copy. Every other
//! thread, and those two the rest of the time, allocate as before. A
//! thread that panics allocates as before too: what its panic reports
//! outlives the arena. A block of the arena is freed into it whichever
//! thread frees it while a pass holds it, and nothing outside the copy
//! refers into it, so emptying it frees the copy whole.
use super::{
    ARENA, AsFd, AtomicBool, BUILD, HEADER_BYTES, ImageFields, Layout, Lock, LockedOn, MAGIC,
    Ordering, OwnedFd, Published, ROUTE, SAVING, Slot, allocate_with, map, reserve, state,
};

/// The save arena's lock: its own, so a copy's steps, which allocate there
/// alone, never wait on a thread that took the allocator's and was
/// preempted (`LockedOn`).
static SAVE_LOCK: AtomicBool = AtomicBool::new(false);
/// The save arena, while one is open.
pub(super) static SAVE_ARENA: Slot = Slot::new();

/// The save arena's lock, as a type (`Lock`).
pub(super) struct Saving;

impl Lock for Saving {
    #[inline]
    fn lock() -> &'static AtomicBool {
        &SAVE_LOCK
    }
}
/// What backs the save arena (`map_save`).
enum SaveBacking {
    /// A memory file it maps shared, whose pages are punched out and
    /// whose image the kernel copies.
    File(OwnedFd),
    /// Private anonymous memory: pages freed by `MADV_FREE` keep their
    /// bytes until the system takes them, and the image is copied out.
    Private,
}

/// What backs the save arena, once it is mapped.
static SAVE_BACKING: std::sync::Mutex<Option<SaveBacking>> = std::sync::Mutex::new(None);

/// The backing, whatever a panic left it as: it is set once, whole.
fn backing() -> std::sync::MutexGuard<'static, Option<SaveBacking>> {
    SAVE_BACKING.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Who holds the save arena: one pass of the whole process at a time, of
/// any VM in it, from its open until the thread emptying it is done.
#[derive(Clone, Copy)]
enum Hold {
    /// No pass holds it; EMPTIED when the last pass's pages were all
    /// dropped (`drop_pages`), so the next may take them as zero.
    Free { emptied: bool },
    /// A pass holds it, or its pages are being dropped.
    Held,
}

static HOLD: std::sync::Mutex<Hold> = std::sync::Mutex::new(Hold::Free { emptied: false });

/// The hold, whatever a panic left it as: each write of it is whole.
fn hold() -> std::sync::MutexGuard<'static, Hold> {
    HOLD.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

thread_local! {
    /// Whether this thread asked for the save arena (`Routing`).
    static ROUTED: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// The save arena, when it holds AT: what a free or a resize of a block no
/// other arena holds asks while one is open (`ROUTE`'s `SAVING`).
#[inline]
pub(super) fn holding(at: usize) -> Option<Published> {
    SAVE_ARENA.published().filter(|saved| saved.holds(at))
}

/// Whether this thread's new blocks come from the save arena, which is open
/// (`ROUTE`'s `SAVING`, which alone a process off a pass reads): it asked,
/// it is not panicking, and it is not taking a lock of the live VM, whose
/// native state the lock may allocate then and keeps after the arena is
/// emptied (`romacs_snapshot::native_locking`).
#[inline]
pub(super) fn routed() -> bool {
    ROUTED.get() && !std::thread::panicking() && !romacs_snapshot::native_locking()
}

/// A block for LAYOUT from the save arena, zeroed when ZEROED: null when
/// it is spent.
pub(super) fn allocate_saved(layout: Layout, zeroed: bool) -> *mut u8 {
    let Some(arena) = SAVE_ARENA.published() else { return std::ptr::null_mut() };
    let (at, zero) = allocate_with(&mut LockedOn::<Saving>::take(), arena, layout);
    // Memory at or above the old zero mark was never handed out.
    if zeroed && at != 0 && at < zero {
        // UNSAFE(a new block is raw memory until it is returned; no type owns it)
        // SAFETY: AT is the block just taken for LAYOUT, LAYOUT.size() bytes
        // this call alone holds.
        unsafe { std::ptr::write_bytes(at as *mut u8, 0, layout.size().min(zero - at)) };
    }
    at as *mut u8
}

/// While this lives, this thread's new blocks come from the save arena.
pub(crate) struct Routing(());

impl Routing {
    /// Route this thread's blocks to the save arena, or None when no pass
    /// holds it (`ROUTE`'s `SAVING`).
    #[must_use]
    pub(crate) fn begin() -> Option<Self> {
        (ROUTE.load(Ordering::Acquire) & SAVING != 0).then(|| {
            ROUTED.set(true);
            Routing(())
        })
    }
}

impl Drop for Routing {
    fn drop(&mut self) {
        ROUTED.set(false);
    }
}

/// Whether live images are scheduled here: where memory backs the save
/// arena, never disk, as a session's copy holds private data. A memory
/// file on Linux; private anonymous memory on Apple Silicon Darwin
/// (`SaveBacking::Private`), published as shared memory (`write_live`).
pub(crate) const fn saves_possible() -> bool {
    super::sys::LIVE_SAVES
}

/// Why `open_save` refuses a pass that may be tried again later.
const HELD: &str = "another pass holds the save arena, or its pages are still being dropped";

/// Open the save arena for a pass: mapped once, at the first, a memory file
/// shared at a random address in BUILD, as large as an arena reserves, and
/// kept mapped for the session; empty at every pass. Why not, when another
/// pass holds it or its pages are still being dropped (a wait the caller
/// never makes: it tries again later), the heap is no arena, or no range
/// could be had.
pub(crate) fn open_save() -> Result<(), String> {
    let emptied = {
        let mut hold = hold();
        let Hold::Free { emptied } = *hold else {
            return Err(HELD.into());
        };
        *hold = Hold::Held;
        emptied
    };
    let opened = hold_open(emptied);
    if opened.is_err() {
        *hold() = Hold::Free { emptied };
    }
    opened
}

/// The rest of `open_save`, the hold taken: EMPTIED as it says.
fn hold_open(emptied: bool) -> Result<(), String> {
    if state() != ARENA {
        return Err("the heap is no arena".into());
    }
    if SAVE_ARENA.get().is_none() {
        map_save()?;
    }
    let mut locked = LockedOn::<Saving>::take();
    let Some(mut heap) = locked.heap(&SAVE_ARENA) else { return Err("no save arena".into()) };
    let (base, reserve, zero) = (heap.base, heap.reserve, heap.zero);
    *heap.header = bytemuck::Zeroable::zeroed();
    heap.magic = MAGIC;
    heap.base = base;
    heap.reserve = reserve;
    heap.top = base + HEADER_BYTES;
    // What the last pass touched reads as zero only once dropped.
    heap.zero = if emptied { heap.top } else { zero.max(heap.top) };
    heap.dirty = heap.zero;
    ROUTE.fetch_or(SAVING, Ordering::Release);
    Ok(())
}

/// Map the save arena, once a session, at a random address in BUILD,
/// published with its header's range: a memory file shared where one can
/// be had, private anonymous memory elsewhere.
fn map_save() -> Result<(), String> {
    let reserve = reserve().ok_or("no room under the address-space limit")?;
    let storage = if super::sys::MEMORY_FILES {
        let fd = super::sys::memory_file(c"romacs-save-arena").map_err(|e| format!("save arena: {e}"))?;
        // HOST(rustix::file, pure): in-process memory: sizing the save arena's memory file
        rustix::fs::ftruncate(&fd, reserve as u64).map_err(|e| format!("save arena: {e}"))?;
        SaveBacking::File(fd)
    } else {
        SaveBacking::Private
    };
    let of = match &storage {
        SaveBacking::File(fd) => map::Of::File { fd: fd.as_fd(), shared: true },
        SaveBacking::Private => map::Of::Memory,
    };
    let mut locked = LockedOn::<Saving>::take();
    for _ in 0..8 {
        let mut random = [0u8; size_of::<usize>()];
        if !super::sys::random(&mut random) {
            break;
        }
        let base = map::base_in(BUILD.0, BUILD.1, reserve, usize::from_ne_bytes(random));
        if let Ok(mapping) = map::map(&map::place(base, reserve), base, reserve, &of) {
            mapping.keep();
            SAVE_ARENA.publish(base, reserve);
            let Some(mut heap) = locked.heap(&SAVE_ARENA) else { break };
            heap.base = base;
            heap.reserve = reserve;
            drop(locked);
            *backing() = Some(storage);
            return Ok(());
        }
    }
    Err("save arena: no range in the window".into())
}

/// End a pass's hold on the save arena, called once by the pass that
/// opened it: no thread routes to it from now on, and a thread of its own,
/// at idle priority, drops every page the pass touched, up to its zero
/// mark, from its memory file, a piece at a time (a page released above
/// the top kept its bytes there), and then frees the hold. The arena stays
/// mapped: mapping and unmapping it every pass held the address-space lock
/// the render thread's faults wait on. What it held is given up: nothing
/// outside the copy it held refers into it.
pub(crate) fn close_save() {
    let mut hold = hold();
    let mut locked = LockedOn::<Saving>::take();
    let used = locked.heap(&SAVE_ARENA).map(|heap| (heap.base, heap.zero));
    ROUTE.fetch_and(!SAVING, Ordering::Release);
    drop(locked);
    let Some((base, used)) = used else {
        *hold = Hold::Free { emptied: false };
        return;
    };
    // HOST(pure): starts a thread of this process, no outside resource (rule 5)
    let reset = std::thread::Builder::new().name("romacs-save-arena".into()).spawn(move || {
        // As the writer's: the session's threads first.
        crate::host::lower_thread_priority(crate::host::Priority::Idle);
        let emptied = drop_pages(base, HEADER_BYTES, used - base);
        *self::hold() = Hold::Free { emptied };
    });
    if reset.is_err() {
        *hold = Hold::Free { emptied: false };
    }
}

/// How much of the memory file is dropped at once (`drop_pages`).
const PIECE: usize = 32 << 20;

/// Drop the save arena's pages from offset FROM to TO of the arena at
/// BASE, a piece at a time: punched out of its memory file, where each
/// reads as zero again, or freed (`MADV_FREE`) from private memory, where
/// each may keep its bytes. Whether every piece now reads as zero: never
/// for private memory, whose next pass zeroes what it asks zeroed.
fn drop_pages(base: usize, from: usize, to: usize) -> bool {
    let backing = backing();
    match backing.as_ref() {
        Some(SaveBacking::File(fd)) => (from..to).step_by(PIECE).all(|at| super::sys::punch(fd.as_fd(), at as u64, PIECE.min(to - at) as u64).is_ok()),
        Some(SaveBacking::Private) => {
            for at in (from..to).step_by(PIECE) {
                super::sys::free_pages(base + at, PIECE.min(to - at));
            }
            false
        }
        None => false,
    }
}

/// An image of the save arena, settled and ready to copy (`settle`): its
/// arena's BASE, its LEN, and the DATA bytes from BASE that may be nonzero.
#[derive(Clone, Copy)]
struct Settled {
    base: usize,
    len: usize,
    data: usize,
}

/// Settle the save arena as an image with FIELDS (its length set here):
/// free blocks zeroed or punched, padding zeroed, the header's image set.
/// Under the save arena's lock, released before any copy.
fn settle(backing: &SaveBacking, mut fields: ImageFields) -> std::io::Result<Settled> {
    let closed = || std::io::Error::other("no save arena is open");
    let mut locked = LockedOn::<Saving>::take();
    let Some(mut heap) = locked.heap(&SAVE_ARENA) else {
        drop(locked);
        return Err(closed());
    };
    let fd = match backing {
        SaveBacking::File(fd) => Some(fd.as_fd()),
        SaveBacking::Private => None,
    };
    super::write::scrub(&mut heap, fd);
    let Some(len) = super::write::padded_len(&mut heap) else {
        drop(locked);
        return Err(std::io::Error::other("arena image reaches its reservation limit"));
    };
    fields.len = len;
    heap.image = fields;
    let settled = Settled { base: heap.base, len, data: super::write::touched(heap.base, heap.zero, len) };
    drop(locked);
    Ok(settled)
}

/// Write the save arena to FILE, a regular file opened for writing, as an
/// image with FIELDS (its length is set here), as `write_image` writes a
/// builder's: free blocks zeroed, holes where no page was touched. Nothing
/// allocates in the arena meanwhile, its copy being done, so the file is
/// copied without the allocator's lock, by the kernel from the memory file.
///
/// # Errors
/// No save arena is open, it is private memory (which leaves only by
/// `write_live`), the image does not fit its reservation, or FILE cannot be
/// written or sized.
///
/// # Safety
/// FIELDS.root must be the address of a live allocation of the arena the
/// image's reader takes ownership of.
#[cfg(any(test, all(feature = "test-hooks", target_os = "linux")))]
// UNSAFE(only the caller knows what FIELDS.root holds, which the reader takes)
pub unsafe fn write_save(file: &std::fs::File, fields: ImageFields) -> std::io::Result<usize> {
    let backing = backing();
    let Some(backing) = backing.as_ref() else { return Err(std::io::Error::other("no save arena is open")) };
    let SaveBacking::File(fd) = backing else {
        return Err(std::io::Error::other("a private save arena is published only as memory"));
    };
    let image = settle(backing, fields)?;
    super::write::copy_extents(fd.as_fd(), file.as_fd(), image.len)?;
    Ok(image.len)
}

/// Publish the save arena as an image with FIELDS (its length is set here)
/// in a fresh, unlinked memory file of exactly its length, for the session
/// to hand to a worker (`restore::adopt_live`): on Linux a memfd the kernel
/// copies into, then sealed, so no holder can write the pages the others
/// map; on Darwin a POSIX shared memory object copied into through a shared
/// mapping, which a worker copies. Nothing touches a disk. The caller owns
/// the file; the arena keeps no reference to it.
///
/// # Errors
/// No save arena is open, the image does not fit its reservation, or the
/// memory file cannot be made or written.
///
/// # Safety
/// FIELDS.root must be the address of a live allocation of the arena the
/// image's reader takes ownership of.
// UNSAFE(only the caller knows what FIELDS.root holds, which the reader takes)
pub unsafe fn write_live(fields: ImageFields) -> std::io::Result<std::fs::File> {
    let backing = backing();
    let Some(backing) = backing.as_ref() else { return Err(std::io::Error::other("no save arena is open")) };
    let image = settle(backing, fields)?;
    let out = super::sys::live_file(image.len as u64)?;
    match backing {
        SaveBacking::File(fd) => super::write::copy_extents(fd.as_fd(), out.as_fd(), image.len)?,
        // UNSAFE(raw arena bytes, some never initialized, leave by a raw copy)
        // SAFETY: the pass's copy is done, so nothing writes the arena's
        // DATA bytes, which stay mapped while it is held. Only this
        // writer holds the fresh file of image.len bytes.
        SaveBacking::Private => unsafe { map::Shared::write_from(image.base, image.data, out.as_fd(), image.len) }?,
    }
    super::sys::seal(out.as_fd())?;
    Ok(std::fs::File::from(out))
}

/// PASS's end, tried again while another test's pass holds the save arena,
/// which a process has one of, as a saver tries again later.
#[cfg(test)]
pub(crate) fn pass_when_free<T>(mut pass: impl FnMut() -> Result<T, String>) -> Result<T, String> {
    let deadline = std::time::Instant::now() + std::time::Duration::from_mins(1);
    loop {
        match pass() {
            Err(why) if why == HELD && std::time::Instant::now() < deadline => std::thread::sleep(std::time::Duration::from_millis(1)),
            ended => return ended,
        }
    }
}

#[test]
fn a_live_image_is_published_in_a_fresh_memory_file_of_its_length() {
    let named = tempfile::tempfile().unwrap();
    pass_when_free(open_save).unwrap();
    let mut fields: ImageFields = bytemuck::Zeroable::zeroed();
    fields.key = [5; 32];
    // UNSAFE(write_live's root is a promise to a reader)
    // SAFETY: no reader adopts this image: its root is never taken.
    let published = unsafe { write_live(fields) };
    // UNSAFE(write_save's root is a promise to a reader)
    // SAFETY: as above: no reader adopts this image.
    let saved = unsafe { write_save(&named, fields) };
    let held = SAVE_ARENA.published().map(|arena| (arena.base, arena.reserve));
    close_save();
    let file = published.unwrap();
    // HOST(rustix::file, pure): inspect the published image size and link count
    let stat = rustix::fs::fstat(&file).unwrap();
    let len = usize::try_from(stat.st_size).unwrap();
    assert!(len > 0 && len.is_multiple_of(map::os_page()) && held.is_some_and(|(_, reserve)| len < reserve));
    assert_eq!(super::restore::image_key(&file), Some([5; 32]));
    // No name anywhere: a memfd has no directory entry.
    assert!(stat.st_nlink <= 1);
    // A file the caller opened takes a memory file's image, never a private arena's.
    // HOST(rustix::file, pure): inspect what the caller's file was given
    let named_len = rustix::fs::fstat(&named).unwrap().st_size;
    if cfg!(target_os = "macos") {
        assert!(saved.is_err() && named_len == 0, "{saved:?}, {named_len} bytes");
    } else {
        assert_eq!((saved.unwrap(), named_len), (len, stat.st_size));
        assert_eq!(super::restore::image_key(&named), Some([5; 32]));
    }
    #[cfg(target_os = "linux")]
    {
        assert_eq!(stat.st_mode & 0o777, 0o400, "opened again (/proc), it is read only, and its user's");
        assert!(rustix::fs::fcntl_get_seals(&file).unwrap().contains(super::sys::LIVE_SEALS));
        // HOST(rustix::file, pure): the image's own memory file refuses a new size
        assert!(rustix::fs::ftruncate(&file, 0).is_err());
        // HOST(pure): the image's own memory file refuses a write
        assert!(rustix::io::pwrite(&file, b"x", 0).is_err());
    }
}
