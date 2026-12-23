//! The quit probe of a search or a compilation. The matcher asks a plain
//! function, which reads what the VM armed for this thread, and only
//! [`ArmedQuit::probe`] hands that function out: no search starts here
//! without saying what may stop it.
use super::Fault;
use crate::{Vm, quit::NativeStop};
use std::cell::{Cell, RefCell};

/// For a search's extent, what an inspection reads: the matcher touches
/// none of it, and the search runs no Lisp.
type Inspected = (*const crate::backtrace::Backtrace, *const Vec<crate::threaded::Frame>, *const Vec<String>);

/// What the matcher's quit probe reads while a search runs on this thread
/// (`Vm::arm_regexp_quit`), set and cleared once a search.
struct Armed {
    stop: NativeStop,
    /// It said to stop. Input that did has arrived, whether or not the host
    /// still has it queued.
    stopped: Cell<bool>,
    /// Nothing may stop a search, nor one its caller runs meanwhile.
    held: bool,
    frames: Option<Inspected>,
}
impl Armed {
    /// No search armed.
    const fn idle() -> Self {
        Self { stop: NativeStop::never(), stopped: Cell::new(false), held: false, frames: None }
    }

    fn due(&self) -> bool {
        let due = self.stopped.get() || self.stop.due();
        self.stopped.set(due);
        due
    }
}
thread_local! {
    // CELL(Plain)
    static ARMED: RefCell<Armed> = const { RefCell::new(Armed::idle()) };
}

/// Whether what the searching VM armed is due: a C-g, input, a debug event.
/// No while none is armed.
fn probe() -> bool {
    ARMED.with_borrow(|armed| {
        // An inspection leaves the match alone: only a real quit stops it.
        if let Some((backtrace, frames, symbols)) = armed.frames && crate::host::inspect_pending() {
            let generation = crate::host::inspect_generation();
            // SAFETY: set for the extent of one search by the VM that owns them
            // (`ArmedQuit`); nothing changes them while it matches.
            let json = unsafe { crate::inspect::snapshot_names(&*backtrace, &*frames, &*symbols, "regexp") };
            crate::host::inspect_publish(generation, json);
        }
        armed.due()
    })
}

/// What may stop a search, until dropped; then again what might before it.
pub(crate) struct ArmedQuit {
    before: Armed,
}
impl ArmedQuit {
    fn new(armed: Armed) -> Self {
        Self { before: ARMED.replace(armed) }
    }

    /// Nothing stops the search but its own limits: its caller has nowhere
    /// to raise a quit, and a C-g waits for the next poll.
    pub(crate) fn held() -> Self {
        Self::new(Armed { held: true, ..Armed::idle() })
    }

    /// What the search asks, valid while this lives.
    #[expect(clippy::unused_self, reason = "what it asks is armed only while there is one")]
    pub(crate) fn probe(&self) -> fn() -> bool {
        probe
    }
}
impl Drop for ArmedQuit {
    fn drop(&mut self) {
        ARMED.set(std::mem::replace(&mut self.before, Armed::idle()));
    }
}

impl Vm {
    /// Let the matcher poll during one search, as GNU's polls `maybe_quit`
    /// at its backtrack sites: only where the stop would be acted on
    /// ([`Self::search_stop`]), so an aborted search always ends in it.
    pub(crate) fn arm_regexp_quit(&self) -> ArmedQuit {
        if ARMED.with_borrow(|armed| armed.held) { return ArmedQuit::held(); }
        let inspected = self.mutator.process_signals && crate::host::inspect_enabled();
        ArmedQuit::new(Armed {
            stop: self.search_stop(),
            stopped: Cell::new(false),
            held: false,
            frames: inspected.then_some((&raw const self.mutator.backtrace, &raw const self.mutator_rest.frames, &raw const self.symbol_names)),
        })
    }
    /// After an ARMED search: what the matcher may have stopped for, as
    /// [`Self::maybe_quit`] raises it.
    pub(super) fn regexp_quit(&mut self, armed: ArmedQuit) -> std::result::Result<(), Fault> {
        let (due, input) = ARMED.with_borrow(|armed| (armed.due(), armed.stop.hears_input()));
        drop(armed);
        if !due { return Ok(()); }
        let escape = self.maybe_quit().or_else(|| {
            if !input { return None; }
            self.note_input_for_throw();
            self.maybe_quit()
        });
        escape.map_or(Ok(()), |escape| Err(Fault::Escape(escape)))
    }
}
