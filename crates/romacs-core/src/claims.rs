//! Buffer, feature and file claims: one holder per key, the others queued in
//! the order they asked (`CORE-SEAM.md` §3, step 4).

use std::collections::btree_map::{Entry, OccupiedEntry};
use std::collections::{BTreeMap, BTreeSet, VecDeque};

use crate::turn::{BufferId, Busy, ClaimKey, TurnId};

const MIN_KEY: ClaimKey = ClaimKey::Buffer(BufferId(0));

fn next_for_turn(index: &BTreeSet<(TurnId, ClaimKey)>, turn: TurnId) -> Option<(TurnId, ClaimKey)> {
    // MIN_KEY must sort first in `ClaimKey`'s derived `Ord`.
    const _: fn(ClaimKey) = |key| match key {
        ClaimKey::Buffer(_)
        | ClaimKey::Feature(_)
        | ClaimKey::File(_)
        | ClaimKey::Output { .. } => {}
    };
    if index.is_empty() {
        return None;
    }
    index
        .range((turn, MIN_KEY)..)
        .next()
        .copied()
        .filter(|&(t, _)| t == turn)
}

/// How a refused claim left its turn (`Claims::queue`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Queued {
    /// In line for the key.
    Waits,
    /// In line, and this younger turn, in a ring of waits with it, is out of
    /// the line for the key: it must be woken to fail its write.
    Breaks(TurnId, ClaimKey),
    /// Not in line: the turn is the youngest of a ring its wait would close.
    Refused,
}

/// The holder of each claim and the turns queued behind it.
#[derive(Debug, Default)]
#[cfg_attr(test, derive(Clone, PartialEq, Eq, PartialOrd, Ord))]
pub struct Claims {
    held: BTreeMap<ClaimKey, Claim>,
    held_by: BTreeSet<(TurnId, ClaimKey)>,
    waiting_on: BTreeSet<(TurnId, ClaimKey)>,
}

#[derive(Debug)]
#[cfg_attr(test, derive(Clone, PartialEq, Eq, PartialOrd, Ord))]
struct Claim {
    holder: TurnId,
    queued: VecDeque<TurnId>,
}

fn hand_on_entry(
    waiting_on: &mut BTreeSet<(TurnId, ClaimKey)>,
    held_by: &mut BTreeSet<(TurnId, ClaimKey)>,
    mut slot: OccupiedEntry<'_, ClaimKey, Claim>,
) -> Option<TurnId> {
    let key = *slot.key();
    let Some(next) = slot.get_mut().hand_on() else {
        slot.remove();
        return None;
    };
    waiting_on.remove(&(next, key));
    held_by.insert((next, key));
    Some(next)
}

impl Claims {
    /// Claim KEY for TURN: granted when free or already TURN's.
    ///
    /// # Errors
    /// [`Busy`] with the holder, TURN queued once behind it.
    pub(crate) fn claim(&mut self, key: ClaimKey, turn: TurnId) -> Result<(), Busy> {
        match self.held.entry(key) {
            Entry::Vacant(slot) => {
                slot.insert(Claim {
                    holder: turn,
                    queued: VecDeque::new(),
                });
                self.held_by.insert((turn, key));
                Ok(())
            }
            Entry::Occupied(mut slot) => {
                let claim = slot.get_mut();
                if claim.holder == turn {
                    return Ok(());
                }
                if self.waiting_on.insert((turn, key)) {
                    claim.queued.push_back(turn);
                }
                Err(Busy {
                    holder: claim.holder,
                })
            }
        }
    }

    /// Claim KEY for TURN only when it is free or already TURN's: a
    /// refusal queues nothing, for a write that goes on regardless or a
    /// claim a turn need not wait for.
    pub fn grant(&mut self, key: ClaimKey, turn: TurnId) -> bool {
        match self.held.entry(key) {
            Entry::Vacant(slot) => {
                slot.insert(Claim {
                    holder: turn,
                    queued: VecDeque::new(),
                });
                self.held_by.insert((turn, key));
                true
            }
            Entry::Occupied(slot) => slot.get().holder == turn,
        }
    }

    /// Only files being loaded, independent of the number of buffers
    /// claimed or libraries loaded previously.
    pub fn loading_files(&self) -> impl Iterator<Item = (usize, TurnId)> + '_ {
        self.held.range(ClaimKey::File(0)..=ClaimKey::File(usize::MAX)).filter_map(|(key, claim)| {
            if let ClaimKey::File(id) = key { Some((*id, claim.holder)) } else { None }
        })
    }

    /// Output keys sort last. No path lookup is needed on ordinary saves
    /// until a writer actually parks on a pipe.
    #[must_use]
    pub fn has_outputs(&self) -> bool {
        matches!(self.held.last_key_value(), Some((ClaimKey::Output { .. }, _)))
    }

    /// Whether no key is claimed.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.held.is_empty()
    }

    /// The turn writing KEY, if any.
    #[must_use]
    pub fn holder(&self, key: ClaimKey) -> Option<TurnId> {
        self.held.get(&key).map(|claim| claim.holder)
    }

    /// Release what TURN holds, each key handed to its first queued turn.
    /// Gives the (key, turn) pairs handed on, to resume in that order.
    pub fn release(&mut self, turn: TurnId) -> Vec<(ClaimKey, TurnId)> {
        self.withdraw(turn);
        let mut handed = Vec::new();
        while let Some(entry @ (_, key)) = next_for_turn(&self.held_by, turn) {
            self.held_by.remove(&entry);
            if let Entry::Occupied(slot) = self.held.entry(key)
                && let Some(next) = hand_on_entry(&mut self.waiting_on, &mut self.held_by, slot)
            {
                handed.push((key, next));
            }
        }
        handed
    }

    /// The smallest key TURN is queued for and the turn holding it, if TURN waits.
    fn waits_for(&self, turn: TurnId) -> Option<(ClaimKey, TurnId)> {
        let (_, key) = next_for_turn(&self.waiting_on, turn)?;
        self.held.get(&key).map(|claim| (key, claim.holder))
    }

    /// The turns that wait on each other through TURN's wait, if it closes
    /// a cycle: TURN first, then each holder it waits for in turn, each
    /// with the key it is queued for.
    #[must_use]
    pub(crate) fn cycle(&self, turn: TurnId) -> Option<Vec<(TurnId, ClaimKey)>> {
        let (first_key, first_holder) = self.waits_for(turn)?;
        if first_holder == turn {
            return Some(vec![(turn, first_key)]);
        }
        let mut at = first_holder;
        let mut chain = Vec::new();
        let mut seen = BTreeSet::new();
        while let Some((key, holder)) = self.waits_for(at) {
            if !seen.insert(at) {
                return None;
            }
            if chain.is_empty() {
                chain.push((turn, first_key));
            }
            chain.push((at, key));
            if holder == turn {
                return Some(chain);
            }
            at = holder;
        }
        None
    }

    /// Queue TURN for KEY, another's, without a ring of turns that wait on
    /// each other: the youngest of one the wait would close leaves the line.
    pub fn queue(&mut self, key: ClaimKey, turn: TurnId) -> Queued {
        let _ = self.claim(key, turn);
        let Some(&(youngest, wanted)) = self.cycle(turn).as_ref().and_then(|ring| ring.iter().max_by_key(|(turn, _)| *turn)) else {
            return Queued::Waits;
        };
        self.withdraw(youngest);
        if youngest == turn { Queued::Refused } else { Queued::Breaks(youngest, wanted) }
    }

    /// Take TURN out of the queues it waits in.
    pub fn withdraw(&mut self, turn: TurnId) {
        while let Some(entry @ (_, key)) = next_for_turn(&self.waiting_on, turn) {
            self.waiting_on.remove(&entry);
            if let Some(claim) = self.held.get_mut(&key) {
                claim.queued.retain(|&queued| queued != turn);
            }
        }
    }

    /// Release KEY alone when TURN holds it, before the turn ends: the
    /// turn it is handed to, if one was queued.
    pub fn release_key(&mut self, key: ClaimKey, turn: TurnId) -> Option<TurnId> {
        let Entry::Occupied(slot) = self.held.entry(key) else {
            return None;
        };
        if slot.get().holder != turn {
            return None;
        }
        self.held_by.remove(&(turn, key));
        hand_on_entry(&mut self.waiting_on, &mut self.held_by, slot)
    }
}

impl Claim {
    /// The first queued turn made the holder, if any.
    fn hand_on(&mut self) -> Option<TurnId> {
        let next = self.queued.pop_front()?;
        self.holder = next;
        Some(next)
    }
}

#[cfg(test)]
mod model;
#[cfg(test)]
mod tests;
