//! The matcher: one backtracker that remembers failures.
//!
//! It tries alternatives in priority order, as GNU's does, and returns the
//! first match. A search that has done more work than an ordinary one
//! starts to record each (state, position) that has failed, and does not try
//! one again while the record holds it. Without backreferences whether a
//! state can match from a position does not depend on how it was reached, so
//! what is recorded holds for every later candidate of the search, in either
//! direction. The record has a fixed size, and some states are not in it: a
//! limit on work ends what it does not catch.
//!
//! A loop whose body can match empty enters its body once per position, as
//! GNU's `CHECK_INFINITE_LOOP` has it. There a state can be reached again
//! while its first visit is still being tried, so in such a program a state
//! is recorded only when its visit has failed. Elsewhere it is recorded on
//! arrival, which is the same thing and needs no stack. In a counted loop
//! such an entry can bar a later one with another count, and what fails for
//! that is not recorded (`keep_private`).

mod loops;

use super::gap;
use super::memo::Memo;
use super::one_char::{Reader, char_equal};
use super::parse::MAX_GROUP;
use super::program::{Inst, NO_NODE, Node, Program, index};
use super::subject::{Subject, text_char};
use crate::emacs_char;
use crate::engine::class::regex_unibyte_to_char;
use crate::engine::translate::re_tr;

/// Bytes the record of failures may take.
const RECORD_LIMIT: usize = 16 << 20;
/// Entries a stack may hold: 24 MB of choices and 8 MB of their marks, 16 MB
/// of saved slots.
const STACK_LIMIT: usize = 1 << 20;
/// Entries whose storage is kept for the next search.
const STACK_KEPT: usize = 1 << 14;
/// Work between looks for `C-g`, and at the budgets below. One unit is an
/// instruction run, a character a loop passes or a start tried.
const QUANTUM: i64 = 4096;
/// Characters a loop, or bytes a comparison, passes between looks for `C-g`.
const STRETCH: usize = 4096;
/// A literal longer than this is work by its length too.
const LONG_LITERAL: usize = 64;
/// Work a search may do before it starts the record: a base, and so much
/// per byte it has covered.
const PLAIN_WORK: u64 = 32 << 10;
const PLAIN_WORK_PER_BYTE: u64 = 32;
/// Work a search may do per state and byte of its text, which the record
/// keeps it far below unless blocks of it had to go.
const WORK_PER_STATE: u64 = 64;
/// No limit is lower: most searches end before they need theirs.
const LEAST_WORK: u64 = WORK_PER_STATE * 1024;
/// Work no search may pass, whatever its pattern: so much, and per byte.
const MOST_WORK: u64 = 1 << 28;
const MOST_WORK_PER_BYTE: u64 = 4096;
/// The same of a pattern with a backreference.
const BACKREF_WORK: u64 = 1 << 28;
const BACKREF_WORK_PER_BYTE: u64 = 64;

const UNSET: usize = usize::MAX;

/// The work of setting or copying SLOTS slots.
fn slot_work(slots: usize) -> i64 {
    (slots / 8).cast_signed() as i64
}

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
/// When to record failures, and in how much room.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Recording {
    /// Work a search may do before it starts; `None` starts at once.
    pub(crate) after: Option<u64>,
    /// Bytes the record may take.
    pub(crate) limit: usize,
}

impl Recording {
    pub(crate) const WHEN_BUSY: Self = Self { after: Some(PLAIN_WORK), limit: RECORD_LIMIT };
    #[cfg(test)]
    pub(crate) const ALWAYS: Self = Self { after: None, limit: RECORD_LIMIT };
    /// One block: failures are mostly forgotten.
    #[cfg(test)]
    pub(crate) const TINY: Self = Self { after: None, limit: 1 };
}

/// Why a search has no answer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stop {
    /// It depends on text past the window. Every start searched before this
    /// one fails.
    More(usize),
    /// The host's probe asked for it.
    Quit,
    /// A limit on work or memory is reached, for the user to read.
    GaveUp(&'static str),
}

/// GNU's message, for the same event: no room for another choice.
const STACK_FULL: &str = "Stack overflow in regexp matcher";
const BACKREF_SPENT: &str = "Regexp search gave up: its back reference takes too many tries on this text";
const WORK_SPENT: &str = "Regexp search gave up: too much backtracking on this text";

enum End {
    Found(usize),
    Failed,
    Stopped(Stop),
    /// Start the record and go on from here.
    Record(usize, usize),
}

/// One logical search: its limits, what it has spent of them and its
/// storage, over all the windows of text it looks at.
pub(crate) struct Matcher {
    recording: Recording,
    frames: Vec<Frame>,
    undo: Vec<(u32, usize)>,
    /// Choices whose failure may hold for this path alone, so that the record
    /// must not hear of it (`keep_private`), in the order of the stack. Each
    /// is a choice, and how many slots were saved when the loop began the
    /// iteration that was left: the choices below made since are private too.
    /// A choice that is done hands its mark to the one below, so each has at
    /// most one, and no scan of the stack is needed.
    marks: Vec<(u32, u32)>,
    slots: Vec<usize>,
    /// How many groups the slots begin with. Later ones of the pattern count
    /// but capture nothing, and need no room.
    groups: usize,
    best: Option<(usize, Vec<usize>)>,
    memo: Option<Memo>,
    fuel: i64,
    /// What `fuel` was last filled to.
    filled: i64,
    /// Work of the searches before this one since the last look for `C-g`.
    /// It decides only when the next look is, never what a search does.
    unlooked: i64,
    work: u64,
    /// The most bytes a visit of a bounded one-character loop has passed.
    longest: usize,
    /// The bytes of this window, and of all until now.
    span: usize,
    bytes: u64,
    /// Those the windows before this one have covered.
    covered: usize,
    /// Where the window's search began.
    origin: usize,
    /// The candidate being tried.
    at: usize,
    dirty: bool,
    #[cfg(test)]
    pub(crate) tried: u64,
    #[cfg(test)]
    pub(crate) peak: usize,
    /// Run the program from every start: what the filters are compared with.
    #[cfg(test)]
    pub(crate) every_start: bool,
}

impl Matcher {
    pub(crate) fn new() -> Self {
        Self {
            recording: Recording::WHEN_BUSY,
            frames: Vec::new(), undo: Vec::new(), marks: Vec::new(), slots: Vec::new(), groups: 0, best: None, memo: None,
            fuel: QUANTUM, filled: QUANTUM, unlooked: 0, work: 0, longest: 0, span: 0, bytes: 0, covered: 0, origin: 0, at: 0, dirty: false,
            #[cfg(test)]
            tried: 0,
            #[cfg(test)]
            peak: 0,
            #[cfg(test)]
            every_start: false,
        }
    }

    #[cfg(test)]
    pub(crate) fn record_as(&mut self, how: Recording) {
        self.recording = how;
    }

    /// Whether to try every start.
    #[inline]
    #[cfg_attr(not(test), expect(clippy::unused_self, reason = "only a test turns them off"))]
    pub(crate) fn filters_off(&self) -> bool {
        #[cfg(test)]
        return self.every_start;
        #[cfg(not(test))]
        false
    }

    /// Start another search, with nothing spent: its limits and its record
    /// come when they would after any other. What is left of the work since
    /// the last look is kept apart, so that many short ones look as often as
    /// a long one.
    #[inline]
    pub(crate) fn renew(&mut self) {
        self.unlooked += QUANTUM - self.fuel;
        (self.fuel, self.filled) = (QUANTUM, QUANTUM);
        (self.work, self.longest, self.bytes, self.covered) = (0, 0, 0, 0);
    }

    /// Look for `C-g` if the searches before this one owe it.
    #[inline]
    pub(crate) fn look_if_due(&mut self, subject: &Subject<'_>) -> Result<(), Stop> {
        if self.unlooked < QUANTUM { Ok(()) } else { self.look(subject) }
    }

    #[cold]
    fn look(&mut self, subject: &Subject<'_>) -> Result<(), Stop> {
        self.unlooked = 0;
        subject.poll()
    }

    /// Go on at START in a window of SPAN bytes. What has failed in another window
    /// does not hold here: a position is another one, and so is the end.
    #[inline]
    pub(crate) fn enter(&mut self, program: &Program, start: usize, span: usize) {
        gap::step(program.slots / 8);
        self.slots.clear();
        self.slots.resize(program.slots, UNSET);
        self.groups = program.groups.min(MAX_GROUP);
        self.fuel -= slot_work(program.slots);
        self.dirty = false;
        self.span = span;
        self.bytes += span as u64;
        (self.origin, self.at) = (start, start);
        if self.recording.after.is_none() && !program.backrefs { self.start_record(program); }
    }

    /// Whether SPAN more bytes complete a STRETCH of those searched in the
    /// windows before. The first window ends none: its own scan looks as it goes.
    pub(crate) fn ends_stretch(&self, span: usize, stretch: usize) -> bool {
        self.bytes != 0 && self.bytes / stretch as u64 != (self.bytes + span as u64) / stretch as u64
    }

    /// Done with a window. Keep a little storage for the next.
    #[inline]
    pub(crate) fn leave(&mut self) {
        self.settle(self.fuel);
        #[cfg(test)]
        { self.peak = self.peak.max(self.storage()); }
        self.covered += self.at.abs_diff(self.origin);
        self.memo = None;
        self.best = None;
        self.frames.clear();
        self.undo.clear();
        self.marks.clear();
        if self.frames.capacity() > STACK_KEPT { self.frames.shrink_to(STACK_KEPT); }
        if self.undo.capacity() > STACK_KEPT { self.undo.shrink_to(STACK_KEPT); }
        if self.marks.capacity() > STACK_KEPT { self.marks.shrink_to(STACK_KEPT); }
    }

    fn start_record(&mut self, program: &Program) {
        self.memo = Some(Memo::new(program.states, self.span, self.recording.limit));
    }

    /// Work spent, up to the last look at it.
    pub(crate) fn work(&self) -> u64 {
        self.work
    }

    /// Move the fuel burnt into `work`, and go on with FUEL.
    fn settle(&mut self, fuel: i64) {
        let burnt = (self.filled - self.fuel).cast_unsigned();
        self.work = self.work.saturating_add(burnt);
        self.fuel = fuel;
        self.filled = fuel;
    }

    /// Whether the search may go on working, and in this way.
    fn check(&mut self, subject: &Subject<'_>, d: usize) -> Result<(), Spent> {
        let program = &subject.pattern.program;
        self.settle(QUANTUM);
        self.look(subject).map_err(Spent::Stop)?;
        if self.work > LEAST_WORK && self.work > work_limit(program, self.bytes, self.longest as u64) {
            return Err(Spent::Stop(Stop::GaveUp(if program.backrefs { BACKREF_SPENT } else { WORK_SPENT })));
        }
        if program.backrefs || self.memo.is_some() { return Ok(()); }
        let here = self.at.abs_diff(self.origin) + d.abs_diff(self.at);
        let plain = self.recording.after.unwrap_or(0) + PLAIN_WORK_PER_BYTE * (self.covered + here) as u64;
        if self.work > plain { Err(Spent::Plain) } else { Ok(()) }
    }

    /// A one-character loop passed so many BYTES, up to EACH of which its next
    /// visit from there would pass again.
    #[inline]
    fn passed(&mut self, bytes: usize, each: usize) {
        self.fuel -= bytes.cast_signed() as i64;
        self.longest = self.longest.max(each);
    }

    /// Within a long step, which has charged its work: hear `C-g`.
    fn breathe(&mut self, subject: &Subject<'_>) -> Result<(), Stop> {
        if self.fuel >= -QUANTUM { return Ok(()); }
        self.settle(0);
        self.look(subject)
    }

    /// Whether STATE has failed at D, as far as the record knows.
    #[inline]
    fn failed(&mut self, state: usize, d: usize) -> bool {
        let Some(memo) = &mut self.memo else { return false };
        let failed = memo.failed(state, d);
        if memo.cleared != 0 { self.fuel -= memo.take_cleared(); }
        failed
    }

    #[inline]
    fn record(&mut self, state: usize, d: usize) {
        let Some(memo) = &mut self.memo else { return };
        memo.record(state, d);
        if memo.cleared != 0 { self.fuel -= memo.take_cleared(); }
    }

    /// Mark choice AT, if it was made since there were BEGUN saved slots, and
    /// so all below it made since.
    fn mark(&mut self, at: usize, begun: u32) {
        if self.frames[at].undo < begun { return; }
        match self.marks.last_mut() {
            Some(last) if last.0 as usize == at => last.1 = last.1.min(begun),
            _ => self.marks.push((index(at), begun)),
        }
    }

    /// Take the mark of the choice on top, which is done or goes on to
    /// something else: whether what it tried may fail for its path alone.
    fn unmark(&mut self) -> bool {
        let top = self.frames.len() - 1;
        let Some((_, begun)) = self.marks.pop_if(|mark| mark.0 as usize == top) else { return false };
        if top > 0 { self.mark(top - 1, begun); }
        true
    }

    #[cfg(test)]
    fn storage(&self) -> usize {
        let slots = self.slots.capacity() + self.best.as_ref().map_or(0, |(_, slots)| slots.capacity());
        self.frames.capacity() * size_of::<Frame>()
            + self.marks.capacity() * size_of::<(u32, u32)>()
            + self.undo.capacity() * size_of::<(u32, usize)>()
            + slots * size_of::<usize>()
            + self.memo.as_ref().map_or(0, Memo::bytes)
    }

    /// The end of a match at POS, its groups left in `slots`.
    pub(crate) fn candidate(&mut self, subject: &Subject<'_>, more: bool, pos: usize) -> Result<Option<usize>, Stop> {
        let program = &subject.pattern.program;
        #[cfg(test)]
        { self.tried += 1; }
        // The bytes a filter has passed over are cheap, but not free.
        self.fuel -= 1 + (pos.abs_diff(self.at) / 64).cast_signed() as i64;
        self.at = pos;
        if !self.filters_off() && pos < subject.stop && !program.first[0].has(subject.text[pos]) {
            // Many in a row must still hear `C-g`.
            self.breathe(subject)?;
            return Ok(None);
        }
        self.reset();
        let reader = subject.reader();
        let exact = reader.translate.is_none() && (program.ascii || subject.pattern.multibyte() == reader.multibyte);
        let mut machine = Machine { matcher: self, program, subject, reader, more, exact };
        let mut end = if machine.matcher.memo.is_some() { machine.run::<true>(0, pos) } else { machine.run::<false>(0, pos) };
        if let End::Record(pc, d) = end {
            machine.matcher.start_record(program);
            // What was tried before may have failed for its path alone.
            if let Some(top) = machine.matcher.frames.len().checked_sub(1) { machine.matcher.mark(top, 0); }
            end = machine.run::<true>(pc, d);
        }
        match end {
            End::Found(end) => {
                // Slots no instruction names: the whole match is the first group.
                self.slots[..2].copy_from_slice(&[pos, end]);
                Ok(Some(end))
            }
            End::Stopped(stop) => Err(stop),
            End::Failed | End::Record(..) => Ok(None),
        }
    }

    /// Forget the candidate before this one.
    #[inline]
    fn reset(&mut self) {
        self.frames.clear();
        self.undo.clear();
        self.marks.clear();
        self.best = None;
        if self.dirty {
            gap::step(self.slots.len() / 8);
            self.slots.fill(UNSET);
            self.fuel -= slot_work(self.slots.len());
            self.dirty = false;
        }
    }

    /// Where the match just found lies, then each group of it.
    pub(crate) fn groups(&self) -> impl Iterator<Item = Option<(usize, usize)>> + '_ {
        self.slots[..2 * (self.groups + 1)].chunks_exact(2)
            .map(|group| (group[0] != UNSET && group[1] != UNSET).then_some((group[0], group[1])))
    }
}

/// The work a search may do that has seen so many BYTES and passed at most
/// LONGEST in a bounded loop.
pub(super) fn work_limit(program: &Program, bytes: u64, longest: u64) -> u64 {
    // The record spares no visit of a bounded loop its characters. What a
    // pattern allows counts only once the text has had it.
    let (runs, chars) = program.runs;
    let steps = (program.states + program.insts.len()) as u64 + chars.min(runs.saturating_mul(longest));
    let bytes = bytes + 1024;
    if program.backrefs { return BACKREF_WORK.saturating_add(BACKREF_WORK_PER_BYTE.saturating_mul(bytes)); }
    let most = MOST_WORK.saturating_add(MOST_WORK_PER_BYTE.saturating_mul(bytes));
    WORK_PER_STATE.saturating_mul(steps).saturating_mul(bytes).min(most)
}

/// Why a search cannot go on as it does.
enum Spent {
    Stop(Stop),
    /// It has done more work than an ordinary one: start the record.
    Plain,
}

struct Machine<'a> {
    matcher: &'a mut Matcher,
    program: &'a Program,
    subject: &'a Subject<'a>,
    reader: Reader<'a>,
    /// More text follows `subject.stop`.
    more: bool,
    /// Literals compare as bytes.
    exact: bool,
}

/// `Break` ends the run.
type Flow<T> = Result<T, End>;

impl From<Stop> for End {
    fn from(stop: Stop) -> Self {
        Self::Stopped(stop)
    }
}

impl Machine<'_> {
    // SMELL(long-function): one arm per instruction, each a line or two or a
    // call, and splitting them costs the loop its registers.
    #[expect(clippy::too_many_lines, reason = "one arm per instruction, each a line or two or a call")]
    fn run<const RECORD: bool>(&mut self, mut pc: usize, mut d: usize) -> End {
        let program = self.program;
        let text = self.subject.text;
        let stop = self.subject.stop;
        macro_rules! flow {
            ($e:expr) => { match $e { Ok(value) => value, Err(end) => return end } };
        }
        loop {
            gap::step(1);
            self.matcher.fuel -= 1;
            // Here every path passes, so none escapes it.
            if self.matcher.fuel < 0 { flow!(self.refuel(pc, d)); }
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
                    Inst::Jump(to) => pc = to as usize,
                    Inst::Save(slot) => {
                        flow!(self.set(slot, d));
                        pc += 1;
                    }
                    Inst::Open(slot) => {
                        flow!(self.set(slot, d));
                        if program.begun != 0 { flow!(self.set(slot + program.begun, self.matcher.undo.len())); }
                        pc += 1;
                    }
                    Inst::Check { slot, exit } => {
                        pc = if self.matcher.slots[slot as usize] == d {
                            if RECORD && program.begun != 0 { self.keep_private(slot + program.begun); }
                            exit as usize
                        } else {
                            pc + 1
                        };
                    }
                    Inst::Clear(slot) => {
                        flow!(self.set(slot, UNSET));
                        pc += 1;
                    }
                    Inst::Zero(slot) => {
                        flow!(self.set(slot, 0));
                        pc += 1;
                    }
                    Inst::Need { slot, min, body } => {
                        pc = if self.matcher.slots[slot as usize] < usize::from(min) { body as usize } else { pc + 1 };
                    }
                    Inst::Full { slot, max, exit } => {
                        pc = if self.matcher.slots[slot as usize] >= usize::from(max) { exit as usize } else { pc + 1 };
                    }
                    Inst::Inc { slot, limit } => {
                        let count = self.matcher.slots[slot as usize];
                        if count < usize::from(limit) { flow!(self.set(slot, count + 1)); }
                        pc += 1;
                    }
                    Inst::Assert(assertion) => {
                        go = self.subject.holds(assertion, d);
                        pc += 1;
                    }
                    Inst::Backref(group) => {
                        (go, d) = flow!(self.backref(usize::from(group), d));
                        pc += 1;
                    }
                    Inst::Match => {
                        if self.more && d >= stop { return self.wants_more(); }
                        if !program.posix || d >= stop { return End::Found(d); }
                        if self.matcher.best.as_ref().is_none_or(|&(end, _)| d > end) {
                            gap::step(program.slots / 8);
                            self.matcher.fuel -= slot_work(program.slots);
                            self.matcher.best = Some((d, self.matcher.slots.clone()));
                        }
                        go = false;
                    }
                    Inst::Fail => go = false,
                }
            }
            if !go {
                if self.more && d >= stop { return self.wants_more(); }
                (pc, d) = flow!(self.retry::<RECORD>());
            }
        }
    }

    /// The answer depends on what follows the window.
    fn wants_more(&self) -> End {
        End::Stopped(Stop::More(self.matcher.at))
    }

    /// Account for a quantum of work, off the fast path.
    #[cold]
    #[inline(never)]
    fn refuel(&mut self, pc: usize, d: usize) -> Flow<()> {
        self.matcher.check(self.subject, d).map_err(|spent| match spent {
            Spent::Stop(stop) => End::Stopped(stop),
            Spent::Plain => End::Record(pc, d),
        })
    }

    /// The matches to try next, or the end of the candidate.
    #[inline]
    fn retry<const RECORD: bool>(&mut self) -> Flow<(usize, usize)> {
        loop {
            let Some(&frame) = self.matcher.frames.last() else {
                let Some((end, slots)) = self.matcher.best.take() else { return Err(End::Failed) };
                self.matcher.slots = slots;
                return Err(End::Found(end));
            };
            let private = RECORD && self.matcher.unmark();
            while self.matcher.undo.len() > frame.undo as usize {
                gap::step(1);
                let (slot, value) = self.matcher.undo.pop().expect("longer than the mark");
                self.matcher.slots[slot as usize] = value;
            }
            gap::step(1);
            if frame.lo == BRANCH {
                self.matcher.frames.pop();
                return Ok((frame.pc as usize, frame.d));
            }
            if RECORD && frame.lo == VISIT {
                self.matcher.frames.pop();
                if !private { self.matcher.record(frame.pc as usize, frame.d); }
                self.matcher.fuel -= 1;
                self.matcher.breathe(self.subject)?;
                continue;
            }
            if let Some(d) = self.next_exit::<RECORD>(frame, private)? {
                return Ok((frame.pc as usize + 1, d));
            }
        }
    }

    #[inline]
    fn push(&mut self, pc: usize, d: usize, lo: usize) -> Flow<()> {
        let matcher = &mut *self.matcher;
        if matcher.frames.len() == matcher.frames.capacity() { grow(&mut matcher.frames)?; }
        #[expect(clippy::cast_possible_truncation, reason = "both are bounded far below 2^32")]
        matcher.frames.push(Frame { pc: pc as u32, undo: matcher.undo.len() as u32, d, lo });
        Ok(())
    }

    /// Change a slot, so that the choices made before can restore it.
    #[inline]
    fn set(&mut self, slot: u32, value: usize) -> Flow<()> {
        let matcher = &mut *self.matcher;
        matcher.dirty = true;
        let old = std::mem::replace(&mut matcher.slots[slot as usize], value);
        if !matcher.frames.is_empty() {
            if matcher.undo.len() == matcher.undo.capacity() { grow(&mut matcher.undo)?; }
            matcher.undo.push((slot, old));
        }
        Ok(())
    }

    /// A loop is left without another iteration here, since it has begun one
    /// here, with as many slots saved as BEGUN holds. With other counts around
    /// it, that one was another state: what fails since then may match on a
    /// path without it.
    fn keep_private(&mut self, begun: u32) {
        let begun = index(self.matcher.slots[begun as usize]);
        if let Some(top) = self.matcher.frames.len().checked_sub(1) { self.matcher.mark(top, begun); }
    }

    fn state(&self, node: Node) -> usize {
        let (from, to) = node.counters;
        let counts = self.program.counters[from as usize..to as usize].iter();
        node.base as usize + counts.map(|&(slot, stride)| self.matcher.slots[slot as usize] * stride as usize).sum::<usize>()
    }

    /// Whether to try the state at PC and D, or it has failed before.
    #[inline]
    fn arrive(&mut self, pc: usize, d: usize) -> Flow<bool> {
        let node = self.program.nodes[pc];
        if node.base == NO_NODE { return Ok(true); }
        let state = self.state(node);
        if self.matcher.failed(state, d) { return Ok(false); }
        if self.program.reentrant {
            self.push(state, d, VISIT)?;
        } else {
            self.matcher.record(state, d);
        }
        Ok(true)
    }

    #[inline]
    fn literal(&mut self, literal: &[u8], d: usize) -> (bool, usize) {
        let text = &self.subject.text[d..self.subject.stop.max(d)];
        if self.exact {
            if let Some(window) = text.get(..literal.len()) {
                // Most differ early: only a long one that agrees is dear.
                if literal.len() > LONG_LITERAL && window[..LONG_LITERAL] == literal[..LONG_LITERAL] {
                    gap::step(literal.len() / 16);
                    self.matcher.fuel -= (literal.len() / LONG_LITERAL).cast_signed() as i64;
                }
                return if window == literal { (true, d + literal.len()) } else { (false, d) };
            }
            // Report the end of the text only if all before it matched.
            return (false, if self.more && literal.starts_with(text) { d + text.len() } else { d });
        }
        let (same, end) = self.folded_literal(literal, d);
        self.matcher.fuel -= ((end - d) / 4).cast_signed() as i64;
        (same, end)
    }

    fn folded_literal(&self, literal: &[u8], mut d: usize) -> (bool, usize) {
        let Subject { text, stop, pattern, .. } = *self.subject;
        let mut at = 0;
        while at < literal.len() {
            gap::step(1);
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
            let Some((code, len)) = text_char(text, d, self.reader.multibyte) else { return (false, d) };
            if !char_equal(&self.reader, code, wanted) { return (false, d); }
            (at, d) = (at + width, d + len);
        }
        (true, d)
    }

    /// Whether the text at D repeats GROUP. It spans as many bytes, as in
    /// GNU, even where characters of other lengths fold together.
    fn backref(&mut self, group: usize, d: usize) -> Flow<(bool, usize)> {
        let text = self.subject.text;
        let (start, end) = (self.matcher.slots[2 * group], self.matcher.slots[2 * group + 1]);
        let Some(captured) = (start != UNSET && end != UNSET).then(|| text.get(start..end)).flatten() else { return Ok((false, d)) };
        let next = d + captured.len();
        if next > self.subject.stop { return Ok((false, self.subject.stop.max(d))); }
        let window = &text[d..next];
        let mut same = true;
        for (a, b) in captured.chunks(STRETCH).zip(window.chunks(STRETCH)) {
            gap::step(a.len() / 16);
            self.matcher.fuel -= (a.len() / 128).cast_signed() as i64;
            same = a == b;
            if !same { break; }
            self.matcher.breathe(self.subject)?;
        }
        Ok((same || (self.reader.translate.is_some() && self.folds_to(captured, window)?), next))
    }

    /// Whether A and B are the same characters but for their case.
    fn folds_to(&mut self, a: &[u8], b: &[u8]) -> Flow<bool> {
        let (mut at, mut other, mut seen) = (0, 0, 0usize);
        loop {
            gap::step(1);
            let multibyte = self.reader.multibyte;
            let (Some((x, width)), Some((y, wide))) = (text_char(a, at, multibyte), text_char(b, other, multibyte)) else {
                return Ok(at == a.len() && other == b.len());
            };
            if x != y && re_tr(self.reader.translate, x) != re_tr(self.reader.translate, y) { return Ok(false); }
            (at, other, seen) = (at + width, other + wide, seen + 1);
            if seen.is_multiple_of(STRETCH) { self.subject.poll()?; }
            if seen.is_multiple_of(4) { self.matcher.fuel -= 1; }
        }
    }
}

#[cold]
#[inline(never)]
fn grow<T>(stack: &mut Vec<T>) -> Flow<()> {
    let len = stack.len();
    if len >= STACK_LIMIT { return Err(End::Stopped(Stop::GaveUp(STACK_FULL))); }
    stack.reserve_exact(len.max(64).min(STACK_LIMIT - len));
    Ok(())
}
