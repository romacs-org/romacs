//! Only one test in this binary. Count live requested bytes across the
//! entire search, including transient allocations the matcher never reports.
mod common;

use common::Case;
use romacs_regex::{DefaultSyntaxLookup, Search, Window, regex_compile};
use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};

const CASES: [Case; 17] = [
    Case::Square(4000), Case::Square(60_000), Case::Empty, Case::Rollback, Case::Captures, Case::Stars, Case::Slots,
    Case::Burst(true), Case::Burst(false), Case::Groups, Case::Anchored, Case::Sparse, Case::Longest,
    Case::Branches(true), Case::Branches(false), Case::Refbib(true), Case::Refbib(false),
];

#[global_allocator]
static ALLOCATOR: Counting = Counting;
static LIVE: AtomicUsize = AtomicUsize::new(0);
static PEAK: AtomicUsize = AtomicUsize::new(0);

struct Counting;

fn add(bytes: usize) {
    PEAK.fetch_max(LIVE.fetch_add(bytes, Relaxed) + bytes, Relaxed);
}

// SAFETY: All requests go unchanged to System. Bookkeeping uses only atomics.
// UNSAFE(allocator): GlobalAlloc is the standard allocation interception point.
unsafe impl GlobalAlloc for Counting {
    // SAFETY: the caller keeps `GlobalAlloc`'s contract, which is all System asks.
    // UNSAFE(allocator): the trait declares it unsafe.
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        // SAFETY: Forward the caller's valid nonempty layout unchanged.
        // UNSAFE(allocator): System allocation requires GlobalAlloc.
        let ptr = unsafe { System.alloc(layout) };
        if !ptr.is_null() { add(layout.size()); }
        ptr
    }

    // SAFETY: as for `alloc`: PTR came from System with LAYOUT.
    // UNSAFE(allocator): the trait declares it unsafe.
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        LIVE.fetch_sub(layout.size(), Relaxed);
        // SAFETY: The original System allocation and matching layout are passed through.
        // UNSAFE(allocator): Only the allocating backend can free this pointer.
        unsafe { System.dealloc(ptr, layout) }
    }

    // SAFETY: as for `alloc`: PTR came from System with OLD.
    // UNSAFE(allocator): the trait declares it unsafe.
    unsafe fn realloc(&self, ptr: *mut u8, old: Layout, size: usize) -> *mut u8 {
        // SAFETY: System owns ptr and receives the caller's original layout and valid size.
        // UNSAFE(allocator): Forward realloc to preserve the normal growth behavior.
        let new = unsafe { System.realloc(ptr, old, size) };
        if !new.is_null() {
            LIVE.fetch_sub(old.size(), Relaxed);
            add(size);
        }
        new
    }
}

fn peak(case: Case) -> usize {
    let (source, text) = case.input();
    let pattern = regex_compile(&source, case == Case::Longest, false).expect("compiles");
    let (start, last) = case.bounds(text.len());
    let window = Window { text: text.as_bytes(), stop: text.len(), more: false, point: 0, syntax: &DefaultSyntaxLookup, quit: &|| false };
    let baseline = LIVE.load(Relaxed);
    PEAK.store(baseline, Relaxed);
    let mut search = Search::default();
    let _answer = search.find(&pattern, window, start, last);
    drop(search);
    PEAK.load(Relaxed) - baseline
}

#[test]
fn one_search_fits_in_64_mib() {
    // Search caches storage in thread locals. Start each measurement cold.
    let over: Vec<_> = CASES.into_iter().filter(|&case| {
        let bytes = std::thread::spawn(move || peak(case)).join().expect("search completed");
        println!("{case:?}: {bytes} live bytes");
        bytes > 64 << 20
    }).collect();
    assert!(over.is_empty(), "over 64 MiB: {over:?}");
}
