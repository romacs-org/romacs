//! The matcher: one backtracker that remembers failures.
//!
//! It tries alternatives in priority order, as GNU's does, and returns the
//! first match. A search that has done more work than an ordinary one
//! starts to record each (state, position) that has failed, and never tries
//! one again. Without backreferences whether a state can match from a
//! position does not depend on how it was reached, so the record holds for
//! every later candidate of the search, in either direction, and all the
//! candidates together cost at most states times text.
//!
//! A loop whose body can match empty enters its body once per position, as
//! GNU's `CHECK_INFINITE_LOOP` has it. There a state can be reached again
//! while its first visit is still being tried, so in such a program a state
//! is recorded only when its visit has failed. Elsewhere it is recorded on
//! arrival, which is the same thing and needs no stack.

use super::class::{Reader, char_equal};
use super::memo::Memo;
use super::program::{First, Inst, Mode, NO_NODE, Node, Program};
use crate::emacs_char;
use std::cell::Cell;
use crate::engine::class::{regex_unibyte_to_char};
use crate::engine::matcher::step::{Subject, re_text_char};
use crate::engine::pattern::{MatchRegisters, register_position};
use crate::engine::translate::re_tr;

/// Bytes the record of failures may take.
const RECORD_LIMIT: usize = 16 << 20;
/// Entries either stack may hold: 24 MB of choices, 16 MB of saved slots.
const STACK_LIMIT: usize = 1 << 20;
/// Entries whose storage is kept for the next search.
const STACK_KEPT: usize = 1 << 14;
/// Work between looks at the clock: `C-g`, and the budgets below.
const QUANTUM: i64 = 4096;
/// Work a search may do before it starts the record: a base, and so much
/// per byte it has covered.
const PLAIN_WORK: u64 = 8192;
const PLAIN_WORK_PER_BYTE: u64 = 8;
/// Work a search may do per state and byte with the record, which keeps it
/// far below this unless the record has to drop blocks.
const RECORD_WORK_PER_STATE: u64 = 64;
/// Work a pattern with a backreference may do.
const BACKREF_WORK: u64 = 1 << 28;

const UNSET: usize = usize::MAX;

/// A choice left to try. `lo` tells a plain branch from the end of a
/// state's visit and from a one-character loop at `pc`, whose exits down to
/// `lo` (greedy) or on from `d` (lazy) are left.
#[derive(Clone, Copy)]
struct Frame {
    pc: u32,
    undo: u32,
    d: usize,
    lo: usize,
}

const BRANCH: usize = usize::MAX;
const VISIT: usize = usize::MAX - 1;

/// When to start recording failures. Tests compare all three.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Recording {
    WhenBusy,
    #[allow(dead_code, reason = "tests")]
    Never,
    Always { limit: usize },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Stop {
    Quit,
    /// The stack is full.
    Memory,
    /// The work limit is spent.
    Work,
    /// The match depends on text past a tentative end.
    Horizon,
}

thread_local! {
    static SPENT: Cell<u64> = const { Cell::new(0) };
    static GAVE_UP: Cell<&'static str> = const { Cell::new(STACK_FULL) };
}

/// GNU's message, for the same event: no room for another choice.
const STACK_FULL: &str = "Stack overflow in regexp matcher";

/// What the last search to give up says to the user.
pub fn matcher_overflow_message() -> &'static str {
    GAVE_UP.get()
}

/// Work this thread's searches have done so far: candidates and choices
/// tried, and characters scanned. It counts across calls, so that a host
/// search made of several can be held to a bound as a whole.
pub fn matcher_work() -> u64 {
    SPENT.get()
}

enum End {
    Found(usize),
    Failed,
    Stopped(Stop),
    /// Start the record and go on from here.
    Record(usize, usize),
}

/// Where a search has arrived at its program's `Arrive`, for some of the
/// positions last seen: a candidate that begins on a loop an earlier one has
/// followed fails at once, long before the full record is worth starting.
#[derive(Default)]
struct Arrivals {
    /// Per block of 64 positions, its search and number, and a bit for each.
    blocks: [((u64, usize), u64); 16],
    /// Counts searches, so that a new one need not clear the blocks.
    search: u64,
}

impl Arrivals {
    /// Note an arrival at D. Whether it is the first known one.
    #[inline]
    fn first(&mut self, d: usize) -> bool {
        let (tag, bit) = ((self.search, d / 64), 1 << (d % 64));
        let block = &mut self.blocks[d / 64 % 16];
        if block.0 != tag { *block = (tag, 0); }
        let first = block.1 & bit == 0;
        block.1 |= bit;
        first
    }
}

/// One search's state, its storage reused by the next.
#[derive(Default)]
pub(crate) struct Search {
    frames: Vec<Frame>,
    undo: Vec<(u32, usize)>,
    slots: Vec<usize>,
    best: Option<(usize, Vec<usize>)>,
    memo: Option<Memo>,
    arrivals: Arrivals,
    fuel: i64,
    /// What `fuel` was last filled to.
    filled: i64,
    work: u64,
    budget: u64,
    span: usize,
    /// Where the first candidate was.
    origin: Option<usize>,
    /// The candidate being tried.
    at: usize,
    /// Candidates after `.0`, up to `.1`, that must fail.
    skip: (usize, usize),
    dirty: bool,
    recording: Option<Recording>,
    pub(crate) stopped: Option<Stop>,
}

impl Search {
    /// Begin a search over candidates and matches within SPAN bytes.
    pub(crate) fn begin(&mut self, program: &Program, span: usize, recording: Recording) {
        self.slots.clear();
        self.slots.resize(program.slots, UNSET);
        self.arrivals.search += 1;
        self.dirty = false;
        self.stopped = None;
        self.span = span;
        self.recording = Some(recording);
        self.work = 0;
        self.fuel = 0;
        self.filled = 0;
        self.origin = None;
        self.skip = (0, 0);
        self.budget = match recording {
            _ if program.backrefs => BACKREF_WORK + 64 * span as u64,
            Recording::WhenBusy => PLAIN_WORK,
            // Exponential: comparisons drop the cases it cannot settle.
            Recording::Never => 1 << 15,
            Recording::Always { .. } => u64::MAX,
        };
    }

    /// Move the fuel burnt into `work`, and refill.
    fn settle(&mut self, fuel: i64) {
        let burnt = (self.filled - self.fuel).cast_unsigned();
        self.work = self.work.saturating_add(burnt);
        SPENT.set(SPENT.get().wrapping_add(burnt));
        self.fuel = fuel;
        self.filled = fuel;
    }

    pub(crate) fn finish(&mut self) {
        self.settle(0);
        self.memo = None;
        self.frames.clear();
        self.undo.clear();
        if self.frames.capacity() > STACK_KEPT { self.frames.shrink_to(STACK_KEPT); }
        if self.undo.capacity() > STACK_KEPT { self.undo.shrink_to(STACK_KEPT); }
    }

    #[cfg(test)]
    pub(crate) fn storage(&self) -> usize {
        self.frames.capacity() * size_of::<Frame>()
            + self.undo.capacity() * size_of::<(u32, usize)>()
            + self.memo.as_ref().map_or(0, Memo::bytes)
    }

    /// Match at POS, filling REGS. `None` with `stopped` set is no answer.
    pub(crate) fn candidate(&mut self, program: &Program, subject: &Subject<'_>, horizon: bool, pos: usize, regs: &mut MatchRegisters) -> Option<usize> {
        if self.stopped.is_some() || (pos > self.skip.0 && pos <= self.skip.1) { return None; }
        if pos < subject.stop && !program.first[0].has(subject.text[pos]) { return None; }
        self.fuel -= 1;
        self.origin.get_or_insert(pos);
        self.at = pos;
        self.skip = (0, 0);
        self.frames.clear();
        self.undo.clear();
        self.best = None;
        if self.dirty {
            self.slots.fill(UNSET);
            self.dirty = false;
        }
        let reader = Reader {
            translate: subject.pattern.translation(),
            syntax: subject.syntax,
            multibyte: subject.pattern.target_multibyte(),
        };
        let exact = reader.translate.is_none() && subject.pattern.multibyte() == reader.multibyte;
        let mut machine = Machine { search: self, program, subject, reader, horizon, exact };
        if matches!(machine.search.recording, Some(Recording::Always { .. })) && machine.search.memo.is_none() && !program.backrefs {
            machine.start_record();
        }
        let mut end = if machine.search.memo.is_some() { machine.run::<true>(0, pos) } else { machine.run::<false>(0, pos) };
        if let End::Record(pc, d) = end {
            machine.start_record();
            end = machine.run::<true>(pc, d);
        }
        match end {
            End::Found(end) => {
                self.publish(program, pos, end, regs);
                Some(end)
            }
            End::Stopped(stop) => {
                self.stopped = Some(stop);
                GAVE_UP.set(match stop {
                    Stop::Work if program.backrefs => "Regexp search gave up: its back reference takes too many tries on this text",
                    Stop::Work => "Regexp search gave up: too much backtracking on this text",
                    _ => STACK_FULL,
                });
                None
            }
            End::Failed | End::Record(..) => {
                self.skip.0 = pos;
                None
            }
        }
    }

    fn publish(&self, program: &Program, pos: usize, end: usize, regs: &mut MatchRegisters) {
        regs.start.clear();
        regs.end.clear();
        regs.start.push(register_position(pos));
        regs.end.push(register_position(end));
        let position = |slot: usize| if slot == UNSET { -1 } else { register_position(slot) };
        for group in 1..=program.groups.min(255) {
            let (start, end) = (self.slots[2 * group], self.slots[2 * group + 1]);
            // An end is only meaningful once its group has begun again.
            regs.start.push(position(start));
            regs.end.push(position(end));
        }
        // Later groups count but capture nothing.
        regs.start.resize(program.groups + 1, -1);
        regs.end.resize(program.groups + 1, -1);
    }
}

struct Machine<'a> {
    search: &'a mut Search,
    program: &'a Program,
    subject: &'a Subject<'a>,
    reader: Reader<'a>,
    horizon: bool,
    /// Literals compare as bytes.
    exact: bool,
}

/// `Break` ends the run.
type Flow<T> = Result<T, End>;

impl Machine<'_> {
    fn start_record(&mut self) {
        let limit = match self.search.recording {
            Some(Recording::Always { limit }) => limit,
            _ => RECORD_LIMIT,
        };
        let states = self.program.states;
        self.search.memo = Some(Memo::new(states, self.subject.text.len(), limit));
        self.search.work = 0;
        let size = (states + self.program.size) as u64;
        self.search.budget = RECORD_WORK_PER_STATE.saturating_mul(size).saturating_mul(self.search.span as u64 + 1024);
    }

    #[expect(clippy::too_many_lines, reason = "one arm per instruction, each a line or two or a call")]
    fn run<const RECORD: bool>(&mut self, mut pc: usize, mut d: usize) -> End {
        let program = self.program;
        let text = self.subject.text;
        let stop = self.subject.stop;
        macro_rules! flow {
            ($e:expr) => { match $e { Ok(value) => value, Err(end) => return end } };
        }
        loop {
            let mut go = !RECORD || flow!(self.arrive(pc, d));
            if go {
                match program.insts[pc] {
                    Inst::Lit { at, len } => {
                        let literal = &program.pool[at as usize..(at + len) as usize];
                        (go, d) = self.literal(literal, d);
                        pc += 1;
                    }
                    Inst::One(class) => {
                        let len = if d < stop { program.classes[class as usize].step(&self.reader, text, d) } else { 0 };
                        go = len != 0;
                        d += len;
                        pc += 1;
                    }
                    Inst::Run { .. } => {
                        if let Some(at) = flow!(self.run_loop::<RECORD>(pc, d)) {
                            d = at;
                            pc += 1;
                        } else {
                            go = false;
                        }
                    }
                    Inst::Split { first, second } => {
                        let (first, second) = (first as usize, second as usize);
                        if d < stop {
                            let byte = text[d];
                            match (program.first[first].has(byte), program.first[second].has(byte)) {
                                (true, true) => {
                                    flow!(self.push(second, d, BRANCH));
                                    pc = first;
                                }
                                (true, false) => pc = first,
                                (false, true) => pc = second,
                                (false, false) => go = false,
                            }
                        } else {
                            flow!(self.push(second, d, BRANCH));
                            pc = first;
                        }
                    }
                    Inst::Jump(to) => {
                        pc = to as usize;
                        self.search.fuel -= 1;
                        if self.search.fuel < 0 { flow!(self.refuel::<RECORD>(pc, d)); }
                    }
                    Inst::Arrive => {
                        go = RECORD || self.search.arrivals.first(d);
                        pc += 1;
                    }
                    Inst::Save(slot) => {
                        flow!(self.set(slot, d));
                        pc += 1;
                    }
                    Inst::Check { slot, exit } => {
                        pc = if self.search.slots[slot as usize] == d { exit as usize } else { pc + 1 };
                    }
                    Inst::Open(slot) => {
                        flow!(self.set(slot, d));
                        pc += 1;
                    }
                    Inst::Zero(slot) => {
                        flow!(self.set(slot, 0));
                        pc += 1;
                    }
                    Inst::Need { slot, min, body } => {
                        pc = if self.search.slots[slot as usize] < usize::from(min) { body as usize } else { pc + 1 };
                    }
                    Inst::Full { slot, max, exit } => {
                        pc = if self.search.slots[slot as usize] >= usize::from(max) { exit as usize } else { pc + 1 };
                    }
                    Inst::Inc { slot, limit } => {
                        let count = self.search.slots[slot as usize];
                        if count < usize::from(limit) { flow!(self.set(slot, count + 1)); }
                        pc += 1;
                    }
                    Inst::Assert(op) => {
                        go = self.subject.assertion(op, d);
                        pc += 1;
                    }
                    Inst::Backref(group) => {
                        (go, d) = self.backref(usize::from(group), d);
                        pc += 1;
                    }
                    Inst::Match => {
                        if self.horizon && d >= stop { return End::Stopped(Stop::Horizon); }
                        if !program.posix || d >= stop { return End::Found(d); }
                        if self.search.best.as_ref().is_none_or(|&(end, _)| d > end) {
                            self.search.best = Some((d, self.search.slots.clone()));
                        }
                        go = false;
                    }
                    Inst::Fail => go = false,
                }
            }
            if !go {
                if self.horizon && d >= stop { return End::Stopped(Stop::Horizon); }
                self.search.fuel -= 1;
                if self.search.fuel < 0 { flow!(self.refuel::<RECORD>(program.insts.len() - 1, d)); }
                (pc, d) = flow!(self.retry::<RECORD>());
            }
        }
    }

    /// Account for a quantum of work, off the fast path.
    #[cold]
    #[inline(never)]
    fn refuel<const RECORD: bool>(&mut self, pc: usize, d: usize) -> Flow<()> {
        let search = &mut *self.search;
        search.settle(QUANTUM);
        if crate::host::quit_pending() { return Err(End::Stopped(Stop::Quit)); }
        let covered = if RECORD { 0 } else { search.at.abs_diff(search.origin.unwrap_or(d)) + d.abs_diff(search.at) };
        let earned = PLAIN_WORK_PER_BYTE * covered as u64;
        if search.work <= search.budget.saturating_add(QUANTUM.cast_unsigned() + earned) { return Ok(()); }
        if RECORD || self.program.backrefs || search.recording == Some(Recording::Never) { return Err(End::Stopped(Stop::Work)); }
        Err(End::Record(pc, d))
    }

    /// The matches to try next, or the end of the candidate.
    #[inline]
    fn retry<const RECORD: bool>(&mut self) -> Flow<(usize, usize)> {
        loop {
            let Some(&frame) = self.search.frames.last() else {
                let Some((end, slots)) = self.search.best.take() else { return Err(End::Failed) };
                self.search.slots = slots;
                return Err(End::Found(end));
            };
            while self.search.undo.len() > frame.undo as usize {
                let (slot, value) = self.search.undo.pop().expect("longer than the mark");
                self.search.slots[slot as usize] = value;
            }
            if frame.lo == BRANCH {
                self.search.frames.pop();
                return Ok((frame.pc as usize, frame.d));
            }
            if RECORD && frame.lo == VISIT {
                self.search.frames.pop();
                self.record(frame.pc as usize, frame.d);
                continue;
            }
            if let Some(d) = self.next_exit::<RECORD>(frame)? {
                return Ok((frame.pc as usize + 1, d));
            }
        }
    }

    #[inline]
    fn push(&mut self, pc: usize, d: usize, lo: usize) -> Flow<()> {
        let search = &mut *self.search;
        if search.frames.len() == search.frames.capacity() { grow(&mut search.frames)?; }
        #[expect(clippy::cast_possible_truncation, reason = "both are bounded far below 2^32")]
        search.frames.push(Frame { pc: pc as u32, undo: search.undo.len() as u32, d, lo });
        Ok(())
    }

    /// Change a slot, so that the choices made before can restore it.
    #[inline]
    fn set(&mut self, slot: u32, value: usize) -> Flow<()> {
        let search = &mut *self.search;
        search.dirty = true;
        let old = std::mem::replace(&mut search.slots[slot as usize], value);
        if !search.frames.is_empty() {
            if search.undo.len() == search.undo.capacity() { grow(&mut search.undo)?; }
            search.undo.push((slot, old));
        }
        Ok(())
    }

    fn state(&self, node: Node) -> usize {
        let (from, to) = node.counters;
        let counts = self.program.counters[from as usize..to as usize].iter();
        node.base as usize + counts.map(|&(slot, stride)| self.search.slots[slot as usize] * stride as usize).sum::<usize>()
    }

    fn record(&mut self, state: usize, d: usize) {
        if let Some(memo) = &mut self.search.memo { memo.record(state, d); }
    }

    /// Whether to try the state at PC and D, or it has failed before.
    #[inline]
    fn arrive(&mut self, pc: usize, d: usize) -> Flow<bool> {
        let node = self.program.nodes[pc];
        if node.base == NO_NODE { return Ok(true); }
        let state = self.state(node);
        let Some(memo) = &mut self.search.memo else { return Ok(true) };
        if memo.failed(state, d) { return Ok(false); }
        if self.program.reentrant {
            self.push(state, d, VISIT)?;
        } else {
            memo.record(state, d);
        }
        Ok(true)
    }

    #[inline]
    fn literal(&self, literal: &[u8], d: usize) -> (bool, usize) {
        let text = &self.subject.text[d..self.subject.stop.max(d)];
        if self.exact {
            if let Some(window) = text.get(..literal.len()) {
                return if window == literal { (true, d + literal.len()) } else { (false, d) };
            }
            // Report the end of the text only if all before it matched.
            return (false, if literal.starts_with(text) { d + text.len() } else { d });
        }
        self.folded_literal(literal, d)
    }

    fn folded_literal(&self, literal: &[u8], mut d: usize) -> (bool, usize) {
        let Subject { text, stop, pattern, .. } = *self.subject;
        let mut at = 0;
        while at < literal.len() {
            if d >= stop { return (false, d); }
            let (byte, wanted) = (text[d], literal[at]);
            if byte < 0x80 && wanted < 0x80 {
                let folded = re_tr(self.reader.translate, u32::from(byte));
                if folded < 0x80 {
                    if folded != u32::from(wanted) { return (false, d); }
                    (at, d) = (at + 1, d + 1);
                    continue;
                }
            }
            let (wanted, width) = if pattern.multibyte() {
                emacs_char::string_char(&literal[at..])
            } else {
                (regex_unibyte_to_char(wanted), 1)
            };
            let Some((code, len)) = re_text_char(text, d, self.reader.multibyte) else { return (false, d) };
            if !char_equal(&self.reader, code, wanted) { return (false, d); }
            (at, d) = (at + width, d + len);
        }
        (true, d)
    }

    fn backref(&mut self, group: usize, d: usize) -> (bool, usize) {
        let text = self.subject.text;
        let (start, end) = (self.search.slots[2 * group], self.search.slots[2 * group + 1]);
        let Some(captured) = (start != UNSET && end != UNSET).then(|| text.get(start..end)).flatten() else { return (false, d) };
        let next = d + captured.len();
        if next > self.subject.stop { return (false, self.subject.stop.max(d)); }
        let window = &text[d..next];
        let equal = |a: &[u8], b: &[u8]| {
            let fold = |&b: &u8| re_tr(self.reader.translate, u32::from(b));
            a == b || (self.reader.translate.is_some() && a.iter().map(fold).eq(b.iter().map(fold)))
        };
        // Most differ early: only the rest of a long one is worth charging.
        let head = captured.len().min(64);
        let mut same = equal(&captured[..head], &window[..head]);
        if same && head < captured.len() {
            same = equal(&captured[head..], &window[head..]);
            self.search.fuel -= (captured.len() / 128).cast_signed() as i64;
        }
        (same, next)
    }

    /// Enter the one-character loop at PC. Returns its first exit.
    #[inline]
    fn run_loop<const RECORD: bool>(&mut self, pc: usize, d: usize) -> Flow<Option<usize>> {
        let Inst::Run { class, min, max, mode } = self.program.insts[pc] else { return Ok(None) };
        let class = &self.program.classes[class as usize];
        let (text, stop) = (self.subject.text, self.subject.stop);
        let mut lo = d;
        for _ in 0..min {
            let len = if lo < stop { class.step(&self.reader, text, lo) } else { 0 };
            if len == 0 { return self.short(lo); }
            lo += len;
        }
        if RECORD { return self.record_loop(pc, d, lo); }
        if mode == Mode::Lazy { return self.lazy_exit::<false>(pc, lo, lo, true); }
        let mut hi = lo;
        let mut left = if max == 0 { usize::MAX } else { usize::from(max - min) };
        while left != 0 {
            if hi >= stop {
                if self.horizon { return Err(End::Stopped(Stop::Horizon)); }
                break;
            }
            let len = class.step(&self.reader, text, hi);
            if len == 0 { break; }
            hi += len;
            left -= 1;
        }
        self.search.fuel -= (hi - d).cast_signed() as i64;
        // A later start in this run has only some of the same exits.
        if self.program.leading_run == Some(pc) { self.search.skip.1 = hi; }
        if mode == Mode::Possessive || hi == lo { return Ok(Some(hi)); }
        let Some(at) = self.exit_below(pc, lo, hi) else { return Ok(None) };
        if at > lo { self.push(pc, at, lo)?; }
        Ok(Some(at))
    }

    /// A loop that cannot make its minimum fails, or needs more text.
    fn short(&self, d: usize) -> Flow<Option<usize>> {
        if self.horizon && d >= self.subject.stop { Err(End::Stopped(Stop::Horizon)) } else { Ok(None) }
    }

    /// The last position in `lo..=hi` whose next byte can go on.
    #[inline]
    fn exit_below(&self, pc: usize, lo: usize, hi: usize) -> Option<usize> {
        let first: First = self.program.first[pc + 1];
        let text = self.subject.text;
        if hi >= self.subject.stop { return Some(hi); }
        let multibyte = self.reader.multibyte;
        text[lo..=hi].iter().rposition(|&b| first.has(b) && !(multibyte && b & 0xC0 == 0x80)).map(|at| lo + at)
    }

    /// The next exit of a loop whose last one failed; drops its frame when
    /// none is left.
    fn next_exit<const RECORD: bool>(&mut self, frame: Frame) -> Flow<Option<usize>> {
        let pc = frame.pc as usize;
        let Inst::Run { mode, .. } = self.program.insts[pc] else { return Ok(None) };
        if mode == Mode::Lazy { return self.lazy_exit::<RECORD>(pc, frame.lo, frame.d, false); }
        let at = if frame.d > frame.lo { self.exit_below(pc, frame.lo, frame.d - 1) } else { None };
        self.search.fuel -= (frame.d - at.unwrap_or(frame.lo)).cast_signed() as i64;
        if RECORD && self.program.reentrant {
            self.record_star(pc, at.map_or(frame.lo, |at| at + 1), frame.d);
        }
        match at {
            Some(at) if at > frame.lo || (RECORD && self.program.reentrant) => {
                self.search.frames.last_mut().expect("the frame being retried").d = at;
            }
            _ => { self.search.frames.pop(); }
        }
        Ok(at)
    }

    /// The first exit of a lazy loop at D, or the next one past it.
    fn lazy_exit<const RECORD: bool>(&mut self, pc: usize, lo: usize, mut d: usize, entering: bool) -> Flow<Option<usize>> {
        let Inst::Run { class, .. } = self.program.insts[pc] else { return Ok(None) };
        let class = &self.program.classes[class as usize];
        let (text, stop) = (self.subject.text, self.subject.stop);
        let first = self.program.first[pc + 1];
        let star = if RECORD { self.star(pc) } else { None };
        let from = d;
        let mut try_here = entering;
        let found = loop {
            if try_here {
                if let Some(star) = star
                    && let Some(memo) = &mut self.search.memo
                {
                    if memo.failed(star, d) { break None; }
                    if !self.program.reentrant { memo.record(star, d); }
                }
                if d >= stop || first.has(text[d]) { break Some(d); }
            }
            try_here = true;
            if d >= stop {
                if self.horizon { return Err(End::Stopped(Stop::Horizon)); }
                break None;
            }
            let len = class.step(&self.reader, text, d);
            if len == 0 { break None; }
            d += len;
        };
        self.search.fuel -= (d - from).cast_signed() as i64;
        match found {
            Some(at) if entering => self.push(pc, at, lo)?,
            Some(at) => self.search.frames.last_mut().expect("the frame being retried").d = at,
            None => {
                if RECORD && self.program.reentrant { self.record_star(pc, lo, d); }
                if !entering { self.search.frames.pop(); }
            }
        }
        Ok(found)
    }

    fn star(&self, pc: usize) -> Option<usize> {
        let node = self.program.stars[pc];
        (node.base != NO_NODE).then(|| self.state(node))
    }

    /// Every exit of the loop at PC from LO to HI has failed.
    fn record_star(&mut self, pc: usize, lo: usize, hi: usize) {
        if let Some(star) = self.star(pc) {
            for d in lo..=hi { self.record(star, d); }
        }
    }

    /// Enter a loop with the record on: stop where an earlier visit of the
    /// loop has already tried every exit further on.
    fn record_loop(&mut self, pc: usize, entry: usize, lo: usize) -> Flow<Option<usize>> {
        let Inst::Run { class, min, max, mode } = self.program.insts[pc] else { return Ok(None) };
        if mode == Mode::Lazy { return self.lazy_exit::<true>(pc, lo, lo, true); }
        let class = &self.program.classes[class as usize];
        let (text, stop) = (self.subject.text, self.subject.stop);
        let star = self.star(pc);
        let reentrant = self.program.reentrant;
        let mut left = if max == 0 { usize::MAX } else { usize::from(max - min) };
        // The last position not known to fail.
        let mut hi = None;
        let mut d = lo;
        loop {
            if let Some(star) = star && let Some(memo) = &mut self.search.memo {
                if memo.failed(star, d) {
                    // The longest run is the only one that could match.
                    if mode == Mode::Possessive && !reentrant { hi = None; }
                    break;
                }
                if !reentrant { memo.record(star, d); }
            }
            hi = Some(d);
            if left == 0 { break; }
            if d >= stop {
                if self.horizon { return Err(End::Stopped(Stop::Horizon)); }
                break;
            }
            let len = class.step(&self.reader, text, d);
            if len == 0 { break; }
            d += len;
            left -= 1;
        }
        self.search.fuel -= (d - entry).cast_signed() as i64;
        let Some(hi) = hi else { return Ok(None) };
        if !reentrant && mode == Mode::Possessive { return Ok(Some(hi)); }
        let at = self.exit_below(pc, lo, hi);
        if reentrant {
            self.record_star(pc, at.map_or(lo, |at| at + 1), hi);
        }
        let Some(at) = at else { return Ok(None) };
        if at > lo || reentrant { self.push(pc, at, lo)?; }
        Ok(Some(at))
    }
}

#[cold]
#[inline(never)]
fn grow<T>(stack: &mut Vec<T>) -> Flow<()> {
    let len = stack.len();
    if len >= STACK_LIMIT { return Err(End::Stopped(Stop::Memory)); }
    stack.reserve_exact(len.max(64).min(STACK_LIMIT - len));
    Ok(())
}
