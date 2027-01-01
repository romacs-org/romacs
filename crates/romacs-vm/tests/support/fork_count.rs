//! The forks a thread makes, for a test that something is spawned and never
//! forked: fork(2) runs every library's fork handlers, `posix_spawn` none.
use std::cell::Cell;

thread_local! {
    static FORKS: Cell<u32> = const { Cell::new(0) };
}

extern "C" fn count_fork() {
    FORKS.set(FORKS.get().wrapping_add(1));
}

/// Count forks from here on. Without its handler the count stays zero
/// whatever forks, so a refused registration ends the test.
pub fn register() {
    // UNSAFE(rustix lists pthread_atfork as not implemented; in Cargo.lock only libc binds it, unsafely)
    // SAFETY: COUNT_FORK, run in the parent before each fork, takes nothing,
    // only sets a thread-local that needs no drop, and cannot unwind; null
    // parent and child handlers are allowed.
    let registered = unsafe { libc::pthread_atfork(Some(count_fork), None, None) };
    assert_eq!(registered, 0, "no fork handler, so no fork would be counted");
}

/// The forks this thread made since `register`.
pub fn forks() -> u32 {
    FORKS.get()
}
