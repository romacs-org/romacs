//! Collector pools and the process policy for running work off-thread.
//! Isolates forbid both marking and releasing memory on another thread.
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

/// Threads a mark may use, set by the process's own entry point.
static WORKERS: AtomicUsize = AtomicUsize::new(1);

/// No collection in this process uses threads, whatever anything asks.
static FORBIDDEN: AtomicBool = AtomicBool::new(false);

/// Mark on N threads from now on: what a session's entry point asks. Nothing
/// about threads is in a `Vm` or a world.
pub fn set_workers(n: usize) {
    WORKERS.store(n.max(1), Ordering::Relaxed);
}

/// This process may fork, and a zygote must hold no thread
/// (`isolate_fork_refusal`): the rule that overrides every setting,
/// `ROMACS_GC_WORKERS` included, which an isolate inherits.
pub fn forbid_threads() {
    FORBIDDEN.store(true, Ordering::Release);
}

/// Whether this process, as it stands, must do its own releasing and
/// marking: a build, one that may fork, and a builder, whose pool would land
/// in the heap that becomes its image.
fn single() -> bool {
    crate::host::mode() != crate::host::Mode::Off || FORBIDDEN.load(Ordering::Acquire) || crate::world::arena::heap_is_image()
}

/// The threads a collection uses, ASKED being a test mode's (0: none): one
/// where the process is `single`. An idle collection's look for a
/// key stays on the calling thread, which holds the host; the others stop
/// when it finds one.
pub(crate) fn threads(asked: usize) -> usize {
    if single() { return 1; }
    match asked {
        0 => WORKERS.load(Ordering::Relaxed),
        n => n,
    }
}

/// `threads` for a mark about to be split: one where the system refuses the
/// threads, and the collecting thread then does all of it.
pub(crate) fn mark_threads(asked: usize) -> usize {
    let n = threads(asked);
    if n > 1 && marking_pool(n - 1).is_none() { 1 } else { n }
}

/// A pool of its own, as the global one runs the user's fuzzy matching. Made
/// by the first collection that wants threads, at its N: the number is the
/// process's (`set_workers`), and a test asking for more gets these. Every VM
/// in the process shares it, so one collection's scope can wait behind
/// another's tasks: a longer pause, never a deadlock. None when the system
/// refuses the threads.
fn marking_pool(n: usize) -> Option<&'static rayon::ThreadPool> {
    static POOL: OnceLock<rayon::ThreadPool> = OnceLock::new();
    made(&POOL, "romacs-gc", n)
}

/// The pool of a mark `mark_threads` gave N + 1 threads.
pub(super) fn pool(n: usize) -> &'static rayon::ThreadPool {
    marking_pool(n).expect("`mark_threads` found the threads")
}

/// Run after queued drops, or inline when this process must stay
/// single-threaded or the system refuses the thread.
pub(super) fn on_dropper(job: impl FnOnce() + Send + 'static) {
    static POOL: OnceLock<rayon::ThreadPool> = OnceLock::new();
    if FORBIDDEN.load(Ordering::Acquire) {
        return job();
    }
    match made(&POOL, "romacs-gc-graves", 1) {
        // HOST(pure): queues work on the process's collector pool
        Some(pool) => pool.spawn(job),
        None => job(),
    }
}

/// Drop VALUE, whose parts take long to free one by one, on the thread that
/// drops graves; here where the process is `single`.
pub(crate) fn drop_elsewhere(value: impl Send + 'static) {
    if single() { return drop(value); }
    on_dropper(move || drop(value));
}

/// Give back what an idle collection freed: behind its graves on the thread
/// that drops them, so that their storage is free by then and nobody waits.
/// Where a collection has no threads, here.
pub(crate) fn trim_after_graves(asked: usize) {
    if threads(asked) == 1 { return crate::world::arena::trim(); }
    on_dropper(|| {
        crate::world::arena::trim();
        #[cfg(test)]
        super::test::TRIMS.fetch_add(1, Ordering::AcqRel);
    });
}

/// A VM's last field: once the VM's other fields are dropped, the arena's
/// free memory goes back to the system (`world::arena::settle`), on the
/// graves' thread behind any graves the VM left, or inline in an isolate.
#[derive(Default, romacs_snapshot::Snapshot)]
pub(crate) struct ArenaSettle;

impl Drop for ArenaSettle {
    fn drop(&mut self) {
        on_dropper(crate::world::arena::settle);
    }
}

/// POOL, made of N threads at its first use. A refusal is not kept: the next
/// use asks again. Of two VMs that make it at once, one's is dropped unused.
fn made(pool: &'static OnceLock<rayon::ThreadPool>, name: &'static str, n: usize) -> Option<&'static rayon::ThreadPool> {
    if pool.get().is_none() {
        let threads = rayon::ThreadPoolBuilder::new().num_threads(n).thread_name(move |i| format!("{name}-{i}"));
        let _ = pool.set(crate::host::with_signals_blocked(|| threads.build()).ok()?);
    }
    pool.get()
}
