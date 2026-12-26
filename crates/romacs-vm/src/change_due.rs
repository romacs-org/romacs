//! What insdel.c's protocol finds due around a change of the current
//! buffer, read natively for the protocol's entries (prims/change.rs):
//! each answer is GNU's own test, read live where GNU reads it.
use crate::{Known, Value, Vm, prim};
use prim::Fault;

type Faulty<T> = std::result::Result<T, Fault>;

impl Vm {
    /// The current buffer is unmodified (`SAVE_MODIFF` >= MODIFF).
    pub(crate) fn change_unmodified(&mut self) -> Faulty<bool> {
        let buffer = self.buffer_cell();
        Ok(!self.buffer_state(buffer).map_err(Fault::Error)?.modified())
    }

    /// Whether `inhibit-modification-hooks` is set.
    pub(crate) fn change_inhibited(&mut self) -> Faulty<bool> {
        let slot = self.known_slot(Known::InhibitModificationHooks);
        Ok(self.change_value(slot)? != Value::NIL)
    }

    /// `signal_after_change` defers the current buffer's change under
    /// `combine-after-change-calls`: `before-change-functions` is nil or
    /// only a local `syntax-ppss-flush-cache` over a nil default, and the
    /// buffer has no overlays.
    pub(crate) fn after_change_deferred(&mut self) -> Faulty<bool> {
        let combine_slot = self.known_slot(Known::CombineAfterChangeCalls);
        let before_slot = self.known_slot(Known::BeforeChangeFunctions);
        if self.change_value(combine_slot)? == Value::NIL { return Ok(false); }
        let before = self.change_value(before_slot)?;
        if before != Value::NIL && !self.only_ppss_flush(before, before_slot)? { return Ok(false); }
        let index = self.buffer_index().map_err(Fault::Error)?;
        Ok(!self.buffer_has_overlays(index))
    }

    /// BEFORE, the value of `before-change-functions` (at SLOT), is
    /// (t syntax-ppss-flush-cache) over a nil default.
    fn only_ppss_flush(&mut self, before: Value, slot: usize) -> Faulty<bool> {
        let Ok((head, rest)) = self.cons_pair(before) else { return Ok(false) };
        let Ok((member, tail)) = self.cons_pair(rest) else { return Ok(false) };
        let flush = Value::reference(self.slot("syntax-ppss-flush-cache") + 1, 7);
        Ok(head == Value::TRUE && member == flush && tail == Value::NIL
            && matches!(self.default_value(slot).map_err(Fault::Error)?, Value::NIL | Value::UNBOUND))
    }

    /// Changes of the current buffer deferred under
    /// `combine-after-change-calls` wait to be run, before the hooks of the
    /// next one. Another buffer's stay queued: were one of their hooks to
    /// escape, the change just made here would never be heard.
    pub(crate) fn after_changes_pending(&mut self) -> Faulty<bool> {
        let slot = self.known_slot(Known::RomacsCombinedChanges);
        if !self.changes_pending_in(slot)? { return Ok(false); }
        let buffer = self.slot("romacs--combined-changes-buffer");
        Ok(self.change_value(buffer)? == self.buffer_cell())
    }

    /// Any buffer's deferred changes wait in SLOT, the Lisp half's queue.
    pub(crate) fn changes_pending_in(&mut self, slot: usize) -> Faulty<bool> {
        // The Lisp half's own plain variable, void until it is installed:
        // never buffer-local, its value cell is its value.
        if self.slots[slot].localness == crate::Localness::Never {
            return Ok(!matches!(self.var(slot), Value::NIL | Value::UNBOUND));
        }
        Ok(self.change_value(slot)? != Value::NIL)
    }
}
