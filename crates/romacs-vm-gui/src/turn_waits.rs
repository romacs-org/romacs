//! Command turns parked at their waits (`Vm::run_command_turn`): the host
//! keeps what each waits on, waits on them with its own input, and resumes
//! whichever is ready, in any order.
use std::collections::BTreeMap;
use std::os::fd::RawFd;
use std::time::Instant;

use romacs_core::{ClaimKey, TurnId, Wait, Woke};

#[derive(Default)]
pub struct TurnWaits {
    next: u64,
    waits: BTreeMap<TurnId, Wait>,
    /// The waiting turns that are not commands (timers): resumed as Lisp
    /// turns, with no command's end.
    lisp: std::collections::BTreeSet<TurnId>,
}

impl TurnWaits {
    /// Once the frame is gone there can be no suffix. Unwind the reader
    /// at the next turn boundary, even if the frame vanished from Lisp.
    pub fn closed_prefixes(vm: &romacs_vm::Vm) -> impl Iterator<Item = TurnId> + '_ {
        vm.parked_prefixes().filter_map(move |(id, root)| vm.root_size(root).is_none().then_some(id))
    }

    /// The next key is already at the front of the host queue. Its
    /// command resumes from an empty poll without waiting for a deadline.
    pub fn take_prefix(&mut self, id: TurnId) -> Woke {
        let wait = self.waits.remove(&id);
        debug_assert!(matches!(wait, Some(Wait::Poll { fds, deadline: None }) if fds.is_empty()));
        Woke::Polled(Vec::new())
    }

    /// Finish the ready pass with the prompt. Its reader may block waiting
    /// for the next key, so all peers already due must have run first.
    pub fn take_turns(&mut self, vm: &mut romacs_vm::Vm, now: Instant) -> Vec<(TurnId, Woke)> {
        let mut quits = vm.take_turn_quits();
        if !self.is_empty() { quits.extend(Self::closed_prefixes(vm)); }
        let mut ready = self.take_ready(now, &quits, &vm.take_handed_turns());
        if let Some(reader) = vm.parked_prompt()
            && let Some(at) = ready.iter().position(|&(id, _)| id == reader) {
            ready[at..].rotate_left(1);
        }
        ready
    }

    /// A fresh id for the next command's turn.
    pub fn next_id(&mut self) -> TurnId {
        self.next += 1;
        TurnId(self.next)
    }

    /// Turn ID parked at WAIT.
    pub fn park(&mut self, id: TurnId, wait: Wait) {
        self.waits.insert(id, wait);
    }

    /// Turn ID, not a command, parked at WAIT.
    pub fn park_lisp(&mut self, id: TurnId, wait: Wait) {
        self.lisp.insert(id);
        self.park(id, wait);
    }

    /// Whether ID, taken out ready, is a Lisp turn rather than a command.
    pub fn take_lisp(&mut self, id: TurnId) -> bool {
        self.lisp.remove(&id)
    }

    /// Whether turn ID is parked.
    #[must_use]
    pub fn holds(&self, id: TurnId) -> bool { self.waits.contains_key(&id) }

    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.waits.is_empty()
    }

    /// One poll entry per descriptor, even when several commands wait
    /// on the same process. Each must see the same sample before any reads.
    #[must_use]
    pub fn fds(&self) -> Vec<(RawFd, i16)> {
        let mut masks = BTreeMap::new();
        for wait in self.waits.values() {
            if let Wait::Poll { fds, .. } = wait {
                for &(fd, mask) in fds { *masks.entry(fd).or_default() |= mask; }
            }
        }
        masks.into_iter().collect()
    }

    fn poll(&self) -> BTreeMap<RawFd, i16> {
        let fds = self.fds();
        if fds.is_empty() { return BTreeMap::new(); }
        let events = romacs_vm::poll_now(&fds).unwrap_or_else(|_| vec![libc::POLLERR; fds.len()]);
        fds.into_iter().map(|(fd, _)| fd).zip(events).collect()
    }

    /// Has a wait become ready since the top of the pass? Leave its
    /// events for `take_ready`. The VM owns quits and claim handoffs.
    #[must_use]
    pub fn poll_ready(&self) -> bool {
        self.deadline().is_some_and(|at| at <= Instant::now())
            || self.poll().values().any(|&events| events != 0)
    }

    /// The earliest deadline among the waits.
    #[must_use]
    pub fn deadline(&self) -> Option<Instant> {
        self.waits.values().filter_map(wait_deadline).min()
    }

    /// The turns ready at NOW, taken out with what woke each: QUITS (C-g
    /// in their buffers) first, then those HANDED the resource they wait for,
    /// in that order, then each whose descriptors have events or whose
    /// deadline has passed. A handed turn waiting on no such claim is a
    /// stale handoff, and ignored.
    pub fn take_ready(&mut self, now: Instant, quits: &[TurnId], handed: &[(TurnId, ClaimKey)]) -> Vec<(TurnId, Woke)> {
        let mut ready: Vec<_> = self.waits.extract_if(.., |id, _| quits.contains(id))
            .map(|(id, _)| (id, Woke::Quit)).collect();
        for &(id, key) in handed {
            if let Some(Wait::Claim(expected) | Wait::ClaimUntil { key: expected, .. }) = self.waits.get(&id)
                && *expected == key {
                self.waits.remove(&id);
                ready.push((id, Woke::Claimed(key)));
            }
        }
        let sample = self.poll();
        self.waits.retain(|&id, wait| {
            let Some(woke) = wake_at(wait, now, &sample) else { return true };
            ready.push((id, woke));
            false
        });
        ready
    }
}

fn wait_deadline(wait: &Wait) -> Option<Instant> {
    match wait {
        Wait::Poll { deadline, .. } => *deadline,
        Wait::ClaimUntil { deadline, .. } => Some(*deadline),
        Wait::Claim(_) => None,
    }
}

fn wake_at(wait: &Wait, now: Instant, sample: &BTreeMap<RawFd, i16>) -> Option<Woke> {
    let due = wait_deadline(wait).is_some_and(|deadline| deadline <= now);
    let fds = match wait {
        Wait::Poll { fds, .. } => fds,
        Wait::Claim(_) => return None,
        Wait::ClaimUntil { .. } => return due.then_some(Woke::ClaimDeadline),
    };
    let always = libc::POLLERR | libc::POLLHUP | libc::POLLNVAL;
    let events: Vec<_> = fds.iter().map(|(fd, mask)| sample[fd] & (mask | always)).collect();
    (due || events.iter().any(|&event| event != 0)).then_some(Woke::Polled(events))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn shared_process_readiness_reaches_each_turn_in_its_own_descriptor_order() {
        use std::io::Write;
        use std::os::fd::AsRawFd;
        use std::os::unix::net::UnixStream;
        let (reader, mut writer) = UnixStream::pair().unwrap();
        let fd = reader.as_raw_fd();
        let mut waits = TurnWaits::default();
        let (a, b) = (waits.next_id(), waits.next_id());
        let read = (fd, libc::POLLIN);
        let write = (fd, libc::POLLOUT);
        waits.park(a, Wait::Poll { fds: vec![read], deadline: None });
        assert!(!waits.poll_ready());
        waits.park(b, Wait::Poll { fds: vec![write, read], deadline: None });
        assert_eq!(waits.fds(), vec![(fd, libc::POLLIN | libc::POLLOUT)]);
        assert_eq!(waits.take_ready(Instant::now(), &[], &[]), vec![(b, Woke::Polled(vec![libc::POLLOUT, 0]))]);
        waits.park(b, Wait::Poll { fds: vec![write, read], deadline: None });
        writer.write_all(b"x").unwrap();
        assert!(waits.poll_ready());
        assert_eq!(waits.take_ready(Instant::now(), &[], &[]), vec![
            (a, Woke::Polled(vec![libc::POLLIN])),
            (b, Woke::Polled(vec![libc::POLLOUT, libc::POLLIN])),
        ]);
    }

    #[test]
    fn a_claim_wakes_only_the_turn_waiting_for_that_buffer_in_handed_order() {
        let mut waits = TurnWaits::default();
        let now = Instant::now();
        let (poll, earlier, later) = (waits.next_id(), waits.next_id(), waits.next_id());
        let (buffer, feature) = (ClaimKey::Buffer(romacs_core::BufferId(7)), ClaimKey::Feature(7));
        waits.park(poll, Wait::Poll { fds: Vec::new(), deadline: None });
        waits.park(earlier, Wait::Claim(buffer));
        waits.park(later, Wait::Claim(buffer));
        let handed = [(later, buffer), (earlier, ClaimKey::Buffer(romacs_core::BufferId(8))), (earlier, feature), (poll, buffer)];
        assert_eq!(waits.take_ready(now, &[], &handed), vec![(later, Woke::Claimed(buffer))],
            "a stale handoff and a poll's turn stay");
        assert_eq!(waits.take_ready(now, &[earlier], &[]), vec![(earlier, Woke::Quit)]);
        assert_eq!(waits.take_ready(now, &[poll], &[]), vec![(poll, Woke::Quit)]);
        assert!(waits.is_empty());
    }

    #[test]
    fn a_poll_keeps_its_masked_events_at_the_deadline() {
        let deadline = Instant::now();
        let wait = Wait::Poll { fds: vec![(3, libc::POLLIN)], deadline: Some(deadline) };
        let sample = BTreeMap::from([(3, libc::POLLIN | libc::POLLOUT)]);
        assert_eq!(wake_at(&wait, deadline, &sample), Some(Woke::Polled(vec![libc::POLLIN])));
    }

    #[test]
    fn simultaneous_wakes_keep_handoff_order_and_take_each_turn_once() {
        let mut waits = TurnWaits::default();
        let (poll, first, second, quit) = (waits.next_id(), waits.next_id(), waits.next_id(), waits.next_id());
        let key = ClaimKey::Feature(7);
        let other = ClaimKey::File(7);
        let now = Instant::now();
        let deadline = now + Duration::from_nanos(1);
        waits.park(poll, Wait::Poll { fds: vec![], deadline: Some(deadline) });
        waits.park(first, Wait::ClaimUntil { key, deadline });
        waits.park(second, Wait::ClaimUntil { key: other, deadline });
        waits.park(quit, Wait::Poll { fds: vec![], deadline: Some(deadline) });
        assert!(waits.take_ready(now, &[], &[]).is_empty());
        let handed = [(first, other), (second, other), (first, key), (second, other)];
        assert_eq!(waits.take_ready(deadline, &[quit], &handed), vec![
            (quit, Woke::Quit), (second, Woke::Claimed(other)), (first, Woke::Claimed(key)),
            (poll, Woke::Polled(vec![])),
        ]);
        assert!(waits.is_empty());
    }

    #[test]
    fn a_claim_budget_wakes_without_release_and_only_once() {
        let mut waits = TurnWaits::default();
        let (waiting, granted, quit, later) = (waits.next_id(), waits.next_id(), waits.next_id(), waits.next_id());
        let key = ClaimKey::Feature(7);
        let now = Instant::now();
        let deadline = now + Duration::from_secs(1);
        for id in [waiting, granted, quit] {
            waits.park(id, Wait::ClaimUntil { key, deadline });
        }
        let end = deadline + Duration::from_secs(1);
        waits.park(later, Wait::Poll { fds: vec![], deadline: Some(end) });
        assert_eq!(waits.deadline(), Some(deadline));
        assert!(waits.take_ready(now, &[], &[]).is_empty());
        let handed = [(waiting, ClaimKey::File(7)), (granted, key), (quit, key)];
        assert_eq!(waits.take_ready(deadline, &[quit], &handed), vec![
            (quit, Woke::Quit), (granted, Woke::Claimed(key)), (waiting, Woke::ClaimDeadline),
        ]);
        assert_eq!(waits.deadline(), Some(end));
        assert!(waits.take_ready(deadline, &[], &[(waiting, key)]).is_empty());
    }

    #[test]
    fn a_turn_is_ready_at_its_deadline_or_quit_and_taken_once() {
        let mut waits = TurnWaits::default();
        let now = Instant::now();
        let (a, b, c) = (waits.next_id(), waits.next_id(), waits.next_id());
        waits.park(a, Wait::Poll { fds: Vec::new(), deadline: Some(now) });
        waits.park(b, Wait::Poll { fds: Vec::new(), deadline: Some(now + Duration::from_mins(1)) });
        waits.park(c, Wait::Poll { fds: Vec::new(), deadline: None });
        assert_eq!(waits.deadline(), Some(now));
        assert_eq!(waits.take_ready(now, &[c], &[]), vec![(c, Woke::Quit), (a, Woke::Polled(Vec::new()))]);
        assert!(waits.take_ready(now, &[c], &[]).is_empty(), "each is taken once");
        assert_eq!(waits.take_ready(now + Duration::from_mins(1), &[], &[]), vec![(b, Woke::Polled(Vec::new()))]);
        assert!(waits.is_empty());
    }
}
