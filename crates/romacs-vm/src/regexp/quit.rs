//! The quit probe of a search or a compilation. The matcher asks a plain
//! function, which reads what the VM armed for this thread, and only
//! [`ArmedQuit::probe`] hands that function out: no search starts here
//! without saying what may stop it.
use super::Fault;
use crate::{Value, Vm};

/// What the matcher's quit probe reads while a search runs on this thread
/// (`Vm::arm_regexp_quit`): one cell, set and cleared once a search.
#[derive(Clone, Copy)]
struct Armed {
    /// The quit signal of the VM whose search runs, while a C-g may stop
    /// its matcher; null otherwise.
    quit: *const crate::QuitSignal,
    /// The user signals `debug-on-event` named when that search began
    /// (`Vm::debug_event_mask`): no Lisp runs inside a match to change it.
    debug_events: u8,
    /// For the search's extent, what an inspection reads: the matcher
    /// touches neither, and the search runs no Lisp.
    frames: Option<(*const crate::backtrace::Backtrace, *const Vec<crate::threaded::Frame>, *const Vec<String>)>,
}
impl Armed {
    /// No search armed.
    const fn idle() -> Self {
        Self { quit: std::ptr::null(), debug_events: 0, frames: None }
    }
}
thread_local! {
    static ARMED: std::cell::Cell<Armed> = const { std::cell::Cell::new(Armed::idle()) };
}

/// A C-g the host counted for the searching VM, or a debug event. No while
/// none is armed.
fn probe() -> bool {
    let armed = ARMED.with(std::cell::Cell::get);
    if !armed.quit.is_null() { crate::gap_probe::safepoint(None); }
    // An inspection leaves the match alone: only a real quit stops it. Each
    // check runs only where the search armed it, as GNU's maybe_quit tests
    // one flag: a backtracking match polls at every failure.
    if let Some((backtrace, frames, symbols)) = armed.frames && crate::host::inspect_pending() {
        let generation = crate::host::inspect_generation();
        // SAFETY: set for the extent of one search by the VM that owns them
        // (`ArmedQuit`); nothing changes them while it matches.
        let json = unsafe { crate::inspect::snapshot_names(&*backtrace, &*frames, &*symbols, "regexp") };
        crate::host::inspect_publish(generation, json);
    }
    // SAFETY: set only for the extent of one search by the VM that owns the
    // signal (`ArmedQuit`), which outlives the search.
    (!armed.quit.is_null() && unsafe { (*armed.quit).due() })
        || (armed.debug_events != 0 && crate::host::user_signal_waiting(armed.debug_events))
}

/// What may stop a search, until dropped; then again what might before it.
pub(crate) struct ArmedQuit {
    /// Whether the probe can answer yes.
    asks: bool,
    before: Armed,
}
impl ArmedQuit {
    fn new(armed: Armed) -> Self {
        let asks = !armed.quit.is_null() || armed.debug_events != 0;
        Self { asks, before: ARMED.with(|cell| cell.replace(armed)) }
    }

    /// Nothing stops the search but its own limits: its caller has nowhere
    /// to raise a quit, and a C-g waits for the next poll.
    pub(crate) fn held() -> Self {
        Self::new(Armed::idle())
    }

    /// What the search asks, valid while this lives.
    #[expect(clippy::unused_self, reason = "what it asks is armed only while there is one")]
    pub(crate) fn probe(&self) -> fn() -> bool {
        probe
    }
}
impl Drop for ArmedQuit {
    fn drop(&mut self) {
        ARMED.with(|cell| cell.set(self.before));
    }
}

impl Vm {
    /// Let the matcher poll the host's C-g, or a debug event, during one
    /// search, as GNU's polls `maybe_quit` at its backtrack sites: only where
    /// the quit would be acted on, so an aborted search always ends in
    /// `quit`. A C-g only while `inhibit-quit` is nil; a debug event
    /// whatever it is, since `handle_user_signal` clears it.
    pub(crate) fn arm_regexp_quit(&self) -> ArmedQuit {
        let reached = self.native_quit_reached();
        let inhibit = self.var(self.known_captured(crate::Known::InhibitQuit));
        let presses = reached && std::sync::Arc::strong_count(&self.mutator.quit) > 1 && (inhibit == Value::NIL || inhibit == Value::UNBOUND);
        let debug_events = if reached { self.debug_event_mask() } else { 0 };
        let inspected = self.mutator.process_signals && crate::host::inspect_enabled();
        ArmedQuit::new(Armed {
            quit: if presses { std::sync::Arc::as_ptr(&self.mutator.quit) } else { std::ptr::null() },
            debug_events,
            frames: inspected.then_some((&raw const self.mutator.backtrace, &raw const self.mutator_rest.frames, &raw const self.symbol_names)),
        })
    }
    /// After an ARMED search: the host's C-g or a debug event, if the
    /// matcher may have stopped for it, as `quit`.
    pub(super) fn regexp_quit(&mut self, armed: ArmedQuit) -> std::result::Result<(), Fault> {
        let asked = armed.asks;
        drop(armed);
        if !asked || !(self.mutator.quit.due() || crate::host::user_signal_waiting(self.debug_event_mask())) {
            return Ok(());
        }
        match self.maybe_quit() {
            Some(crate::threaded::Escape::Signal(..)) => Err(Fault::Signal("quit", Vec::new())),
            // A C-g `inhibit-quit' holds, which the matcher did not stop
            // for; the next safepoint has it.
            _ => Ok(()),
        }
    }
}
