//! Buffer write claims of the turns a host parks (`romacs_core::Claims`,
//! `Vm::set_host_parking`): a turn's first write of a buffer's text or
//! point claims it until the turn ends (a minibuffer's, until its read
//! exits), so a turn parked at a wait keeps its buffers as it left them.
//! Another turn's write there parks it on the buffer, queued in the order
//! the turns asked, before anything of the write has run; the host resumes
//! it when the claim is handed on, and the write's primitive runs again. A
//! write that cannot park (no host turn, a nested engine, a continuation, a
//! turn inside a minibuffer) goes through, counted by its site, and so does
//! a callback borrowing its caller's turn (D3). A background process turn
//! holds free buffers through its waits. A callback cannot queue behind
//! a command which may be waiting for its reply. A timer run in a
//! command's wait claims nothing for the command, but queues behind a peer.
//! An isolate's callback claims for itself: what it newly claims is its
//! own through its waits, and let go as it ends (`enter_callback`), but
//! for the command's own buffer, which stays the command's.
use std::collections::BTreeMap;

use romacs_core::claims::{Claims, Queued};
use romacs_core::{BufferId, ClaimKey, TurnId};

use crate::data::Object;
use crate::prim::{Fault, Leaf, Next, Step};
use crate::{Value, Vm};

#[derive(Default)]
pub(crate) struct TurnClaims {
    claims: Claims,
    /// The host turn running now, whose writes claim.
    running: Option<TurnId>,
    /// The running turn's last claimed buffer: the gate's one compare.
    granted: Option<BufferId>,
    /// Whether a refused claim may park the running turn: inside a
    /// primitive's body entered from a call, until its first claimed write
    /// (`Vm::call_generated`), whose retry would repeat that write.
    pub(crate) parks: bool,
    /// Turns handed a buffer by a release, for the host to resume.
    handed: Vec<(TurnId, ClaimKey)>,
    /// Turns woken from a claim wait that closed a cycle, each the
    /// youngest of its cycle: its retried write signals
    /// `buffer-lock-cycle` (`claim_write`).
    cycled: std::collections::BTreeSet<TurnId>,
    /// Writes into a buffer another turn holds that went through, by site.
    through: BTreeMap<&'static str, u64>,
    /// Whether the primitive running now has counted its write through:
    /// one count a call, however many gates its write passes.
    counted: bool,
    /// The callbacks turns are running, each with the buffers it claimed: a
    /// turn's innermost is its last.
    callbacks: Vec<(TurnId, Vec<BufferId>)>,
    /// A process's output goes into its buffer with no Lisp run
    /// (`romacs--read-process-output`'s quiet insertion): a filter's write.
    quiet_filter: bool,
}

impl TurnClaims {
    pub(crate) fn running(&self) -> Option<TurnId> {
        self.running
    }

    /// The last grant is valid only while the same turn keeps running.
    pub(crate) fn set_running(&mut self, turn: Option<TurnId>) {
        self.running = turn;
        self.granted = None;
    }

    /// Keep the turn's claims and hold its own buffer when free, so
    /// type-ahead there waits for the parked command.
    pub(crate) fn park(&mut self, id: TurnId, owner: Option<BufferId>) {
        if let Some(buffer) = owner { self.claims.grant(ClaimKey::Buffer(buffer), id); }
        self.set_running(None);
    }

    /// The running turn begins a callback, whose claims end with it
    /// (`leave_callback`): false outside a turn, which claims nothing.
    pub(crate) fn enter_callback(&mut self) -> bool {
        self.callbacks.extend(self.running.map(|turn| (turn, Vec::new())));
        self.running.is_some()
    }

    /// The running turn's innermost callback ended, however it did: release
    /// what it claimed, and neither its caller's claims nor an outer one's.
    /// OWN, the buffer the turn's command runs for, stays the command's
    /// however the claim came, or type-ahead there would not wait for it.
    pub(crate) fn leave_callback(&mut self, own: Option<BufferId>) {
        let ended = self.callbacks.iter().rposition(|&(turn, _)| Some(turn) == self.running);
        let claimed = ended.map(|at| self.callbacks.remove(at).1);
        for buffer in claimed.into_iter().flatten().filter(|&buffer| Some(buffer) != own) { self.release(ClaimKey::Buffer(buffer)); }
    }

    /// TURN has newly claimed KEY: its innermost callback's, if it runs one.
    fn note_claim(&mut self, key: ClaimKey, turn: TurnId) {
        if let ClaimKey::Buffer(buffer) = key
            && let Some((_, claimed)) = self.callbacks.iter_mut().rfind(|(id, _)| *id == turn) { claimed.push(buffer); }
    }

    /// KEY went to NEXT, first in line, for the host to resume.
    fn hand(&mut self, key: ClaimKey, next: TurnId) {
        self.note_claim(key, next);
        self.handed.push((next, key));
    }

    /// Hand each claim to the first turn queued for it.
    pub(crate) fn end(&mut self, id: TurnId) {
        for (key, next) in self.claims.release(id) { self.hand(key, next); }
        self.callbacks.retain(|&(turn, _)| turn != id);
        self.cycled.remove(&id);
        self.set_running(None);
    }

    pub(crate) fn handoffs_pending(&self) -> bool {
        !self.handed.is_empty()
    }

    pub(crate) fn wait_edges(&self) -> impl ExactSizeIterator<Item = (TurnId, ClaimKey, TurnId)> + '_ {
        self.claims.wait_edges()
    }

    pub(crate) fn held_by_peer(&self, key: ClaimKey) -> bool {
        self.claims.holder(key).is_some_and(|id| Some(id) != self.running)
    }

    pub(crate) fn feature_claimed(&self, slot: usize) -> bool {
        self.claims.holder(ClaimKey::Feature(slot)).is_some()
    }

    /// The loader checks for peers before opening a file or feature.
    pub(crate) fn claim_load(&mut self, key: ClaimKey) {
        let Some(turn) = self.running else { return };
        let granted = self.claims.grant(key, turn);
        debug_assert!(granted);
    }

    /// Release one buffer, feature, file or output before the turn ends.
    pub(crate) fn release(&mut self, key: ClaimKey) {
        let Some(turn) = self.running else { return };
        if let Some(next) = self.claims.release_key(key, turn) { self.hand(key, next); }
        if let ClaimKey::Buffer(buffer) = key && self.granted == Some(buffer) {
            self.granted = None;
        }
    }

    fn grant_buffer(&mut self, buffer: BufferId, turn: TurnId) -> bool {
        let key = ClaimKey::Buffer(buffer);
        let free = !self.callbacks.is_empty() && self.claims.holder(key).is_none();
        if !self.claims.grant(key, turn) { return false; }
        if free { self.note_claim(key, turn); }
        self.granted = Some(buffer);
        true
    }

    /// Whether TURN may write BUFFER now: claimed for it, or, by a timer
    /// that BORROWS the turn's wait, only free of a peer.
    fn takes(&mut self, buffer: BufferId, turn: TurnId, borrows: bool) -> bool {
        if borrows { !self.held_by_peer(ClaimKey::Buffer(buffer)) } else { self.grant_buffer(buffer, turn) }
    }

    /// Quit can be caught by a command which waits again.
    fn abandon_wait(&mut self) {
        let Some(turn) = self.running else { return };
        self.claims.withdraw(turn);
        self.cycled.remove(&turn);
    }

    fn take_cycle(&mut self) -> bool {
        self.running.is_some_and(|id| self.cycled.remove(&id))
    }

    /// One wait graph includes buffer, feature, file and output claims. The youngest
    /// turn in a cycle signals on retry and releases its claims on unwind.
    fn enqueue(&mut self, key: ClaimKey, turn: TurnId) -> bool {
        match self.claims.queue(key, turn) {
            Queued::Waits => true,
            Queued::Refused => false,
            Queued::Breaks(youngest, wanted) => {
                self.cycled.insert(youngest);
                self.handed.push((youngest, wanted));
                true
            }
        }
    }

    /// A primitive's body begins, at a call: it may park until it writes.
    pub(crate) fn enter(&mut self) {
        self.parks = true;
        self.counted = false;
    }

    /// Quiet process output borrows the caller's turn without claiming
    /// buffers on its behalf.
    pub(crate) fn set_quiet_filter(&mut self, on: bool) {
        self.quiet_filter = on;
    }

    /// Writes into a buffer another turn held that went through, by site.
    pub(crate) fn throughs(&self) -> Vec<(&'static str, u64)> {
        self.through.iter().map(|(&site, &n)| (site, n)).collect()
    }

    fn count(&mut self, site: &'static str) {
        if !std::mem::replace(&mut self.counted, true) {
            *self.through.entry(site).or_default() += 1;
        }
    }
}

impl Vm {
    /// Gate a write of the buffer at INDEX, by SITE: claimed for the running
    /// turn, or parked on its holder (`Fault::Claim`, at a primitive's entry
    /// only), or let through and counted.
    pub(crate) fn claim_write(&mut self, index: usize, site: &'static str) -> Result<(), Fault> {
        let Some(buffer) = self.buffer_to_check(index) else { return Ok(()) };
        let Some(turn) = self.claiming_turn() else {
            if self.turn_claims.held_by_peer(ClaimKey::Buffer(buffer)) { self.turn_claims.count(site); }
            return Ok(());
        };
        let borrows = self.marked(crate::Known::RomacsTimerBorrows);
        if self.turn_claims.takes(buffer, turn, borrows) {
            self.turn_claims.parks = false;
            return Ok(());
        }
        // A callback may already have consumed the only reply that
        // will let the holder finish. Preserve D3 on a conflict.
        if self.callback_process().is_some() {
            self.turn_claims.count("process-turn");
            return Ok(());
        }
        // Woken out of a cycle's wait: its retried write signals, before any
        // gate lets it through.
        if self.turn_claims.take_cycle() {
            return Err(self.lock_cycle());
        }
        if self.turn_claims.parks && self.may_park() && self.turn_blocks_at().is_none() {
            if !self.turn_claims.enqueue(ClaimKey::Buffer(buffer), turn) {
                return Err(self.lock_cycle());
            }
            let written = self.buffer_id_at(index).unwrap_or(buffer.0);
            return Err(Fault::Claim(buffer.0, written));
        }
        self.turn_claims.count(site);
        Ok(())
    }

    /// Whether another turn holds the buffer at INDEX.
    pub(crate) fn write_held(&mut self, index: usize) -> bool {
        self.buffer_to_check(index).is_some_and(|buffer| self.turn_claims.held_by_peer(ClaimKey::Buffer(buffer)))
    }

    /// A write of the buffer at INDEX on a path that cannot park or count
    /// (an in-place or quiet case): claimed and true, or false when another
    /// turn holds it, for the general path, which parks or counts.
    pub(crate) fn claim_free(&mut self, index: usize) -> bool {
        let Some(buffer) = self.buffer_to_check(index) else { return true };
        if let Some(turn) = self.claiming_turn() {
            let borrows = self.marked(crate::Known::RomacsTimerBorrows);
            return self.turn_claims.takes(buffer, turn, borrows);
        }
        !self.turn_claims.held_by_peer(ClaimKey::Buffer(buffer))
    }

    /// Skip identity lookup when idle and all further checks on a cache hit.
    fn buffer_to_check(&mut self, index: usize) -> Option<BufferId> {
        if self.turn_claims.running.is_none() && self.turn_claims.claims.is_empty() { return None; }
        let buffer = self.claim_id(index)?;
        (self.turn_claims.granted != Some(buffer)).then_some(buffer)
    }

    /// Put point of the buffer at INDEX at AT, which the caller has checked:
    /// claimed for the running turn as `claim_write`'s when it moves, and
    /// nothing when it stays where it was.
    pub(crate) fn put_point(&mut self, index: usize, at: crate::coordinates::ByteOffset) -> Result<(), Fault> {
        if self.text_at(index).map_err(Fault::Error)?.point() != at { self.claim_write(index, "point")?; }
        self.text_at_mut(index).map_err(Fault::Error)?.set_point(at);
        Ok(())
    }

    /// `(buffer-lock-cycle)`: the running turn's write would close a cycle
    /// of turns waiting on each other's buffers.
    fn lock_cycle(&mut self) -> Fault {
        Fault::Signal(self.known_symbol(crate::known::Known::BufferLockCycle), Value::NIL)
    }

    /// A quiet insertion cannot park. A callback borrowing a command's
    /// wait must not claim buffers on the command's behalf (D3).
    fn claiming_turn(&self) -> Option<TurnId> {
        let turn = self.turn_claims.running?;
        if self.turn_claims.quiet_filter || (self.callback_process().is_some() && !self.process_turn()) {
            return None;
        }
        Some(turn)
    }

    pub(crate) fn process_turn(&self) -> bool {
        self.marked(crate::Known::RomacsProcessTurn)
    }

    /// Whether the turn running now binds NAME to non-nil.
    fn marked(&self, name: crate::Known) -> bool {
        self.known_slot_peek(name).is_some_and(|slot| !matches!(self.var(slot), Value::NIL | Value::UNBOUND))
    }

    fn callback_process(&self) -> Option<Value> {
        let proc = self.var(self.known_slot_peek(crate::Known::RomacsFiltering)?);
        (!matches!(proc, Value::NIL | Value::UNBOUND)).then_some(proc)
    }

    /// The claim key of the buffer at INDEX: its base's, for an indirect
    /// buffer, which shares the base's text.
    fn claim_id(&mut self, index: usize) -> Option<BufferId> {
        let index = match self.objects.get(index)? {
            Object::Buffer(b) if b.base != Value::NIL => b.base.object_index_if()?,
            Object::Buffer(_) | Object::ByteBuffer(_) => index,
            _ => return None,
        };
        self.buffer_id_at(index).map(BufferId)
    }

    pub(crate) fn buffer_claim(&mut self, buffer: Value) -> Option<BufferId> {
        self.claim_id(buffer.object_index_if()?)
    }

    pub(crate) fn feature_slot(&self, name: Value) -> Option<usize> {
        self.sympos_bare(name).index_if(7)?.checked_sub(1)
    }

    pub(crate) fn has_outputs(&self) -> bool {
        self.turn_claims.claims.has_outputs()
    }

    /// Claim the pipe in the same graph as the source buffer. Remember a
    /// queued claim too, since the owner may hand it on just before a quit.
    pub(crate) fn wait_for_output(&mut self, key: ClaimKey, can_park: bool) -> Result<bool, Fault> {
        let claims = &mut self.turn_claims;
        let Some(turn) = claims.running.filter(|_| can_park) else {
            if claims.held_by_peer(key) {
                return Err(Fault::Error("Another turn is writing this pipe".into()));
            }
            return Ok(false);
        };
        if claims.take_cycle() { return Err(self.lock_cycle()); }
        let waiting = !claims.claims.grant(key, turn);
        if waiting && !claims.enqueue(key, turn) { return Err(self.lock_cycle()); }
        if !self.mutator_rest.output_claims.contains(&key) {
            self.hold_output(key);
        }
        Ok(waiting)
    }

    /// Hand off a granted claim or withdraw a waiter, even if a lock
    /// hook escaped or the turn quit just as the old owner let go.
    pub(crate) fn release_output_claim(&mut self, depth: usize) {
        debug_assert_eq!(self.mutator_rest.output_claims.len(), depth + 1);
        if let Some(key) = self.mutator_rest.output_claims.pop() {
            self.turn_claims.abandon_wait();
            self.turn_claims.release(key);
        }
    }

    /// Check before require looks for an early provide. The owner itself
    /// retains GNU's recursive-load handling.
    pub(crate) fn wait_for_feature(&mut self, slot: usize) -> Result<bool, Fault> {
        let Some(turn) = self.turn_claims.running else { return Ok(false) };
        if !self.turn_claims.take_cycle() {
            if !self.turn_claims.held_by_peer(ClaimKey::Feature(slot)) { return Ok(false); }
            if self.turn_blocks_at().is_some() {
                return Err(Fault::Error("Another turn is loading this feature".into()));
            }
            if self.turn_claims.enqueue(ClaimKey::Feature(slot), turn) { return Ok(true); }
        }
        let data = self.list_value(&[Value::reference(slot + 1, 7)]);
        Err(Fault::Signal(self.known_symbol(crate::known::Known::BufferLockCycle), data))
    }

    pub(crate) fn wait_for_file(&mut self, file: usize) -> Result<(), Fault> {
        let turn = self.turn_claims.running.filter(|_| self.turn_blocks_at().is_none())
            .ok_or_else(|| Fault::Error("Another turn is loading this file".into()))?;
        if self.turn_claims.enqueue(ClaimKey::File(file), turn) { return Ok(()); }
        Err(self.file_cycle(file))
    }

    fn file_cycle(&mut self, file: usize) -> Fault {
        let name = self.loader.files[file].to_string_lossy().into_owned();
        let Ok(value) = self.literal(&crate::Form::String(name.clone())) else { return Fault::Error(name) };
        let data = self.list_value(&[value]);
        Fault::Signal(self.known_symbol(crate::known::Known::BufferLockCycle), data)
    }

    pub(crate) fn loading_file(&self, path: &std::path::Path) -> Option<usize> {
        self.turn_claims.claims.loading_files().find_map(|(id, owner)| {
            (Some(owner) != self.turn_claims.running && self.loader.files[id] == path).then_some(id)
        })
    }

    /// The turn writing the buffer at INDEX, if any.
    pub(crate) fn claim_holder(&mut self, index: usize) -> Option<TurnId> {
        let buffer = self.claim_id(index)?;
        self.turn_claims.claims.holder(ClaimKey::Buffer(buffer))
    }

    /// The waiting turns handed a claim since the last look, each with it:
    /// the host resumes each with `Woke::Claimed`, in this order.
    pub fn take_handed_turns(&mut self) -> Vec<(TurnId, ClaimKey)> {
        std::mem::take(&mut self.turn_claims.handed)
    }
}

/// A primitive's refused claim of BUFFER (`Fault::Claim`) as its step: park
/// on the buffer, then call TARGET with ARGS again, on the buffer WRITTEN.
/// An indirect buffer retries on itself but waits on its base's claim.
pub(crate) fn park_for_claim(buffer: u64, written: u64, target: Value, args: &[Value]) -> Step {
    let mut saved = Vec::with_capacity(args.len() + 3);
    saved.extend([Value::expect_fixnum(buffer), Value::expect_fixnum(written), target]);
    saved.extend_from_slice(args);
    Step::Park { wait: Box::new(crate::quit::WaitRecord::claim(ClaimKey::Buffer(BufferId(buffer)))), then: claimed, saved }
}

/// A load claim retries in the existing loader activation. The last
/// register records a resolved file id, or nil for a feature claim.
pub(crate) fn park_for_load(key: ClaimKey, mut saved: Vec<Value>) -> Step {
    let file = match key {
        ClaimKey::File(file) => {
            let Some(id) = i64::try_from(file).ok().and_then(|n| Value::integer(n).ok()) else { unreachable!("file index fits a fixnum") };
            id
        }
        ClaimKey::Feature(_) => Value::NIL,
        ClaimKey::Buffer(_) | ClaimKey::Output { .. } => unreachable!("a loader waits for a feature or a file"),
    };
    saved.push(file);
    Step::Park { wait: Box::new(crate::quit::WaitRecord::claim(key)), then: load_ready, saved }
}

fn load_ready(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    let file = saved.last().and_then(|v| v.integer_value()).and_then(|n| usize::try_from(n).ok());
    let vm = cx.vm_mut();
    if vm.poll_quit().is_err() {
        vm.turn_claims.abandon_wait();
        if let Some(id) = file {
            vm.turn_claims.release(ClaimKey::File(id));
        } else if let Some(slot) = vm.feature_slot(saved[0]) {
            vm.turn_claims.release(ClaimKey::Feature(slot));
        }
        return Err(Fault::Escape);
    }
    if let Some(file) = file && vm.turn_claims.take_cycle() {
        return Err(vm.file_cycle(file));
    }
    Ok(Step::RetryLoad)
}

/// The claim is the turn's, or a C-g quits it: the primitive runs again,
/// unless the buffer it wrote was killed while it waited. Then it signals,
/// as writing a killed buffer does: the retry never lands in another.
fn claimed(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    let [buffer, written, target, args @ ..] = saved else { unreachable!("park_for_claim registers") };
    let id = |v: Value| v.integer_value().and_then(|n| u64::try_from(n).ok());
    let vm = cx.vm_mut();
    // A timer that borrows the turn queued in its place, but keeps nothing:
    // however this activation ends, the next turn in line has the buffer.
    if vm.marked(crate::Known::RomacsTimerBorrows) && let Some(base) = id(*buffer) {
        vm.hold_output(ClaimKey::Buffer(BufferId(base)));
    }
    if vm.poll_quit().is_err() {
        vm.turn_claims.abandon_wait();
        if let Some(base) = id(*buffer) {
            vm.turn_claims.release(ClaimKey::Buffer(BufferId(base)));
        }
        return Err(Fault::Escape);
    }
    if !id(*written).is_some_and(|written| vm.buffer_with_id_live(written)) {
        return Err(Fault::Error("Selecting deleted buffer".into()));
    }
    Ok(Step::Call { f: *target, args: args.to_vec(), then: crate::prim::prims::RETURNED, saved: Vec::new() })
}

#[cfg(test)]
mod tests {
    use super::{BufferId, ClaimKey, TurnClaims, TurnId};

    #[test]
    fn inspect_reports_parked_writers_through_fifo_handoff() {
        let _turn = crate::inspect::tests::inspection();
        let mut vm = crate::Vm::new();
        let inspect = |vm: &mut crate::Vm| {
            crate::host::inspect_request();
            vm.inspect_answer_in_wait(std::time::Instant::now());
            assert!(!crate::host::inspect_pending());
            let answer = crate::host::inspect_answer().unwrap();
            serde_json::from_str::<serde_json::Value>(&answer).unwrap()["claim_waits"].clone()
        };
        let key = ClaimKey::Buffer(BufferId(42));
        vm.turn_claims.park(TurnId(1), Some(BufferId(42)));
        for id in (2..=18).rev() {
            assert!(vm.turn_claims.enqueue(key, TurnId(id)));
        }
        let waits = inspect(&mut vm);
        assert_eq!(waits["truncated"], true);
        assert_eq!(waits["edges"].as_array().unwrap().len(), 16);
        assert_eq!(waits["edges"][0], serde_json::json!({"waiter":2, "key":{"buffer":42}, "holder":1}));
        vm.turn_claims.end(TurnId(1));
        assert_eq!(vm.take_handed_turns(), [(TurnId(18), key)]);
        let waits = inspect(&mut vm);
        assert_eq!(waits["truncated"], false);
        assert_eq!(waits["edges"][15], serde_json::json!({"waiter":17, "key":{"buffer":42}, "holder":18}));
        for id in (2..=18).rev() { vm.turn_claims.end(TurnId(id)); }
        assert!(inspect(&mut vm).is_null());

        let keys = [ClaimKey::Feature(7), ClaimKey::File(8), ClaimKey::Output { device: 9, inode: 10 }];
        for (key, waiter) in keys.into_iter().zip(20..=22) {
            assert!(vm.turn_claims.claims.grant(key, TurnId(19)));
            assert!(vm.turn_claims.enqueue(key, TurnId(waiter)));
        }
        assert_eq!(inspect(&mut vm)["edges"], serde_json::json!([
            {"waiter":20, "holder":19, "key":{"feature":7}},
            {"waiter":21, "holder":19, "key":{"file":8}},
            {"waiter":22, "holder":19, "key":{"output":{"device":9, "inode":10}}}
        ]));
    }

    /// A write that borrows its turn leaves a free buffer free, and waits in
    /// line for a held one: before who asked later, after who asked first.
    #[test]
    fn a_borrowed_write_holds_nothing_and_keeps_its_place() {
        let (buffer, key) = (BufferId(7), ClaimKey::Buffer(BufferId(7)));
        let [command, typed, later] = [1, 2, 3].map(TurnId);
        let mut claims = TurnClaims::default();
        let write = |claims: &mut TurnClaims, turn, borrows| {
            claims.set_running(Some(turn));
            claims.takes(buffer, turn, borrows) || !claims.enqueue(key, turn)
        };
        assert!(write(&mut claims, command, true));
        assert!(write(&mut claims, typed, false), "the borrowed write held nothing");
        assert!(!write(&mut claims, command, true), "a held buffer is waited for");
        assert!(!write(&mut claims, later, false));
        claims.end(typed);
        claims.end(command);
        assert_eq!(claims.handed, [(command, key), (later, key)]);
    }

    /// A callback lets go of what it claimed itself, at once or in line, as
    /// it ends: its caller's claims, an outer callback's and those of a
    /// callback another turn runs stay theirs.
    #[test]
    fn a_callback_releases_only_its_own_claims() {
        let [caller_s, outer_s, inner_s, queued_s, peer_s, owner_s] = [1, 2, 3, 4, 5, 6].map(BufferId);
        let [command, peer] = [1, 2].map(TurnId);
        let mut claims = TurnClaims::default();
        let held = |claims: &TurnClaims| [caller_s, outer_s, inner_s, queued_s, peer_s, owner_s]
            .map(|buffer| claims.claims.holder(ClaimKey::Buffer(buffer)).map_or(0, |turn| turn.0));
        claims.set_running(Some(command));
        assert!(claims.takes(caller_s, command, false));
        assert!(claims.enter_callback());
        assert!(claims.takes(outer_s, command, false) && claims.takes(owner_s, command, false));
        assert!(claims.enter_callback());
        for buffer in [caller_s, outer_s, inner_s] { assert!(claims.takes(buffer, command, false)); }
        // The inner one waits, and a peer begins a callback, which outlasts
        // both.
        claims.park(command, Some(owner_s));
        claims.set_running(Some(peer));
        assert!(claims.takes(queued_s, peer, false) && claims.enter_callback() && claims.takes(peer_s, peer, false));
        claims.set_running(Some(command));
        assert!(!claims.takes(queued_s, command, false) && claims.enqueue(ClaimKey::Buffer(queued_s), command));
        claims.set_running(Some(peer));
        claims.release(ClaimKey::Buffer(queued_s));
        claims.set_running(Some(command));
        assert_eq!(held(&claims), [1, 1, 1, 1, 2, 1]);
        claims.leave_callback(Some(owner_s));
        assert_eq!(held(&claims), [1, 1, 0, 0, 2, 1], "the inner callback's, one handed to it in line");
        claims.leave_callback(Some(owner_s));
        assert_eq!(held(&claims), [1, 0, 0, 0, 2, 1], "the outer callback's");
        claims.leave_callback(Some(owner_s));
        assert_eq!(held(&claims), [1, 0, 0, 0, 2, 1], "the command runs none");
    }

    /// The waiting command's own buffer stays the command's when a callback
    /// queued for it behind a peer: what is typed there waits for the command.
    #[test]
    fn the_command_keeps_its_own_buffer_a_callback_waited_for() {
        let mut vm = crate::Vm::new();
        let buffer = vm.eval_source_raw("(get-buffer-create \"own\")").unwrap();
        let own = vm.buffer_claim(buffer).unwrap();
        let (key, [command, peer]) = (ClaimKey::Buffer(own), [1, 2].map(TurnId));
        vm.note_command_owner(buffer);
        vm.turn_claims.set_running(Some(peer));
        assert!(vm.turn_claims.takes(own, peer, false));
        vm.turn_claims.set_running(Some(command));
        assert!(vm.turn_claims.enter_callback() && vm.turn_claims.enqueue(key, command));
        vm.turn_claims.park(command, Some(own));
        vm.turn_claims.end(peer);
        vm.turn_claims.set_running(Some(command));
        assert_eq!(vm.turn_claims.claims.holder(key), Some(command));
        vm.release_hold(crate::repr::Hold::Callback, crate::Value::NIL, crate::Value::NIL).unwrap();
        assert_eq!(vm.turn_claims.claims.holder(key), Some(command));
    }
}
