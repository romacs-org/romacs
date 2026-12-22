//! The compiled program: a flat instruction list, its character classes,
//! what each instruction can start with, and the states a search records.

use super::one_char::{Class, Fold, first_word, literal_first};
use super::search::starts::{ByteScan, StartAnchor};
use super::subject::Assertion;
use super::syntax_lead::SyntaxLead;

/// How a one-character loop leaves its run.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Mode {
    Greedy,
    Lazy,
    /// Greedy, and only the longest run can match what follows.
    Possessive,
}

/// While compiling, a target is a displacement from its own instruction, so
/// inserting before an atom moves the atom whole. [`finish`] makes them
/// indices.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Inst {
    /// Bytes `at..at + len` of the literal pool, stored case-folded.
    Lit { at: u32, len: u32 },
    One(u32),
    /// `max` 0 is unbounded.
    Run { class: u32, min: u16, max: u16, mode: Mode },
    Split { first: u32, second: u32 },
    Jump(u32),
    /// The program's first instruction but for `Save`s, which a loop comes
    /// back to. An earlier arrival at the same position has failed.
    Arrive,
    Save(u32),
    /// Leave the loop if its body was already entered at this position.
    Check { slot: u32, exit: u32 },
    /// The loop's body is entered here.
    Open(u32),
    Zero(u32),
    /// Fewer than `min` iterations: another is due.
    Need { slot: u32, min: u16, body: u32 },
    Full { slot: u32, max: u16, exit: u32 },
    /// Count up to `limit` and no further.
    Inc { slot: u32, limit: u16 },
    Assert(Assertion),
    Backref(u8),
    Match,
    Fail,
}

/// Bytes that can begin a match of the rest of the program. All bytes from
/// 0x80 up share one answer: what they mean depends on the text's encoding.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct First(pub(crate) [u64; 4]);

impl First {
    pub(crate) const ALL: Self = Self([u64::MAX; 4]);

    pub(crate) fn new(ascii: u128, high: bool) -> Self {
        let rest = if high { u64::MAX } else { 0 };
        Self([first_word(ascii), first_word(ascii >> 64), rest, rest])
    }

    #[inline]
    pub(crate) fn has(&self, byte: u8) -> bool {
        (self.0[usize::from(byte >> 6)] >> (byte & 63)) & 1 != 0
    }

    pub(crate) fn ascii(&self) -> u128 {
        u128::from(self.0[0]) | u128::from(self.0[1]) << 64
    }

    fn zip(self, other: Self, f: impl Fn(u64, u64) -> u64) -> Self {
        Self(std::array::from_fn(|i| f(self.0[i], other.0[i])))
    }

    pub(super) fn or(self, other: Self) -> Self {
        self.zip(other, |a, b| a | b)
    }

    fn and(self, other: Self) -> Self {
        self.zip(other, |a, b| a & b)
    }
}

/// The states of one instruction in the record: `base` plus the counts of
/// the counted loops around it.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Node {
    pub(crate) base: u32,
    pub(crate) counters: (u32, u32),
}

/// No record is kept for this instruction.
pub(crate) const NO_NODE: u32 = u32::MAX;
/// States one instruction may have: the product of the counts around it.
const MAX_STATES: usize = 4096;
/// States a program may have, one word each in a block of the record.
/// Instructions past it are tried without a record.
const MAX_ALL_STATES: usize = 1 << 17;
/// Passes over a program for its first bytes. Each settles one more level
/// of nested loops.
const MAX_PASSES: usize = 32;

#[derive(Clone)]
#[expect(clippy::struct_excessive_bools, reason = "each is one independent fact about the pattern")]
pub(crate) struct Program {
    pub(crate) insts: Vec<Inst>,
    pub(crate) pool: Vec<u8>,
    pub(crate) classes: Vec<Class>,
    pub(crate) first: Vec<First>,
    /// Arrivals at each instruction, for those more than one path reaches.
    pub(crate) nodes: Vec<Node>,
    /// Positions passed by each unbounded one-character loop.
    pub(crate) stars: Vec<Node>,
    pub(crate) counters: Vec<(u32, u32)>,
    pub(crate) states: usize,
    /// Instructions, a bounded one-character loop counted once per character.
    pub(crate) size: usize,
    /// Some loop can iterate without consuming, so an instruction can be
    /// reached again before its first visit has failed.
    pub(crate) reentrant: bool,
    pub(crate) backrefs: bool,
    /// The unbounded one-character loop every match begins with.
    pub(crate) leading_run: Option<usize>,
    pub(crate) posix: bool,
    pub(crate) groups: usize,
    pub(crate) slots: usize,
    /// Some match may be empty.
    pub(crate) nullable: bool,
    /// The host's syntax or category table may be asked. An atom a zero
    /// interval removes still counts.
    pub(crate) reads_lookup: bool,
    /// What a search looks for before it tries a match.
    pub(crate) anchor: StartAnchor,
    pub(crate) scan: Option<ByteScan>,
    pub(crate) lead: Option<SyntaxLead>,
}

/// What the parser hands over, targets still relative.
pub(super) struct Draft {
    pub(super) insts: Vec<Inst>,
    pub(super) pool: Vec<u8>,
    pub(super) classes: Vec<Class>,
    pub(super) groups: usize,
    pub(super) slots: usize,
    pub(super) posix: bool,
    pub(super) nullable: bool,
    pub(super) reads_lookup: bool,
}

impl Inst {
    fn target(&mut self) -> [Option<&mut u32>; 2] {
        match self {
            Self::Split { first, second } => [Some(first), Some(second)],
            Self::Jump(to)
            | Self::Check { exit: to, .. }
            | Self::Need { body: to, .. }
            | Self::Full { exit: to, .. } => [Some(to), None],
            _ => [None, None],
        }
    }

    pub(super) fn successors(mut self, pc: usize) -> impl Iterator<Item = usize> {
        let falls = !matches!(self, Self::Split { .. } | Self::Jump(_) | Self::Match | Self::Fail);
        let to = self.target().map(|t| t.map(|t| *t as usize));
        falls.then_some(pc + 1).into_iter().chain(to.into_iter().flatten())
    }
}

/// N instructions, classes, slots or literal bytes of one program.
pub(super) fn index(n: usize) -> u32 {
    u32::try_from(n).expect("a pattern is far shorter than 2^32 bytes")
}

/// Turn displacements into indices, then follow jumps to jumps.
fn resolve(insts: &mut [Inst]) {
    for (pc, inst) in insts.iter_mut().enumerate() {
        for to in inst.target().into_iter().flatten() {
            *to = to.wrapping_add(index(pc));
        }
    }
    // Backwards, so a chain of alternation exits is already short.
    for pc in (0..insts.len()).rev() {
        let mut inst = insts[pc];
        for to in inst.target().into_iter().flatten() {
            if let Inst::Jump(next) = insts[*to as usize] && *to as usize != pc {
                *to = next;
            }
        }
        insts[pc] = inst;
    }
}

fn in_degrees(insts: &[Inst]) -> Vec<u32> {
    let mut degree = vec![0u32; insts.len()];
    degree[0] = 1;
    for (pc, inst) in insts.iter().enumerate() {
        for next in inst.successors(pc) {
            degree[next] += 1;
        }
    }
    degree
}

/// Join adjacent literals no jump lands between.
fn join_literals(insts: Vec<Inst>) -> Vec<Inst> {
    let mut landed = vec![false; insts.len()];
    for inst in &insts {
        for to in { *inst }.target().into_iter().flatten() {
            landed[*to as usize] = true;
        }
    }
    let mut moved = Vec::with_capacity(insts.len());
    let mut out: Vec<Inst> = Vec::with_capacity(insts.len());
    for (pc, inst) in insts.into_iter().enumerate() {
        if let Inst::Lit { at, len } = inst
            && !landed[pc]
            && let Some(Inst::Lit { at: start, len: before }) = out.last_mut()
            && *start + *before == at
        {
            *before += len;
            moved.push(index(out.len() - 1));
            continue;
        }
        moved.push(index(out.len()));
        out.push(inst);
    }
    for inst in &mut out {
        for to in inst.target().into_iter().flatten() {
            *to = moved[*to as usize];
        }
    }
    out
}

fn first_sets(draft: &Draft, fold: Option<&Fold<'_>>) -> Vec<First> {
    let insts = &draft.insts;
    let mut first = vec![First::default(); insts.len()];
    for _ in 0..MAX_PASSES {
        let mut changed = false;
        for pc in (0..insts.len()).rev() {
            let next = |n: usize| first.get(n).copied().unwrap_or_default();
            let new = match insts[pc] {
                Inst::Lit { at, .. } => literal_first(draft.pool[at as usize], fold),
                Inst::One(class) => draft.classes[class as usize].first(),
                Inst::Run { class, min, .. } => {
                    let own = draft.classes[class as usize].first();
                    if min > 0 { own } else { own.or(next(pc + 1)) }
                }
                Inst::Split { first: a, second: b } => next(a as usize).or(next(b as usize)),
                Inst::Jump(to) => next(to as usize),
                Inst::Check { exit: to, .. } | Inst::Need { body: to, .. } | Inst::Full { exit: to, .. } => {
                    next(pc + 1).or(next(to as usize))
                }
                // Both are asked only before the end of the text.
                Inst::Assert(Assertion::LineEnd) => First::new(1 << b'\n', false).and(next(pc + 1)),
                Inst::Assert(Assertion::TextEnd) | Inst::Fail => First::default(),
                Inst::Assert(_) | Inst::Arrive | Inst::Save(_) | Inst::Open(_) | Inst::Zero(_) | Inst::Inc { .. } => next(pc + 1),
                Inst::Backref(_) | Inst::Match => First::ALL,
            };
            changed |= new != first[pc];
            first[pc] = new;
        }
        if !changed {
            return first;
        }
    }
    // Every byte is always a sound answer.
    first.fill(First::ALL);
    first
}

/// A counted loop: its counter, the values it takes, and the first and
/// last instruction that run while it counts.
struct Counted {
    slot: u32,
    states: u32,
    first: usize,
    last: usize,
}

/// The counted loops in program order, so that one comes before those in it.
fn counted_loops(insts: &[Inst], slots: usize) -> Vec<Counted> {
    let mut found: Vec<(Option<u16>, usize)> = vec![(None, 0); slots];
    for (pc, inst) in insts.iter().enumerate() {
        match *inst {
            Inst::Inc { slot, limit } => found[slot as usize].0 = Some(limit),
            Inst::Jump(to) if to > 0 && let Inst::Zero(slot) = insts[to as usize - 1] => found[slot as usize].1 = pc,
            _ => {}
        }
    }
    insts.iter().enumerate().filter_map(|(pc, inst)| {
        let Inst::Zero(slot) = *inst else { return None };
        let (limit, last) = found[slot as usize];
        Some(Counted { slot, states: u32::from(limit?) + 1, first: pc + 1, last })
    }).collect()
}

fn leading_run(insts: &[Inst]) -> Option<usize> {
    let start = insts.iter().position(|inst| !matches!(inst, Inst::Save(_) | Inst::Arrive))?;
    let plain = !insts.iter().any(|inst| matches!(inst, Inst::Backref(_)));
    (plain && matches!(insts[start], Inst::Run { max: 0, .. })).then_some(start)
}

/// Put `Arrive` where a loop comes back to the start of a match, provided
/// that failures can be recorded on arrival.
fn mark_arrivals(insts: &mut Vec<Inst>) {
    let holds = !insts.iter().any(|inst| matches!(inst, Inst::Backref(_) | Inst::Open(_)));
    let degree = in_degrees(insts);
    let saves = insts.iter().take_while(|inst| matches!(inst, Inst::Save(_))).count();
    let Some(lead) = (0..=saves).find(|&pc| holds && degree[pc] > 1) else { return };
    for to in insts.iter_mut().flat_map(|inst| inst.target().into_iter().flatten()) {
        if *to as usize > lead { *to += 1; }
    }
    insts.insert(lead, Inst::Arrive);
}

impl Program {
    pub(super) fn finish(mut draft: Draft, fold: Option<&Fold<'_>>) -> Self {
        draft.insts.extend([Inst::Match, Inst::Fail]);
        resolve(&mut draft.insts);
        draft.insts = join_literals(draft.insts);
        mark_arrivals(&mut draft.insts);
        let first = first_sets(&draft, fold);
        for pc in 0..draft.insts.len() {
            if let Inst::Run { class, mode: mode @ Mode::Greedy, .. } = &mut draft.insts[pc]
                && (first[pc + 1].and(draft.classes[*class as usize].first()) == First::default())
            {
                *mode = Mode::Possessive;
            }
        }
        for pc in 0..draft.insts.len() {
            if draft.insts.get(pc + 1) == Some(&Inst::Match)
                && let Inst::Run { mode: mode @ Mode::Greedy, .. } = &mut draft.insts[pc]
            {
                *mode = Mode::Possessive;
            }
        }
        let has = |f: fn(&Inst) -> bool| draft.insts.iter().any(f);
        let mut program = Self {
            reentrant: has(|inst| matches!(inst, Inst::Open(_))),
            backrefs: has(|inst| matches!(inst, Inst::Backref(_))),
            leading_run: leading_run(&draft.insts),
            nodes: Vec::new(),
            stars: Vec::new(),
            counters: Vec::new(),
            states: 0,
            size: draft.insts.iter().map(|inst| if let Inst::Run { max, .. } = inst { 1 + usize::from(*max) } else { 1 }).sum(),
            first,
            insts: draft.insts,
            pool: draft.pool,
            classes: draft.classes,
            posix: draft.posix,
            groups: draft.groups,
            slots: draft.slots,
            nullable: draft.nullable,
            reads_lookup: draft.reads_lookup,
            anchor: StartAnchor::None,
            scan: None,
            lead: None,
        };
        program.anchor = StartAnchor::of(&program);
        program.scan = ByteScan::new(program.first[0]);
        program.lead = SyntaxLead::of(&program);
        program.number_states();
        program
    }

    /// Only an instruction several paths reach can be tried twice at one
    /// position without its predecessor being tried twice, so only those
    /// need a record. The exits of a bounded run are reached from many
    /// starts of the run.
    fn number_states(&mut self) {
        let loops = counted_loops(&self.insts, self.slots);
        let mut ahead = loops.iter().peekable();
        // The loops around an instruction, the innermost last.
        let mut around: Vec<&Counted> = Vec::new();
        let degree = in_degrees(&self.insts);
        for (pc, &paths) in degree.iter().enumerate() {
            while around.pop_if(|inner| inner.last < pc).is_some() {}
            around.extend(std::iter::from_fn(|| ahead.next_if(|inner| inner.first <= pc)));
            let after_bounded = pc > 0 && matches!(self.insts[pc - 1], Inst::Run { max: 1.., .. });
            let star = matches!(self.insts[pc], Inst::Run { max: 0, .. });
            let joined = (paths > 1 || after_bounded) && !matches!(self.insts[pc], Inst::Fail);
            let node = self.node(joined, &around);
            self.nodes.push(node);
            let node = self.node(star, &around);
            self.stars.push(node);
        }
    }

    /// The states of an instruction within the loops AROUND it, if WANTED.
    fn node(&mut self, wanted: bool, around: &[&Counted]) -> Node {
        const NONE: Node = Node { base: NO_NODE, counters: (0, 0) };
        if !wanted { return NONE; }
        let from = self.counters.len();
        let mut states = 1usize;
        for counted in around {
            self.counters.push((counted.slot, index(states)));
            states *= counted.states as usize;
            if states > MAX_STATES { break; }
        }
        if states > MAX_STATES || self.states + states > MAX_ALL_STATES {
            self.counters.truncate(from);
            return NONE;
        }
        let base = index(self.states);
        self.states += states;
        Node { base, counters: (index(from), index(self.counters.len())) }
    }
}
