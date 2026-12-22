//! While the prompt waits on I/O its typeahead is held, and so are the keys
//! typed after a command that queues behind another (`Vm::input_hold`).
//! During the holder's resumption the same FIFO holds any peers' incomplete
//! key sequences.
//! Window notifications stay live in both directions.
use super::{InputEvent, Shared, VecDeque};
use crate::quit;
use romacs_display_runtime::thread_comm::user_input_root;

pub(crate) struct Blocked {
    readers: Readers,
    held: VecDeque<InputEvent>,
}

enum Readers {
    /// One turn's root. Input without an explicit root (zero) belongs to it.
    /// A prompt's keys are its own; a queued command's are TYPEAHEAD, which
    /// any Lisp that reads may take.
    Turn { roots: [u64; 2], quit_pending: bool, typeahead: bool },
    Prefixes(Vec<u64>),
}

impl Blocked {
    fn roots(&self) -> &[u64] {
        match &self.readers {
            Readers::Turn { roots, .. } => roots,
            Readers::Prefixes(roots) => roots,
        }
    }

    pub(super) fn route(&mut self, event: InputEvent) -> Option<InputEvent> {
        if user_input_root(&event).is_none_or(|id| self.roots().binary_search(&id).is_err()) {
            return Some(event);
        }
        if let Readers::Turn { quit_pending, .. } = &mut self.readers {
            *quit_pending |= quit::is_quit_char(&event);
        }
        self.held.push_back(event);
        None
    }
}

impl Shared {
    pub(super) fn reserved_roots(&self) -> &[u64] {
        self.blocked.as_ref().map_or(&[], Blocked::roots)
    }

    /// Hold ROOT's keys from now on, as TYPEAHEAD or a prompt's own, or
    /// none: any held otherwise go back in front.
    pub(crate) fn hold_input(&mut self, root: Option<u64>, typeahead: bool) {
        let held = match &self.blocked {
            Some(Blocked { readers: Readers::Turn { roots: [_, root], typeahead, .. }, .. }) => Some((*root, *typeahead)),
            _ => None,
        };
        if held.is_some() && held != root.map(|root| (root, typeahead)) { self.release_input(); }
        if let Some(root) = root && self.blocked.is_none() {
            self.reserve(Readers::Turn { roots: [0, root], quit_pending: false, typeahead });
        }
    }

    /// Lisp asks for input while a queued command holds it: a question of
    /// the command it queues behind, or a timer's. The loop holds the rest
    /// again.
    pub(super) fn lend_typeahead(&mut self) {
        if matches!(&self.blocked, Some(Blocked { readers: Readers::Turn { typeahead: true, .. }, .. })) { self.release_input(); }
    }

    /// The prompt can now read its own keys. Keep an early suffix in
    /// front of any later input from that peer until the prompt returns.
    pub(crate) fn resume_prompt(&mut self, prefixes: impl Iterator<Item = u64>) {
        self.release_input();
        let mut roots: Vec<_> = prefixes.collect();
        if roots.is_empty() { return; }
        roots.sort_unstable();
        self.reserve(Readers::Prefixes(roots));
    }

    /// Include typeahead that arrived before the reader parked.
    fn reserve(&mut self, readers: Readers) {
        self.blocked = Some(Blocked { readers, held: VecDeque::new() });
        for _ in 0..self.pending.len() {
            if let Some(event) = self.pending.pop_front() { self.enqueue(event); }
        }
    }

    pub(super) fn route(&mut self, event: InputEvent) -> Option<InputEvent> {
        match &mut self.blocked {
            Some(blocked) => blocked.route(event),
            None => Some(event),
        }
    }

    pub(crate) fn enqueue(&mut self, event: InputEvent) {
        if let Some(event) = self.route(event) { self.pending.push_back(event); }
    }

    /// A nested host read cannot reach the VM. Deliver each press at the
    /// next turn boundary, retaining its receipt until the VM takes it.
    pub(crate) fn prompt_quits(&mut self, mut press: impl FnMut(u64) -> bool) -> bool {
        let Some(blocked) = &mut self.blocked else { return false };
        let Readers::Turn { roots: [_, root], quit_pending, .. } = &mut blocked.readers else { return false };
        if !std::mem::take(quit_pending) { return false; }
        let before = blocked.held.len();
        blocked.held.retain(|event| !quit::is_quit_char(event) || !press(*root));
        blocked.held.len() != before
    }

    pub(crate) fn release_input(&mut self) {
        let Some(blocked) = self.blocked.take() else { return };
        for event in blocked.held.into_iter().rev() { self.pending.push_front(event); }
    }
}
