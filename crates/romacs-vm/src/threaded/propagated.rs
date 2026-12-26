//! The escape Lisp run by native code leaves for the engine that called it.
use super::{Engine, Escape, Value, Vm};

/// An escape between engines, with what its handler search has done so far.
#[derive(romacs_snapshot::Snapshot)]
pub(crate) struct Propagated {
    escape: Escape,
    /// `signal-hook-function` has heard it.
    hooked: bool,
    /// The depth a refused entry had reached, which its hook runs at.
    eval_depth: Option<usize>,
}

/// An escape native code raises: no hook has heard it.
impl From<Escape> for Propagated {
    fn from(escape: Escape) -> Self {
        Self { escape, hooked: false, eval_depth: None }
    }
}

impl Propagated {
    /// ESCAPE as it leaves the engine that routed it.
    pub(super) fn routed(escape: Escape) -> Self {
        Self { escape, hooked: true, eval_depth: None }
    }

    /// The signal ESCAPE of an entry refused at `EVAL_DEPTH`.
    pub(super) fn refused(escape: Escape, eval_depth: usize) -> Self {
        Self { escape, hooked: false, eval_depth: Some(eval_depth) }
    }

    pub(crate) fn visit_values(&mut self, visit: &mut impl FnMut(&mut Value)) {
        self.escape.visit_values(visit);
    }
}

impl Engine<'_> {
    /// Carry a nested escape back with its handler-search state. Leave this
    /// engine's own escape untouched when the nested call supplied none.
    pub(super) fn take_propagated_escape(&mut self) -> bool {
        let Some(Propagated { escape, hooked, eval_depth }) = self.vm.mutator.propagated_escape.take() else { return false };
        self.escape = Some(escape);
        self.escape_hooked = hooked;
        self.failed_eval_depth = eval_depth;
        true
    }

    /// Take the search state of this engine's escape: whether the hook has
    /// heard it, and a refused entry's depth.
    pub(super) fn take_search(&mut self) -> (bool, Option<usize>) {
        (std::mem::take(&mut self.escape_hooked), self.failed_eval_depth.take())
    }
}

impl Vm {
    /// The escape that waits in `propagated_escape`.
    pub(crate) fn pending_escape(&self) -> Option<&Escape> {
        self.mutator.propagated_escape.as_ref().map(|pending| &pending.escape)
    }

    /// `pending_escape`, taken by code that drops it or searches afresh.
    pub(crate) fn take_escape(&mut self) -> Option<Escape> {
        self.mutator.propagated_escape.take().map(|pending| pending.escape)
    }

    /// A pending signal's condition and data.
    pub(crate) fn pending_eval_escape(&self) -> Option<(Value, Value)> {
        match *self.pending_escape()? {
            Escape::Signal(condition, data) => Some((condition, data)),
            Escape::Error { condition, object, .. } => self.cons_pair(object).ok().map(|(_, data)| (condition, data)),
            _ => None,
        }
    }

    /// `pending_eval_escape`, taken. A throw stays.
    pub(crate) fn take_signal(&mut self) -> Option<(Value, Value)> {
        self.pending_eval_escape().inspect(|_| self.mutator.propagated_escape = None)
    }

    /// What RUN's Lisp comes to, the escape pending before it set aside and
    /// rooted, as RUN may collect. It is pending again after, in place of
    /// any RUN left, unless RUN says that its own stands.
    pub(crate) fn escape_aside<T>(&mut self, run: impl FnOnce(&mut Self) -> (T, bool)) -> T {
        let mut pending = self.mutator.propagated_escape.take();
        let mut held = vec![];
        if let Some(pending) = &mut pending { pending.visit_values(&mut |value| held.push(*value)); }
        let frame = self.root_frame(&held);
        let (out, stands) = run(self);
        let mut rooted = self.rooted_values(&frame).iter();
        if let Some(pending) = &mut pending { pending.visit_values(&mut |value| *value = *rooted.next().expect("each value was rooted")); }
        self.drop_frame(frame);
        if !stands { self.mutator.propagated_escape = pending; }
        out
    }
}
