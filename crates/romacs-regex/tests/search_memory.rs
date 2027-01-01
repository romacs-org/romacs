//! Only one test in this binary. Count live requested bytes across the
//! entire search, including transient allocations the matcher never reports.
mod common;
#[path = "../../romacs-vm/tests/support/counting_alloc.rs"]
mod counting_alloc;

use common::Case;
use counting_alloc::{Counting, LIVE, PEAK, measure};
use romacs_regex::{Search, Window, regex_compile};
use std::sync::atomic::Ordering::Relaxed;

const CASES: [Case; 16] = [
    Case::Square(4000), Case::Square(60_000), Case::Empty, Case::Rollback, Case::Captures, Case::Stars, Case::Slots,
    Case::Burst(true), Case::Burst(false), Case::Groups, Case::Anchored, Case::Sparse,
    Case::Branches(true), Case::Branches(false), Case::Refbib(true), Case::Refbib(false),
];

#[global_allocator]
static ALLOCATOR: Counting = Counting;

/// The most bytes F held live at once, beyond those live before it.
fn peak_of(f: impl FnOnce()) -> usize {
    let baseline = LIVE.load(Relaxed);
    PEAK.store(baseline, Relaxed);
    f();
    PEAK.load(Relaxed) - baseline
}

fn peak(case: Case) -> usize {
    let (source, text) = case.input();
    let pattern = regex_compile(&source, false).expect("compiles");
    let (start, last) = case.bounds(text.len());
    let window = Window { text: text.as_bytes(), stop: text.len(), more: false, base: 0, facts: None, mark: 0, quit: &|| false };
    peak_of(|| {
        let mut search = Search::default();
        let _answer = search.find(&pattern, window, start, last);
    })
}

/// The count itself: a block that grows is one block, never the old and the
/// new at once, and what is gone by the end was still held.
fn counts_a_grown_block_once() {
    let (peak, requests, ..) = measure(|| peak_of(|| {
        let mut block = Vec::<u8>::with_capacity(40 << 20);
        std::hint::black_box(&mut block).reserve_exact(60 << 20);
    }));
    assert_eq!(requests, 2, "an allocation and a reallocation");
    assert!((60 << 20..61 << 20).contains(&peak), "a block grown from 40 to 60 MiB: {peak} live bytes");
}

#[test]
fn one_search_fits_in_64_mib() {
    counts_a_grown_block_once();
    // Search caches storage in thread locals. Start each measurement cold.
    let over: Vec<_> = CASES.into_iter().filter(|&case| {
        let bytes = std::thread::spawn(move || peak(case)).join().expect("search completed");
        println!("{case:?}: {bytes} live bytes");
        bytes > 64 << 20
    }).collect();
    assert!(over.is_empty(), "over 64 MiB: {over:?}");
}
