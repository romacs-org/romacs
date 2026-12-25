//! The compiled program: a flat instruction list, its character classes,
//! what each instruction can start with, and the states a search can be in.

use super::gap;
use super::parse::MAX_LITERAL;
use super::one_char::{Class, Fold, Kin, first_word, literal_first};
use super::search::starts::{ByteScan, StartAnchor};
use super::facts::{Behind, Mark};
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
    Save(u32),
    /// Leave the loop if this iteration began at this position.
    Check { slot: u32, exit: u32 },
    /// The loop's body is entered here.
    Open(u32),
    Zero(u32),
    /// Fewer than `min` iterations: another is due.
    Need { slot: u32, min: u32, body: u32 },
    Full { slot: u32, max: u16, exit: u32 },
    /// Count up to `limit` and no further.
    Inc { slot: u32, limit: u32 },
    Assert(Mark),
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

/// The states of one instruction, which decide with the text ahead what can
/// follow, from `base` up: for each count of the characters a loop over one
/// has passed, what the loops around it have counted. Then, past `all` of
/// these, the same with none passed for each number of the loops that began
/// their iteration here, up to `begun`, and once more for its going on.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Node {
    pub(crate) base: u32,
    /// The innermost of the loops around it.
    pub(crate) within: u32,
    pub(crate) counts: u32,
    pub(crate) all: u32,
    pub(crate) begun: u32,
}

/// Only one path leads here.
pub(crate) const NO_NODE: u32 = u32::MAX;
/// No loop is around an instruction or a loop.
pub(crate) const OUTSIDE: u32 = u32::MAX;
/// The instructions a pattern with counts may have, each as often as its
/// counts repeat it, for its paths to be followed at once.
const MAX_WRITTEN: u64 = 1 << 13;
/// The instructions there may be to run at one position, each in every state.
/// Each changes at most one slot and leaves one choice, so no stack fills.
const MAX_VISITS: u64 = 1 << 16;
/// What the paths at two positions may take, with the slots of each.
pub(crate) const PATHS_ROOM: u64 = 72 << 20;

/// What a slot says while a path is in part of the program: how many
/// iterations of a loop there were, `stride` apart, or, if 0, where the last
/// began. An inner loop's began no earlier than an outer's. So of the loops
/// that began one here, only their number counts, from the innermost out.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Scope {
    pub(crate) slot: u32,
    pub(crate) stride: u32,
    pub(crate) outside: u32,
    /// The states of the counts of it and those around it.
    counts: u64,
    /// The iterations begun it and those around it know.
    begun: u32,
    first: usize,
    last: usize,
}

/// Passes over a program for its first bytes. Each settles one more level
/// of nested loops.
const MAX_PASSES: usize = 32;

#[derive(Clone)]
#[expect(clippy::struct_excessive_bools, reason = "each is one independent fact about the pattern")]
pub(crate) struct Program {
    pub(crate) insts: Vec<Inst>,
    pub(crate) pool: Vec<u8>,
    /// The pool is ASCII, which reads the same in unibyte and multibyte text.
    pub(crate) ascii: bool,
    pub(crate) classes: Vec<Class>,
    pub(crate) kin: Option<Kin>,
    pub(crate) first: Vec<First>,
    /// For each instruction more than one path reaches.
    pub(crate) nodes: Vec<Node>,
    pub(crate) scopes: Vec<Scope>,
    pub(crate) written: u64,
    pub(crate) states: u32,
    /// Its paths cannot be followed at once: what follows depends on more
    /// than its states, a back reference, or its counts allow too many.
    pub(crate) alone: bool,
    /// Has a count above one.
    pub(crate) counted: bool,
    /// A scan can tell something of it: it cannot match nothing just anywhere,
    /// nor does it count the turns of a loop over more than a character, which
    /// a set of paths does not know.
    pub(crate) scans: bool,
    /// What it asks of the character before a gap, and after it.
    pub(crate) behind: Behind,
    pub(crate) ahead: Behind,
    /// Asks where the caller's mark is.
    pub(crate) placed: bool,
    /// The slots a path keeps from one position to the next.
    pub(crate) kept: usize,
    pub(crate) backrefs: bool,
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
    /// See [`Program::leading_run`].
    pub(crate) run: usize,
    pub(crate) run_stands: bool,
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
            && *before + len <= MAX_LITERAL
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
        gap::step(insts.len());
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
                Inst::Assert(Mark::LineEnd) => First::new(1 << b'\n', false).and(next(pc + 1)),
                Inst::Assert(Mark::TextEnd) | Inst::Fail => First::default(),
                Inst::Assert(_) | Inst::Save(_) | Inst::Open(_) | Inst::Zero(_) | Inst::Inc { .. } => next(pc + 1),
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

/// The scopes of INSTS in program order, so that one comes before those in it.
fn scopes(insts: &[Inst], slots: usize) -> Vec<Scope> {
    let (mut limits, mut checks) = (vec![0; slots], vec![0; slots]);
    let mut jumps = vec![0; insts.len() + 1];
    for (pc, inst) in insts.iter().enumerate() {
        match *inst {
            Inst::Inc { slot, limit } => limits[slot as usize] = u64::from(limit),
            Inst::Check { slot, .. } => checks[slot as usize] = pc,
            Inst::Jump(to) => jumps[to as usize] = pc,
            _ => {}
        }
    }
    let mut found: Vec<Scope> = Vec::new();
    for (pc, inst) in insts.iter().enumerate() {
        let first = pc + 1;
        let (slot, values, last) = match *inst {
            Inst::Zero(slot) => (slot, limits[slot as usize] + 1, jumps[first]),
            Inst::Open(slot) => (slot, 0, checks[slot as usize]),
            _ => continue,
        };
        let mut outside = found.len().checked_sub(1).map_or(OUTSIDE, index);
        while let Some(of) = found.get(outside as usize) && of.last < pc { outside = of.outside; }
        let (counts, begun) = found.get(outside as usize).map_or((1, 0), |of| (of.counts, of.begun));
        let stride = if values == 0 { 0 } else { u32::try_from(counts).unwrap_or(u32::MAX) };
        found.push(Scope { slot, stride, outside, counts: counts.saturating_mul(values.max(1)), begun: begun + u32::from(values == 0), first, last });
    }
    found
}

/// A greedy loop gives nothing back if what follows cannot begin with a
/// character of it, or is the match.
fn keep_all(draft: &mut Draft, first: &[First]) {
    for pc in 0..draft.insts.len() {
        let matches = draft.insts.get(pc + 1) == Some(&Inst::Match);
        if let Inst::Run { class, mode: mode @ Mode::Greedy, .. } = &mut draft.insts[pc]
            && (matches || first[pc + 1].and(draft.classes[*class as usize].first()) == First::default())
        {
            *mode = Mode::Possessive;
        }
    }
}

impl Program {
    pub(super) fn finish(mut draft: Draft, fold: Option<&Fold<'_>>) -> Self {
        draft.insts.extend([Inst::Match, Inst::Fail]);
        resolve(&mut draft.insts);
        draft.insts = join_literals(draft.insts);
        let first = first_sets(&draft, fold);
        keep_all(&mut draft, &first);
        let has = |f: fn(&Inst) -> bool| draft.insts.iter().any(f);
        let asks = |of: fn(Mark) -> Behind| draft.insts.iter().fold(Behind::default(), |all, inst| if let Inst::Assert(mark) = inst { all | of(*mark) } else { all });
        let captures = 2 * (draft.groups.min(super::parse::MAX_GROUP) + 1);
        let mut program = Self {
            backrefs: has(|inst| matches!(inst, Inst::Backref(_))),
            nodes: Vec::new(),
            scopes: scopes(&draft.insts, draft.slots),
            alone: false,
            counted: false,
            scans: !has(|inst| matches!(inst, Inst::Inc { .. })) && (!draft.nullable || has(|inst| matches!(inst, Inst::Assert(_)))),
            behind: asks(Mark::asks_behind),
            ahead: asks(Mark::asks_ahead),
            placed: has(|inst| matches!(inst, Inst::Assert(Mark::Placed))),
            written: 0,
            kept: 0,
            states: 0,
            first,
            insts: draft.insts,
            ascii: draft.pool.is_ascii(),
            pool: draft.pool,
            kin: Kin::of(&draft.classes, fold),
            classes: draft.classes,
            posix: draft.posix,
            groups: draft.groups,
            slots: draft.slots,
            nullable: draft.nullable,
            reads_lookup: draft.reads_lookup,
            anchor: StartAnchor::None,
            scan: None,
            lead: None,
            run: usize::MAX,
            run_stands: false,
        };
        program.anchor = StartAnchor::of(&program);
        program.scan = ByteScan::new(program.first[0]);
        program.lead = SyntaxLead::of(&program);
        if let Some((run, stands)) = program.leading_run() { (program.run, program.run_stands) = (run, stands); }
        let few = program.number_states();
        program.share_slots(captures);
        program.alone = program.backrefs || !few || program.room() > PATHS_ROOM;
        program
    }

    /// The instructions reached from PC with nothing read, past what BY says.
    fn ahead(&self, pc: usize, by: impl Fn(&Inst) -> bool) -> Vec<usize> {
        let (mut left, mut seen, mut found) = (vec![pc], vec![false; self.insts.len()], Vec::new());
        while let Some(pc) = left.pop() {
            if std::mem::replace(&mut seen[pc], true) { continue; }
            match self.insts[pc] {
                inst if by(&inst) || matches!(inst, Inst::Save(_) | Inst::Split { .. } | Inst::Jump(_)) => left.extend(inst.successors(pc)),
                _ => found.push(pc),
            }
        }
        found
    }

    /// The widest greedy loop over one character that a match may begin with,
    /// in no other loop that counts or can be empty: where it fails does not
    /// depend on the way there. Whether all a match can begin with is this
    /// loop or what may follow it: then where no match starts, none starts at
    /// a later character the loop passes from there.
    fn leading_run(&self) -> Option<(usize, bool)> {
        let leads = |inst: &Inst| matches!(inst, Inst::Run { min: 0..=1, max: 0, mode, .. } if *mode != Mode::Lazy);
        if self.backrefs || !self.insts.iter().any(leads) { return None; }
        let begins = self.ahead(0, |inst| matches!(inst, Inst::Assert(_)));
        let run = begins.iter().copied().filter(|&pc| leads(&self.insts[pc]))
            .max_by_key(|&pc| { let Inst::Run { class, .. } = self.insts[pc] else { return 0 }; self.classes[class as usize].first().0.iter().map(|w| w.count_ones()).sum() })?;
        let after = self.ahead(run + 1, |_| false);
        Some((run, begins.iter().all(|&at| at == run || after.contains(&at))))
    }

    /// Only an instruction several paths reach can be reached twice at one
    /// position without its predecessor being. The exits of a bounded run are
    /// reached from many counts, and a run from itself. One that reads a
    /// character does not care which loops began here. Whether there are few
    /// enough states.
    fn number_states(&mut self) -> bool {
        let (mut ahead, mut within) = (0, OUTSIDE);
        let (mut states, mut written, mut visits) = (0u64, 0u64, 0u64);
        for (pc, &paths) in in_degrees(&self.insts).iter().enumerate() {
            while let Some(of) = self.scopes.get(within as usize) && of.last < pc { within = of.outside; }
            while self.scopes.get(ahead).is_some_and(|of| of.first <= pc) {
                within = index(ahead);
                ahead += 1;
            }
            let (counts, begun) = self.scopes.get(within as usize).map_or((1, 0), |of| (of.counts, of.begun));
            let after_bounded = pc > 0 && matches!(self.insts[pc - 1], Inst::Run { max: 1.., .. });
            let joined = u64::from(paths > 1 || after_bounded);
            let (passed, begun) = match self.insts[pc] {
                Inst::Run { min: 0, max: 0, .. } => (1, begun),
                Inst::Run { min, max, .. } => (u64::from(min.max(max)) + 1, if min > 0 { 0 } else { begun }),
                Inst::Fail => (0, 0),
                Inst::One(_) | Inst::Lit { .. } => (joined | u64::from(begun > 0), 0),
                _ => (joined, begun),
            };
            let each = counts.saturating_mul(passed.max(1));
            let goes = u64::from(begun > 0 && matches!(self.insts[pc], Inst::Run { .. }));
            let here = counts.saturating_mul(u64::from(begun) + goes);
            written = written.saturating_add(each);
            visits = visits.saturating_add(each).saturating_add(here);
            let small = |n: u64| u32::try_from(n).unwrap_or(u32::MAX);
            let base = if passed == 0 { NO_NODE } else { small(states) };
            self.nodes.push(Node { base, within, counts: small(counts), all: small(counts.saturating_mul(passed)), begun: if passed == 0 { 0 } else { begun } });
            if passed > 0 { states = states.saturating_add(each).saturating_add(here); }
        }
        self.states = u32::try_from(states).unwrap_or(u32::MAX);
        self.written = written;
        let counted = self.scopes.iter().any(|of| of.stride > 0) || self.insts.iter().any(|inst| matches!(inst, Inst::Run { min, max, .. } if *min.max(max) > 1));
        self.counted = counted;
        let few = visits <= MAX_VISITS && (!counted || written <= MAX_WRITTEN);
        if !few { self.states = 0; }
        few
    }

    /// The paths PC may send past a character: one from each state that reads
    /// it, and from each byte of a literal.
    pub(crate) fn paths_at(&self, pc: usize) -> u64 {
        let node = &self.nodes[pc];
        match self.insts[pc] {
            Inst::Lit { len, .. } => u64::from(node.counts) * u64::from(len),
            Inst::Run { .. } => u64::from(node.all),
            Inst::One(_) => u64::from(node.counts),
            _ => 0,
        }
    }

    /// The bytes all of them can take, and those at the position before: a
    /// path is 24 and its block 8 a slot and 8 in the pool's lists. A list may
    /// have grown to twice its length.
    pub(crate) fn room(&self) -> u64 {
        let paths = (0..self.insts.len()).map(|pc| self.paths_at(pc)).fold(0, u64::saturating_add);
        paths.saturating_mul(2 * (2 * (24 + 8) + 8 * self.kept as u64))
    }

    /// Loops that are never around each other share slots: from CAPTURES,
    /// those for counts by how many are around, then those for where an
    /// iteration began, which no path keeps.
    fn share_slots(&mut self, captures: usize) {
        let mut deep: Vec<[usize; 2]> = Vec::new();
        for of in &self.scopes {
            let mut own = deep.get(of.outside as usize).copied().unwrap_or_default();
            own[usize::from(of.stride == 0)] += 1;
            deep.push(own);
        }
        let most = |kind: usize| deep.iter().map(|own| own[kind]).max().unwrap_or(0);
        self.kept = captures + most(0);
        let mut places = vec![0; self.slots];
        for (of, own) in self.scopes.iter_mut().zip(&deep) {
            let place = index(if of.stride == 0 { self.kept + own[1] } else { captures + own[0] } - 1);
            places[of.slot as usize] = place;
            of.slot = place;
        }
        self.slots = self.kept + most(1);
        for inst in &mut self.insts {
            if let Inst::Check { slot, .. } | Inst::Open(slot) | Inst::Zero(slot) | Inst::Need { slot, .. }
                | Inst::Full { slot, .. } | Inst::Inc { slot, .. } = inst { *slot = places[*slot as usize]; }
        }
    }
}
