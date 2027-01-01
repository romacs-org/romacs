//! A global allocator that counts, for a test that holds an exact number of
//! allocations: what a piece of code allocates on its thread and in the
//! whole process, and the bytes it leaves live (`measure`). An
//! executable installs it as its `#[global_allocator]` and declares this
//! module once: a second copy has counters of its own, which stay zero. The
//! VM's tests share the one of the `counting` target (`tests/counting`).
use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};

pub struct Counting;

/// Allocations and reallocations made, by every thread.
static ALLOCS: AtomicUsize = AtomicUsize::new(0);
/// Bytes live.
pub static LIVE: AtomicUsize = AtomicUsize::new(0);
/// The most bytes live at once, by every thread, since a test last stored
/// what was live here. That reset needs no other thread allocating at the
/// time: a peak it reaches between the test's load and store is lost.
pub static PEAK: AtomicUsize = AtomicUsize::new(0);

thread_local! {
    static TRACKING: Cell<bool> = const { Cell::new(false) };
    static TRACKED: Cell<usize> = const { Cell::new(0) };
    static TRACKED_BYTES: Cell<usize> = const { Cell::new(0) };
}

/// What F returns; the allocations and reallocations it made on this
/// thread, and in the whole process; and how many more bytes are live
/// after it than before (negative when fewer).
pub fn measure<T>(f: impl FnOnce() -> T) -> (T, usize, usize, isize) {
    let (result, local, all, grown, _) = measure_with_bytes(f);
    (result, local, all, grown)
}

/// Also count this thread's requested bytes, including transient allocations
/// and the full requested size of reallocations.
pub fn measure_with_bytes<T>(f: impl FnOnce() -> T) -> (T, usize, usize, isize, usize) {
    let (allocs, live) = (ALLOCS.load(Relaxed), LIVE.load(Relaxed));
    TRACKED.set(0);
    TRACKED_BYTES.set(0);
    TRACKING.set(true);
    let result = f();
    TRACKING.set(false);
    let grown = LIVE.load(Relaxed).wrapping_sub(live).cast_signed();
    (
        result,
        TRACKED.get(),
        ALLOCS.load(Relaxed) - allocs,
        grown,
        TRACKED_BYTES.get(),
    )
}

/// Count one allocation or reallocation that made GREW bytes live and
/// SHRANK bytes free.
fn counted(grew: usize, shrank: usize) {
    ALLOCS.fetch_add(1, Relaxed);
    // One step, so a block that moved is never live twice, nor gone while
    // another thread's allocation sets the peak.
    let change = grew.wrapping_sub(shrank);
    PEAK.fetch_max(LIVE.fetch_add(change, Relaxed).wrapping_add(change), Relaxed);
    // A thread's locals may be gone as it exits: then it counts nothing.
    let _ = TRACKING.try_with(|on| {
        if on.get() {
            let _ = TRACKED.try_with(|n| n.set(n.get() + 1));
            let _ = TRACKED_BYTES.try_with(|n| n.set(n.get() + grew));
        }
    });
}

// UNSAFE(GlobalAlloc is an unsafe trait: an allocator promises valid, disjoint blocks)
// SAFETY: every block comes from the system allocator and goes back to it
// unchanged; this only counts.
unsafe impl GlobalAlloc for Counting {
    // UNSAFE(GlobalAlloc's methods are unsafe fns by the trait)
    // SAFETY: the caller's contract is GlobalAlloc::alloc's.
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        // UNSAFE(GlobalAlloc's methods are unsafe fns by the trait)
        // SAFETY: LAYOUT is the caller's, passed on unchanged.
        let at = unsafe { System.alloc(layout) };
        if !at.is_null() {
            counted(layout.size(), 0);
        }
        at
    }

    // UNSAFE(GlobalAlloc's methods are unsafe fns by the trait)
    // SAFETY: the caller's contract is GlobalAlloc::dealloc's.
    unsafe fn dealloc(&self, at: *mut u8, layout: Layout) {
        LIVE.fetch_sub(layout.size(), Relaxed);
        // UNSAFE(GlobalAlloc's methods are unsafe fns by the trait)
        // SAFETY: AT and LAYOUT are the caller's, a block the system allocator made.
        unsafe { System.dealloc(at, layout) }
    }

    // UNSAFE(GlobalAlloc's methods are unsafe fns by the trait)
    // SAFETY: the caller's contract is GlobalAlloc::realloc's.
    unsafe fn realloc(&self, at: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        // UNSAFE(GlobalAlloc's methods are unsafe fns by the trait)
        // SAFETY: the arguments are the caller's, a block the system allocator made.
        let moved = unsafe { System.realloc(at, layout, size) };
        if !moved.is_null() {
            counted(size, layout.size());
        }
        moved
    }
}
