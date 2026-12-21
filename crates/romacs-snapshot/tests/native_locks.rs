//! Taking a source lock is the source's work, whatever the guarded value
//! then copies is the copy's: an arena allocator that routes a copy's blocks
//! asks `native_locking` and leaves a lock's lazily made native state (a
//! pthread mutex on Darwin) in the ordinary heap, where the source frees it.
use romacs_snapshot::{Copier, Partial, Schema, Settle, Walk, native_locking};
use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;
use std::sync::{Mutex, RwLock};

thread_local! {
    /// Whether this thread records its allocations, and how many came
    /// with `native_locking` false and true.
    static RECORD: Cell<(bool, usize, usize)> = const { Cell::new((false, 0, 0)) };
}

struct Recording;

// UNSAFE(the allocation observer must implement GlobalAlloc to intercept native allocations)
// SAFETY: every call forwards to System unchanged; only thread-local
// counters with no destructor are touched besides.
unsafe impl GlobalAlloc for Recording {
    // UNSAFE(GlobalAlloc requires an unsafe alloc implementation)
    // SAFETY: the caller supplies a valid allocation layout.
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let (on, routed, native) = RECORD.get();
        if on {
            RECORD.set(if native_locking() { (on, routed, native + 1) } else { (on, routed + 1, native) });
        }
        // UNSAFE(System.alloc requires the original allocator contract)
        // SAFETY: the caller supplies a valid allocation layout.
        unsafe { System.alloc(layout) }
    }
    // UNSAFE(GlobalAlloc requires an unsafe dealloc implementation)
    // SAFETY: the pointer and layout came from the same System allocation.
    unsafe fn dealloc(&self, at: *mut u8, layout: Layout) {
        // UNSAFE(System.dealloc requires the original allocator contract)
        // SAFETY: the pointer and layout came from the same System allocation.
        unsafe { System.dealloc(at, layout) }
    }
}

#[global_allocator]
static ALLOCATOR: Recording = Recording;

/// A value whose every walk, weigh and copy allocates, and checks that the
/// lock around it is no longer being taken.
#[derive(Debug)]
struct Probe;

impl Probe {
    fn touch() {
        assert!(!native_locking(), "the guarded value is read outside the lock's acquisition");
        drop(std::hint::black_box(vec![0u8; 16]));
    }
}

impl Schema for Probe {
    fn walk(&self, _: &mut Walk<'_>) {
        Self::touch();
    }
    fn any(&self) -> Option<&dyn std::any::Any> {
        None
    }
    fn settle(&mut self, _: &mut Settle) {}
    fn copy(&self, _: &mut Copier) -> Self {
        Self::touch();
        Self
    }
    fn copy_step(&self, _: &mut Partial, _: &mut Copier) -> Option<Self> {
        Self::touch();
        Some(Self)
    }
    fn weigh(&self, _: &mut usize) {
        Self::touch();
    }
}

/// The allocations RUN makes: (with `native_locking` false, true).
fn recorded(run: impl FnOnce()) -> (usize, usize) {
    RECORD.set((true, 0, 0));
    run();
    let (_, routed, native) = RECORD.get();
    RECORD.set((false, 0, 0));
    (routed, native)
}

#[test]
fn walks_weighs_and_copies_allocate_routed_once_a_source_lock_is_taken() {
    let mutex = Mutex::new(Probe);
    let lock = RwLock::new(Probe);
    let (routed, _) = recorded(|| {
        let mut copier = Copier::new();
        let mut observe = |_: &dyn std::any::Any, _: &mut romacs_snapshot::Notes| {};
        let mut walk = Walk::new(&mut observe);
        walk.value(&mutex);
        walk.value(&lock);
        drop(walk);
        let mut budget = usize::MAX;
        mutex.weigh(&mut budget);
        let _copies = (mutex.copy(&mut copier), lock.copy(&mut copier));
        let _step = mutex.copy_step(&mut Partial::default(), &mut copier);
    });
    assert!(routed >= 5, "each probe's allocation is the copy's: {routed}");
    assert!(!native_locking());
}

#[test]
fn a_panic_while_copying_a_locked_value_leaves_allocation_routed() {
    struct Boom;
    impl Schema for Boom {
        fn walk(&self, _: &mut Walk<'_>) {}
        fn any(&self) -> Option<&dyn std::any::Any> {
            None
        }
        fn settle(&mut self, _: &mut Settle) {}
        fn copy(&self, _: &mut Copier) -> Self {
            panic!("the copy fails")
        }
    }
    let mutex = Mutex::new(Boom);
    assert!(std::panic::catch_unwind(|| { let _copy = mutex.copy(&mut Copier::new()); }).is_err());
    let poisoned = RwLock::new(Probe);
    let _ = std::panic::catch_unwind(|| {
        let _held = poisoned.write().unwrap();
        panic!("poison the lock");
    });
    assert!(!native_locking());
    let (routed, native) = recorded(|| { let _copy = poisoned.copy(&mut Copier::new()); });
    assert_eq!((routed >= 1, native), (true, 0));
}
