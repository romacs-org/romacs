//! What may stop a search or a compilation. The matcher asks once it has
//! done some work ([`ArmedQuit::due`]), and the caller once more as it ends
//! ([`ArmedQuit::end`]): a search too short to ask costs one look.
use super::Fault;
use crate::{Vm, quit::NativeStop};
use std::cell::{Cell, OnceCell};

thread_local! {
    /// Nothing stops the searches of this thread but their own limits.
    static HELD: Cell<bool> = const { Cell::new(false) };
}

/// Searches run on while this lives: their caller has nowhere to raise a
/// quit, and a C-g waits for the next poll.
pub(super) struct Held {
    before: bool,
}
impl Held {
    pub(super) fn new() -> Self {
        Self { before: HELD.replace(true) }
    }
}
impl Drop for Held {
    fn drop(&mut self) {
        HELD.set(self.before);
    }
}

/// The quit of one search. No Lisp runs while the VM is borrowed, so what
/// may stop the search is the same whenever it first asks.
pub(crate) struct ArmedQuit<'v> {
    vm: &'v Vm,
    /// Made when first asked.
    // CELL(Plain)
    stop: OnceCell<NativeStop>,
    /// It said to stop. Input that did has arrived, whether or not the host
    /// still has it queued.
    // CELL(Plain)
    stopped: Cell<bool>,
}

/// A quit is due after a search ([`Vm::regexp_quit`]).
pub(crate) struct Due {
    /// Input may be what is due.
    input: bool,
}

impl ArmedQuit<'_> {
    /// Whether to stop: a C-g, input, a debug event.
    pub(crate) fn due(&self) -> bool {
        if HELD.get() { return false; }
        // An inspection leaves the match alone: only a real quit stops it.
        if self.vm.mutator.process_signals && crate::host::inspect_enabled() && crate::host::inspect_pending() { self.inspect(); }
        self.asked()
    }

    fn asked(&self) -> bool {
        let due = self.stopped.get() || self.stop.get_or_init(|| self.vm.search_stop()).due();
        self.stopped.set(due);
        due
    }

    #[cold]
    fn inspect(&self) {
        let vm = self.vm;
        let generation = crate::host::inspect_generation();
        let json = crate::inspect::snapshot_names(vm.site_leaf_function(), &vm.mutator.backtrace, &vm.mutator_rest.frames, &vm.symbol_names, "regexp");
        crate::host::inspect_publish(generation, json);
    }

    /// As the search ends: what stopped it, or is due now.
    #[inline]
    pub(super) fn end(self) -> Option<Due> {
        if !self.stopped.get() && !self.vm.search_stop_possible() { return None; }
        self.look()
    }

    #[cold]
    fn look(self) -> Option<Due> {
        let due = !HELD.get() && self.asked();
        due.then(|| Due { input: self.stop.get().is_some_and(NativeStop::hears_input) })
    }
}

impl Vm {
    /// Let the matcher poll during one search, as GNU's polls `maybe_quit`
    /// at its backtrack sites: only where the stop would be acted on
    /// ([`Self::search_stop`]), so an aborted search always ends in it.
    pub(crate) fn arm_regexp_quit(&self) -> ArmedQuit<'_> {
        ArmedQuit { vm: self, stop: OnceCell::new(), stopped: Cell::new(false) }
    }
    /// Raise what was DUE as a search ended, as [`Self::maybe_quit`] does.
    #[inline]
    pub(super) fn regexp_quit(&mut self, due: Option<Due>) -> std::result::Result<(), Fault> {
        due.map_or(Ok(()), |due| self.raise_regexp_quit(&due))
    }

    #[cold]
    fn raise_regexp_quit(&mut self, due: &Due) -> std::result::Result<(), Fault> {
        let escape = self.maybe_quit().or_else(|| {
            if !due.input { return None; }
            self.note_input_for_throw();
            self.maybe_quit()
        });
        escape.map_or(Ok(()), |escape| Err(Fault::Escape(escape)))
    }
}
