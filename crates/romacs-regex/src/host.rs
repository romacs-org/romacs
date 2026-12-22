//! Per-thread host hooks the matcher polls.
//!
//! GNU's matcher polls `maybe_quit` where it backtracks, so `C-g` aborts a
//! long match. The quit flag belongs to the host's evaluator, not to any
//! text the engine reads, so it is a hook rather than a trait method: each
//! thread that runs host code installs its probe once, and a thread with no
//! probe never quits.
//!
//! The probe is a plain `fn` reading the host's own thread-local flag; it must
//! not run Lisp or touch any heap, since it is called mid-match.

use std::cell::Cell;

thread_local! {
    static QUIT_PROBE: Cell<Option<fn() -> bool>> = const { Cell::new(None) };
}

/// Install `probe` as this thread's quit poll, returning the one it replaces.
#[must_use = "restore the previous quit hook after a temporary replacement"]
pub fn set_quit_probe(probe: Option<fn() -> bool>) -> Option<fn() -> bool> {
    QUIT_PROBE.replace(probe)
}

/// Whether the host has a quit pending on this thread. `false` when no probe
/// is installed. A search asks once per few thousand steps.
#[must_use]
#[inline]
pub fn quit_pending() -> bool {
    QUIT_PROBE.get().is_some_and(|probe| probe())
}
