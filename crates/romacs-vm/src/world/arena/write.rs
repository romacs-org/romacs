//! Writing an arena as an image: its used prefix copied by the kernel
//! from the memory file behind it, with its free blocks zeroed first
//! (`write_image`, a builder's; `save::write_save`, a session's).
use super::{
    AsFd, BACKING, BINS, BorrowedFd, CLASSES, FIRST_ARENA, Heap, IMAGE_ARENA, ImageFields, Locked,
    PAGE, RUN_HEAD, Run, active, class_size, map,
};
use std::os::fd::AsRawFd;

/// Write the arena to FILE as an image with FIELDS (its length is set
/// here), with holes where the arena never touched a page. The caller
/// allocates nothing meanwhile on any thread: the allocator is locked
/// throughout. Only a builder writes images: its arena is a shared mapping
/// of a backing file.
///
/// The image is the backing file's bytes, copied by the kernel. Nothing
/// here loads heap memory as Rust values: the heap holds padding and
/// unused capacity no Rust value initialized, and reading those bytes,
/// even to test them for zero, would be undefined behaviour. The file's
/// extents (`SEEK_DATA`) say which pages hold data, and `copy_file_range`,
/// or pread into a buffer this function owns, moves it. The allocator's
/// own loads here are of words it stored: the free-list links and run
/// heads `scrub` follows.
///
/// # Errors
/// The heap must be a builder's arena with room for the padded image.
/// Copying or sizing the output file can also fail.
///
/// # Safety
/// FIELDS.root must be the address of a live allocation the image's reader
/// takes ownership of.
// UNSAFE(only the caller knows what FIELDS.root holds, which the reader takes)
pub unsafe fn write_image(file: &std::fs::File, mut fields: ImageFields) -> std::io::Result<usize> {
    if !active() {
        return Err(std::io::Error::other("the arena is not this process's heap"));
    }
    let Some(backing) = BACKING.get().filter(|_| IMAGE_ARENA.get().is_none()) else {
        return Err(std::io::Error::other("only a builder's file-backed arena can be written as an image"));
    };
    let mut locked = Locked::take();
    let Some(mut heap) = locked.heap(&FIRST_ARENA) else {
        drop(locked);
        return Err(std::io::Error::other("the arena is not this process's heap"));
    };
    scrub(&mut heap, Some(backing.as_fd()));
    let Some(len) = padded_len(&mut heap) else {
        drop(locked);
        return Err(std::io::Error::other("arena image reaches its reservation limit"));
    };
    fields.len = len;
    let saved = heap.image;
    heap.image = fields;
    let result = copy_extents(backing.as_fd(), file.as_fd(), fields.len);
    heap.image = saved;
    drop(locked);
    result.map(|()| fields.len)
}

/// Round the image length up to the host OS page size, verify it fits strictly
/// inside the reservation (matching `map_image_fd`'s `len < reserve`), and zero
/// any padding between `heap.top` and `heap.base + len` so freed top bytes are
/// never copied into the image. Allocates nothing (called under the arena lock).
pub(super) fn padded_len(heap: &mut Heap<'_>) -> Option<usize> {
    let used = heap.top - heap.base;
    let len = used.next_multiple_of(map::os_page());
    if len >= heap.reserve {
        return None;
    }
    if len > used {
        heap.zero(heap.top, len - used);
    }
    Some(len)
}

/// Zero free blocks (but for their links) and uncarved slab tails, and punch
/// free runs' tails in BACKING, or zero them where there is none (a private
/// save arena) or it punches nothing, so freed bytes are never copied into
/// an image.
pub(super) fn scrub(heap: &mut Heap<'_>, backing: Option<BorrowedFd<'_>>) {
    for class in 0..CLASSES {
        let size = class_size(class);
        let mut at = heap.free[class];
        while at != 0 {
            heap.zero(at + 8, size - 8);
            at = heap.word(at);
        }
        if heap.cursor[class] < heap.end[class] {
            heap.zero(heap.cursor[class], heap.end[class] - heap.cursor[class]);
        }
    }
    for b in 0..BINS {
        let mut at = heap.runs[b];
        while at != 0 {
            let run = heap.run(at);
            heap.zero(at + RUN_HEAD, PAGE - RUN_HEAD);
            if run.pages > 1 {
                let tail_at = at + PAGE;
                let tail_len = (run.pages - 1) * PAGE;
                let released = if let Some((rel_at, rel_len)) = map::whole_os_pages(tail_at, tail_len) {
                    if rel_at > tail_at {
                        heap.zero(tail_at, rel_at - tail_at);
                    }
                    let offset = (rel_at - heap.base) as u64;
                    let punched = backing.is_some_and(|fd| super::sys::punch(fd, offset, rel_len as u64).is_ok());
                    if !punched {
                        heap.zero(rel_at, rel_len);
                    }
                    let tail_end = tail_at + tail_len;
                    if rel_at + rel_len < tail_end {
                        heap.zero(rel_at + rel_len, tail_end - (rel_at + rel_len));
                    }
                    punched
                } else {
                    heap.zero(tail_at, tail_len);
                    false
                };
                heap.set_run(at, Run { released, ..run });
            }
            at = run.next;
        }
    }
}

/// How many bytes from an arena's BASE a copy of its LEN byte image must
/// move: those below its zero mark ZERO, in whole OS pages. What lies
/// above was never touched, so reads as zero, as a fresh file does.
pub(super) fn touched(base: usize, zero: usize, len: usize) -> usize {
    zero.saturating_sub(base).next_multiple_of(map::os_page()).min(len)
}

/// Copy the image of a private arena at BASE into TO, a fresh memory file
/// of LEN bytes, through a shared mapping: Darwin's shared memory takes no
/// write(2). Only the DATA bytes from BASE are moved (`touched`).
///
/// # Safety
/// BASE..BASE+DATA is mapped readable and nothing writes it meanwhile.
// UNSAFE(only the caller knows the arena's range is mapped and its copy done)
pub(super) unsafe fn copy_mapped(base: usize, data: usize, to: BorrowedFd<'_>, len: usize) -> std::io::Result<()> {
    if data == 0 {
        return Ok(());
    }
    let mut window = map::Shared::map(to, len, true)?;
    // UNSAFE(raw arena bytes, some never initialized)
    // SAFETY: by the contract BASE's DATA bytes are readable and stable;
    // the window is writable and DATA <= LEN.
    unsafe { window.copy_in(base, data.min(len)) };
    Ok(())
}

/// Write the image of a private arena at BASE to TO, a regular file opened
/// for writing, LEN bytes long after: DATA bytes from BASE by pwrite(2)
/// straight from the arena (no slice of it is made: it holds bytes no Rust
/// value initialized), holes above.
///
/// # Safety
/// BASE..BASE+DATA is mapped readable and nothing writes it meanwhile.
// UNSAFE(only the caller knows the arena's range is mapped and its copy done)
pub(super) unsafe fn write_raw(base: usize, data: usize, to: BorrowedFd<'_>, len: usize) -> std::io::Result<()> {
    let mut done = 0;
    while done < data {
        let at = libc::off_t::try_from(done).map_err(|_| std::io::Error::from(std::io::ErrorKind::InvalidInput))?;
        // HOST(libc::pwrite, thread, escape): writes an explicit session image file the caller opened
        // UNSAFE(a slice of arena bytes would read padding no value initialized; the kernel reads them)
        // SAFETY: BASE+DONE..BASE+DATA is readable by the contract.
        let n = unsafe { libc::pwrite(to.as_raw_fd(), (base + done) as *const libc::c_void, data - done, at) };
        match n {
            0 => return Err(std::io::ErrorKind::WriteZero.into()),
            n if n < 0 => {
                let error = std::io::Error::last_os_error();
                if error.kind() != std::io::ErrorKind::Interrupted {
                    return Err(error);
                }
            }
            n => done += n.unsigned_abs(),
        }
    }
    // HOST(rustix::file, thread, escape): sizes the explicit session image file, its tail a hole
    Ok(rustix::fs::ftruncate(to, len as u64)?)
}

/// Copy the data extents of FROM's first LEN bytes to the same offsets
/// of TO, and make TO LEN bytes long: its holes stay holes.
pub(super) fn copy_extents(from: BorrowedFd<'_>, to: BorrowedFd<'_>, len: usize) -> std::io::Result<()> {
    let len = len as u64;
    let mut at = 0u64;
    while at < len {
        let data = match rustix::fs::seek(from, rustix::fs::SeekFrom::Data(at)) {
            Ok(data) => data,
            Err(rustix::io::Errno::NXIO) => break,
            Err(error) => return Err(error.into()),
        };
        if data >= len {
            break;
        }
        let end = rustix::fs::seek(from, rustix::fs::SeekFrom::Hole(data))?.min(len);
        copy_range(from, to, data, end)?;
        at = end;
    }
    // HOST(rustix::file, thread, escape): copies the builder arena's backing file into the image file the builder
    // opened through host
    Ok(rustix::fs::ftruncate(to, len)?)
}

/// Bytes START..END of FROM to the same offsets of TO: by the kernel, or
/// through a buffer of this module's where it cannot copy between them.
/// The caller holds the allocator's lock, so nothing here may allocate.
fn copy_range(from: BorrowedFd<'_>, to: BorrowedFd<'_>, start: u64, end: u64) -> std::io::Result<()> {
    let ended = || std::io::Error::from(std::io::ErrorKind::UnexpectedEof);
    let mut at = start;
    while at < end {
        let (mut input, mut output) = (at, at);
        let want = usize::try_from(end - at).unwrap_or(usize::MAX);
        match super::sys::copy_file_range(from, &mut input, to, &mut output, want) {
            Ok(0) => return Err(ended()),
            Ok(n) => {
                at += n as u64;
                continue;
            }
            Err(rustix::io::Errno::XDEV | rustix::io::Errno::INVAL | rustix::io::Errno::NOSYS | rustix::io::Errno::OPNOTSUPP) => {}
            Err(error) => return Err(error.into()),
        }
        // A static Mutex lazily allocates its pthread lock on Darwin,
        // reentering the allocator while we hold its lock.
        let mut buffer = [0_u8; 16 * 1024];
        let want = buffer.len().min(want);
        // HOST(pure): reads an image or arena file, a regular file
        let read = rustix::io::pread(from, &mut buffer[..want], at)?;
        if read == 0 {
            return Err(ended());
        }
        let mut done = 0;
        while done < read {
            // HOST(thread, escape): writes the image file, in a world capture, which consumes its VM: no turn follows
            let n = rustix::io::pwrite(to, &buffer[done..read], at + done as u64)?;
            if n == 0 { return Err(std::io::ErrorKind::WriteZero.into()); }
            done += n;
        }
        at += read as u64;
    }
    Ok(())
}
