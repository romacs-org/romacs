//! Every path of the program at once, a character at a time: what a search
//! that takes long goes on in, linear in the text whatever the pattern.
//!
//! At each position the program runs from each path that got there, the best
//! first, by the rules and instructions of the backtracker. But where an
//! instruction would read a character, the path stops, to go on at the next
//! position if the character fits; and a state reached before at this
//! position is not tried again, since the better path has it. So the paths
//! left are at most the program's states, in order, and the first to match
//! ends those after it. A start is one more path: last in a forward search,
//! first in a backward one, which wants the match that starts furthest on.

use super::super::gap;
use super::super::program::{Inst, Mode, NO_NODE, Node};
use super::super::search::Found;
use super::super::facts::text_char;
use super::{End, FREE_WORK, Flow, Machine, Matcher, Pace, STACK_KEPT, STRETCH, Stop, UNSET, slot_work};
use std::ops::Range;

/// The least a backward search looks back at once.
const BACK: usize = 64;
/// How far a scan looks back first: that costs it as much as BACK does paths.
const SPAN: usize = 1 << 12;
/// Bytes a scan for the next start passes between looks for `C-g`.
const FAR: usize = 1 << 16;

/// Where a path goes on, after so many bytes of a literal or characters of a
/// one-character loop there, and the start it came from.
#[derive(Clone, Copy)]
pub(super) struct Path {
    pc: u32,
    passed: u32,
    start: usize,
    /// Its slots in the pool.
    slots: u32,
}

/// No slot is set.
const BLANK: u32 = u32::MAX;
/// The slots are in no block: one was set since.
pub(super) const CHANGED: u32 = u32::MAX - 1;
/// Slots allocated at once.
const CHUNK: usize = 1 << 12;

/// The slots of the paths, in blocks. Paths that have set the same ones share
/// a block. Once all paths at a position have gone on, a block they had is free
/// unless one got it again: that is seen in one place, however each ended.
#[derive(Default)]
struct Pool {
    chunks: Vec<Box<[usize]>>,
    /// The step a path last got each block in, or it was freed.
    used: Vec<u32>,
    free: Vec<u32>,
    width: usize,
}

impl Pool {
    fn renew(&mut self, width: usize) {
        if self.width != width { *self = Self { width, ..Self::default() }; }
        self.used.clear();
        self.free.clear();
    }

    fn place(&self, block: usize) -> (usize, Range<usize>) {
        let each = (CHUNK / self.width).max(1);
        let at = block % each * self.width;
        (block / each, at..at + self.width)
    }

    fn get(&self, block: u32) -> &[usize] {
        let (chunk, at) = self.place(block as usize);
        &self.chunks[chunk][at]
    }

    /// A block with a copy of SLOTS, for a path to get at STEP.
    fn add(&mut self, slots: &[usize], step: u32) -> u32 {
        let block = self.free.pop().unwrap_or_else(|| {
            self.used.push(step);
            super::super::program::index(self.used.len() - 1)
        });
        let (chunk, at) = self.place(block as usize);
        if chunk == self.chunks.len() { self.chunks.push(vec![0; (CHUNK / self.width).max(1) * self.width].into()); }
        self.chunks[chunk][at].copy_from_slice(slots);
        block
    }

    /// A path gets BLOCK at STEP.
    fn keep(&mut self, block: u32, step: u32) {
        if block != BLANK { self.used[block as usize] = step; }
    }

    /// Those of PATHS, which had their blocks before STEP, are done with them.
    fn release(&mut self, paths: &[Path], step: u32) {
        for path in paths {
            if path.slots != BLANK && self.used[path.slots as usize] != step {
                self.used[path.slots as usize] = step;
                self.free.push(path.slots);
            }
        }
    }
}

#[derive(Default)]
pub(super) struct Crowd {
    /// Paths are being followed at once.
    pub(super) on: bool,
    /// Only where they go matters: they keep no slots.
    pub(super) blind: bool,
    /// The starts of this window decided so.
    pub(super) tried: Range<usize>,
    /// How far back to look next.
    back: usize,
    now: Vec<Path>,
    next: Vec<Path>,
    pool: Pool,
    /// The block that holds the slots as they are.
    pub(super) held: u32,
    /// Where the paths are, and those they go to.
    here: usize,
    /// Where the next paths are.
    at: usize,
    /// The step each state was last reached in.
    reached: Vec<u32>,
    step: u32,
    /// The slots of the best match.
    best: Vec<usize>,
}

impl Crowd {
    pub(super) fn renew(&mut self) {
        self.on = false;
        self.back = 0;
    }

    /// What is known of another window does not hold here.
    pub(super) fn enter(&mut self) {
        self.tried = 0..0;
    }

    /// The slots are again as in block HELD. Where the paths are.
    pub(super) fn back_to(&mut self, held: usize) -> usize {
        self.held = u32::try_from(held).unwrap_or(CHANGED);
        self.here
    }

    /// Nothing is reached yet at the next position.
    fn advance(&mut self, states: usize) {
        self.next.clear();
        if self.step == u32::MAX - 1 || self.reached.len() < states {
            self.reached.clear();
            self.reached.resize(states, 0);
            // The paths' blocks are of the last step still.
            self.pool.used.fill(0);
            self.step = 0;
        }
        self.step += 1;
    }

    /// Bring the paths at PLACES to D, blind.
    pub(super) fn gather(&mut self, states: usize, d: usize, places: &[(u32, u32)]) {
        self.advance(states);
        self.blind = true;
        self.held = CHANGED;
        self.now.clear();
        self.now.extend(places.iter().map(|&(pc, passed)| Path { pc, passed, start: d, slots: BLANK }));
    }

    /// The PLACES the paths have gone to, and where that is in the text, if any
    /// has gone on.
    pub(super) fn scattered(&self, places: &mut Vec<(u32, u32)>) -> Option<usize> {
        places.clear();
        places.extend(self.next.iter().map(|path| (path.pc, path.passed)));
        (!places.is_empty()).then_some(self.at)
    }

    pub(super) fn shrink(&mut self) {
        for paths in [&mut self.now, &mut self.next] {
            paths.clear();
            if paths.capacity() > STACK_KEPT { *paths = Vec::new(); }
        }
        if self.pool.chunks.len() * CHUNK.max(self.pool.width) > STACK_KEPT { self.pool = Pool::default(); }
        if self.reached.len() > STACK_KEPT { self.reached = Vec::new(); }
    }

    #[cfg(test)]
    pub(super) fn bytes(&self) -> usize {
        [&self.now, &self.next].map(|paths| paths.capacity() * size_of::<Path>()).iter().sum::<usize>()
            + self.pool.chunks.iter().map(|chunk| chunk.len() * 8).sum::<usize>() + (self.pool.used.capacity() + self.pool.free.capacity()) * 4
            + self.reached.capacity() * 4 + self.best.capacity() * 8
    }
}

impl Matcher {
    /// The starts from LOW to HIGH have been looked at together, and the text
    /// up to D for that.
    pub(super) fn has_read(&mut self, low: usize, high: usize, d: usize) {
        // At least what this one read: then each decides as many bytes as the
        // one before it read, and all read at most three times the text, about
        // twice as measured. At least twice as far, so that they are few.
        self.crowd.back = (2 * (high - low)).max(d + 1 - low);
        self.at = low;
        self.saw(d);
    }
}

impl Machine<'_> {
    /// The match of the first start from POS to LAST that has one, among those
    /// decided before no path is left.
    #[cold]
    #[inline(never)]
    pub(super) fn together(&mut self, pos: usize, last: usize) -> Result<Option<Found>, Stop> {
        self.at_once();
        let before = self.matcher.work;
        let (low, high) = self.stretch_at(pos, last);
        let found = self.sweep(low, high, last >= pos);
        self.end_at_once(low);
        self.matcher.apart += self.matcher.work - before;
        found
    }

    /// Whether some match may start at POS, or for all a scan can say, at one
    /// of the starts to look at with it, up to LAST. Those before it have none.
    #[cold]
    #[inline(never)]
    pub(super) fn look_ahead(&mut self, pos: usize, last: usize) -> Result<bool, Stop> {
        self.at_once();
        let before = self.matcher.work;
        let seen = if last >= pos { self.scan_on(pos, last) } else { self.scan_back(pos, last) };
        self.end_at_once(pos);
        self.matcher.apart += self.matcher.work - before;
        let (tried, some) = seen?;
        let first = if last >= pos { some.contains(&pos) } else { tried.is_empty() };
        let matcher = &mut *self.matcher;
        (matcher.crowd.tried, matcher.scan.some) = (tried, some);
        // The first of them does again what it had done.
        matcher.scan.free = matcher.work - matcher.apart + FREE_WORK;
        // What only the scan has read, up to where attempts go on, allows them
        // nothing.
        let next = if last >= pos { matcher.scan.some.start.max(pos) } else { pos.min(matcher.crowd.tried.start) };
        if !(matcher.read.start..=matcher.read.end).contains(&next) {
            matcher.covered += matcher.read.len() as u64;
            matcher.read = next..next;
        }
        Ok(first)
    }

    /// The starts from POS to LAST that have no match, and those which may.
    fn scan_on(&mut self, pos: usize, last: usize) -> Result<(Range<usize>, Range<usize>), Stop> {
        Ok(match self.scan(pos, last) {
            // A start past the stop is out of its sight.
            Ok(None) => (pos..last.min(self.subject.stop.max(pos)) + 1, 0..0),
            Ok(Some((idle, d))) => {
                let some = self.narrow(idle, d.min(last), true)?;
                (pos..some.start, some)
            }
            Err(End::Stopped(stop)) => return Err(stop),
            Err(_) => (0..0, pos..usize::MAX),
        })
    }

    /// The same backward, from POS down to LAST: more at a time while there
    /// are none. Each time may read to the end of the text, but they are few.
    fn scan_back(&mut self, pos: usize, last: usize) -> Result<(Range<usize>, Range<usize>), Stop> {
        let (mut high, mut span) = (pos, SPAN);
        loop {
            let low = self.char_from(if high - last <= span { last } else { high - span }, high);
            match self.may_start(low, high) {
                Ok(None) if low == last => return Ok((low..pos + 1, 0..0)),
                Ok(None) => (high, span) = (self.char_before(low), 4 * span),
                Err(End::Stopped(stop)) => return Err(stop),
                seen => {
                    let some = if seen.is_ok() { self.narrow(low, high, false)? } else { low..high + 1 };
                    return Ok((some.end..pos + 1, some));
                }
            }
        }
    }

    /// Of the starts from LOW to HIGH, some of which may have a match, the few
    /// to try, FORWARD or backward: those before them have none. Forward the
    /// paths read a stretch once, backward again and again.
    fn narrow(&mut self, mut low: usize, mut high: usize, forward: bool) -> Result<Range<usize>, Stop> {
        while high - low > if forward { SPAN } else { BACK } {
            let middle = self.char_from(low + (high - low) / 2, high);
            let (from, to) = if forward { (low, self.char_before(middle)) } else { (middle, high) };
            match self.may_start(from, to) {
                Ok(Some(d)) => {
                    (low, high) = (from, to);
                    // To read so long a match takes more than to find its start.
                    if forward && d - to > to - from { break; }
                }
                // Then one of the others does.
                Ok(None) if forward => low = middle,
                Ok(None) => high = self.char_before(middle),
                Err(End::Stopped(stop)) => return Err(stop),
                Err(_) => break,
            }
        }
        Ok(low..high + 1)
    }

    /// Up to where a scan reads to see that a match may start from LOW to HIGH:
    /// which start has one, only the paths themselves can say. None if none has.
    fn may_start(&mut self, low: usize, high: usize) -> Result<Option<usize>, End> {
        let seen = self.scan(low, high);
        // The next is of other starts.
        self.matcher.scan.rest = None;
        match seen {
            Ok(some) => Ok(some.map(|(_, d)| d.max(high))),
            Err(End::Stopped(Stop::More(_))) => Ok(Some(self.subject.stop.max(high))),
            Err(end) => Err(end),
        }
    }

    /// From here on paths are followed at once.
    fn at_once(&mut self) {
        let matcher = &mut *self.matcher;
        matcher.settle(matcher.fuel);
        // What an attempt held is gone before the paths need room.
        matcher.drop_stacks();
        if !matcher.busy() { matcher.start_busy(self.program); }
        matcher.pace = Pace::Broke;
        matcher.crowd.on = true;
    }

    /// The starts from LOW on have been looked at so.
    fn end_at_once(&mut self, low: usize) {
        let matcher = &mut *self.matcher;
        matcher.crowd.on = false;
        matcher.settle(matcher.fuel);
        matcher.dirty = true;
        matcher.at = low;
    }

    /// The starts to decide at once from POS on, up to LAST: backward, twice as
    /// many as the last time.
    fn stretch_at(&self, pos: usize, last: usize) -> (usize, usize) {
        if last >= pos { return (pos, last); }
        // A few bytes only for a test of where one look back meets the next.
        let shortest = if self.matcher.forced().is_some_and(|work| work > 0) { 2 } else { BACK };
        let back = self.matcher.crowd.back.max(shortest);
        (self.char_from(if pos - last <= 2 * back { last } else { pos - back }, pos), pos)
    }

    /// The match of the best start from LOW to HIGH, the first FORWARD and the
    /// last backward. Forward it ends where no path is left.
    fn sweep(&mut self, low: usize, high: usize, forward: bool) -> Result<Option<Found>, Stop> {
        let stop = self.subject.stop;
        let crowd = &mut self.matcher.crowd;
        crowd.now.clear();
        crowd.pool.renew(self.program.kept);
        crowd.held = CHANGED;
        let mut best = None;
        let mut d = low;
        loop {
            self.matcher.crowd.advance(self.program.states as usize);
            self.step(d, forward, high, &mut best)?;
            #[cfg(test)]
            self.keeps_the_promise();
            self.release()?;
            let crowd = &mut self.matcher.crowd;
            std::mem::swap(&mut crowd.now, &mut crowd.next);
            let idle = crowd.now.is_empty();
            if d >= stop || idle && (forward || d >= high) { break; }
            d = if idle { self.next_start(d + self.length(d), high)? } else { self.matcher.crowd.at };
        }
        let matcher = &mut *self.matcher;
        matcher.crowd.tried = low..if forward { d + 1 } else { high + 1 };
        matcher.has_read(low, high, d);
        if best.is_some() { matcher.slots.copy_from_slice(&matcher.crowd.best); }
        Ok(best)
    }

    /// The paths at this position have gone on: free the blocks they alone had.
    fn release(&mut self) -> Result<(), Stop> {
        if self.matcher.crowd.pool.used.is_empty() { return Ok(()); }
        let now = std::mem::take(&mut self.matcher.crowd.now);
        for some in now.chunks(STRETCH) {
            let crowd = &mut self.matcher.crowd;
            crowd.pool.release(some, crowd.step);
            self.matcher.spend(some.len());
            self.matcher.breathe(&self.subject)?;
        }
        self.matcher.crowd.now = now;
        Ok(())
    }

    /// There are no more paths than the program said there may be when it was
    /// compiled, at any instruction, and they take no more memory.
    #[cfg(test)]
    fn keeps_the_promise(&self) {
        let (program, crowd) = (self.program, &self.matcher.crowd);
        let mut at = std::collections::BTreeMap::new();
        for path in &crowd.next { *at.entry(path.pc as usize).or_insert(0) += 1; }
        for (pc, paths) in at {
            // The instruction before sent those that passed nothing here.
            let most = program.paths_at(pc) + pc.checked_sub(1).map_or(0, |pc| program.paths_at(pc));
            assert!(paths <= most, "{paths} paths at {pc}, not {most}: {:?}", program.insts);
        }
        // Another search may have left some, and each state has a word.
        let few = ((64 * STACK_KEPT).max(crowd.pool.width * 8) + crowd.reached.capacity() * 4) as u64;
        let bytes = crowd.bytes() as u64;
        assert!(bytes <= program.room() + few, "{bytes} bytes, {} promised", program.room());
        assert!(program.room() <= super::super::program::PATHS_ROOM);
    }

    /// The first position from NEXT on that a match can start at, at most HIGH
    /// and the end of what may be read.
    pub(super) fn next_start(&mut self, next: usize, high: usize) -> Result<usize, Stop> {
        let high = high.min(self.subject.stop);
        let text = &self.subject.text[..high];
        let (Some(scan), Some(rest)) = (&self.program.scan, text.get(next..)) else { return Ok(next.min(high)) };
        for (n, some) in rest.chunks(FAR).enumerate() {
            let found = scan.find::<false>(some);
            self.matcher.spend(found.unwrap_or(some.len()) / 16);
            if let Some(at) = found { return Ok(self.char_from(next + n * FAR + at, high)); }
            self.matcher.breathe(&self.subject)?;
        }
        Ok(high)
    }

    /// The length of the character at D.
    pub(super) fn length(&self, d: usize) -> usize {
        text_char(self.subject.text, d, self.reader.multibyte).map_or(1, |(_, len)| len)
    }

    /// The first position from LOW to HIGH that is not inside a character.
    fn char_from(&self, low: usize, high: usize) -> usize {
        let text = self.subject.text;
        (low..high).find(|&at| !self.reader.multibyte || text.get(at).is_none_or(|b| b & 0xC0 != 0x80)).unwrap_or(high)
    }

    /// Where the character before D begins.
    fn char_before(&self, d: usize) -> usize {
        let text = self.subject.text;
        (0..d).rev().find(|&at| !self.reader.multibyte || text[at] & 0xC0 != 0x80).unwrap_or(0)
    }

    /// Take every path at D one character on, and a new start with them.
    pub(super) fn step(&mut self, d: usize, forward: bool, high: usize, best: &mut Option<Found>) -> Result<(), Stop> {
        let begins = d <= high && (d >= self.subject.stop || self.program.first[0].has(self.subject.text[d]));
        let start = Path { pc: 0, passed: 0, start: d, slots: BLANK };
        self.matcher.crowd.here = d;
        if begins && !forward && self.advance(start, d, best)? { return Ok(()); }
        let now = std::mem::take(&mut self.matcher.crowd.now);
        let mut ended = false;
        for &path in &now {
            // The longest match may be a later path's of the same start.
            if ended && !(self.program.posix && best.is_some_and(|best| best.start == path.start)) { break; }
            ended |= self.advance(path, d, best)?;
            self.matcher.breathe(&self.subject)?;
        }
        self.matcher.crowd.now = now;
        if begins && forward && best.is_none() { self.advance(start, d, best)?; }
        self.matcher.fuel -= 1;
        self.matcher.breathe(&self.subject)
    }

    /// Run PATH from D until it would read past the character
    /// there. Whether it matches, as BEST then says.
    fn advance(&mut self, path: Path, d: usize, best: &mut Option<Found>) -> Result<bool, Stop> {
        let (kept, count) = (self.program.kept, self.program.slots);
        let matcher = &mut *self.matcher;
        matcher.at = path.start;
        if matcher.crowd.held != path.slots {
            if path.slots == BLANK { matcher.slots[..kept].fill(UNSET); } else { matcher.slots[..kept].copy_from_slice(matcher.crowd.pool.get(path.slots)); }
            matcher.crowd.held = path.slots;
            gap::step(kept / 8);
            matcher.fuel -= slot_work(kept);
        }
        // Every iteration began before the character just read.
        matcher.slots[kept..].fill(UNSET);
        gap::step(1 + (count - kept) / 8);
        matcher.fuel -= 1 + slot_work(count - kept);
        // A match leaves its choices.
        matcher.frames.clear();
        matcher.undo.clear();
        let end = match self.resume(path, d) {
            Ok(Some(pc)) => self.run::<true>(pc, d),
            Ok(None) => End::Failed,
            Err(end) => end,
        };
        match end {
            End::Failed => Ok(false),
            End::Stopped(stop) => Err(stop),
            End::Spent | End::Full => unreachable!("a program that can run so long at one position is `alone`"),
            End::Found(end) => {
                if best.is_none_or(|best| best.start != path.start || end > best.end) {
                    *best = Some(Found { start: path.start, end });
                    self.matcher.crowd.best.clone_from(&self.matcher.slots);
                }
                Ok(true)
            }
        }
    }

    /// Where to run on from for a path in the middle of a literal or a loop,
    /// if anywhere.
    fn resume(&mut self, Path { pc, passed, .. }: Path, d: usize) -> Flow<Option<usize>> {
        let pc = pc as usize;
        if passed == 0 { return Ok(Some(pc)); }
        if matches!(self.program.insts[pc], Inst::Lit { .. }) {
            self.step_literal(pc, passed as usize, d)?;
            return Ok(None);
        }
        // Of the counts of a loop, only the last of one without a most is
        // reached from two others.
        if matches!(self.program.insts[pc], Inst::Run { max: 0, .. }) && !self.arrive(pc, passed as usize, d) { return Ok(None); }
        if self.step_loop(pc, passed as usize, d)? { return Ok(Some(pc + 1)); }
        Ok(None)
    }

    /// Whether the state at PC, PASSED characters into it, is new at D.
    #[inline]
    pub(super) fn arrive(&mut self, pc: usize, passed: usize, d: usize) -> bool {
        let node = self.program.nodes[pc];
        if node.base == NO_NODE { return true; }
        let (counts, begun) = self.around(node, d);
        let level = if begun == 0 { 0 } else { node.all as usize + node.counts as usize * (begun - 1) };
        self.reach(node.base as usize + node.counts as usize * passed + counts + level)
    }

    /// Whether no path has gone on yet from the loop over one character at PC.
    /// It is reached once for each number of iterations that began here, but
    /// they no longer matter past a character.
    fn goes_on(&mut self, pc: usize, d: usize) -> bool {
        let node = self.program.nodes[pc];
        if node.begun == 0 { return true; }
        let (counts, _) = self.around(node, d);
        self.reach(node.base as usize + node.all as usize + node.counts as usize * node.begun as usize + counts)
    }

    fn reach(&mut self, state: usize) -> bool {
        let crowd = &mut self.matcher.crowd;
        std::mem::replace(&mut crowd.reached[state], crowd.step) != crowd.step
    }

    /// What the loops around NODE have counted, as one number, and how many of
    /// them began their iteration at D, if that matters there.
    #[inline]
    fn around(&mut self, node: Node, d: usize) -> (usize, usize) {
        let (mut within, mut here) = (node.within, node.begun > 0);
        let (mut counts, mut begun, mut asked) = (0, 0, 0);
        while (here || node.counts > 1) && let Some(of) = self.program.scopes.get(within as usize) {
            asked += 1;
            let value = self.matcher.slots[of.slot as usize];
            if of.stride > 0 {
                counts += of.stride as usize * value;
            } else {
                here = here && value == d;
                begun += usize::from(here);
            }
            within = of.outside;
        }
        self.matcher.spend(asked);
        (counts, begun)
    }

    /// Go on at PC, after PASSED of it, at the next position AT.
    pub(super) fn carry(&mut self, pc: usize, passed: usize, at: usize) {
        let matcher = &mut *self.matcher;
        let crowd = &mut matcher.crowd;
        if crowd.held == CHANGED {
            let slots = &matcher.slots[..self.program.kept];
            crowd.held = crowd.pool.add(slots, crowd.step);
            gap::step(slots.len() / 8);
            // The choices left since the last change have the same ones.
            let undone = matcher.undo.len();
            for frame in matcher.frames.iter_mut().rev().take_while(|frame| frame.undo as usize == undone && frame.d == CHANGED as usize) {
                gap::step(1);
                frame.d = crowd.held as usize;
            }
            matcher.fuel -= slot_work(slots.len());
        }
        crowd.pool.keep(crowd.held, crowd.step);
        #[expect(clippy::cast_possible_truncation, reason = "both are bounded far below 2^32")]
        crowd.next.push(Path { pc: pc as u32, passed: passed as u32, start: matcher.at, slots: crowd.held });
        debug_assert!(crowd.next.len() == 1 || crowd.at == at, "every path reads the same character");
        crowd.at = at;
    }

    /// Pass the character of the literal at PC after PASSED bytes of it.
    pub(super) fn step_literal(&mut self, pc: usize, passed: usize, d: usize) -> Flow<()> {
        let Inst::Lit { at, len } = self.program.insts[pc] else { return Ok(()) };
        if self.subject.more && d >= self.subject.stop { return Err(self.wants_more()); }
        let literal = &self.program.pool[at as usize..(at + len) as usize];
        let Some((width, size)) = self.literal_char(literal, passed, d) else { return Ok(()) };
        if passed + width == literal.len() { self.carry(pc + 1, 0, d + size); } else { self.carry(pc, passed + width, d + size); }
        Ok(())
    }

    /// Stay in the one-character loop at PC, which has PASSED so many, for
    /// another. Whether it may end here.
    pub(super) fn step_loop(&mut self, pc: usize, passed: usize, d: usize) -> Flow<bool> {
        let Inst::Run { min, max, mode, .. } = self.program.insts[pc] else { return Ok(false) };
        let ends = passed >= usize::from(min);
        let goes = max == 0 || passed < usize::from(max);
        if goes {
            if ends && mode == Mode::Lazy { self.push_step(pc, passed)?; } else { self.pass_another(pc, passed, d)?; }
        }
        Ok(ends)
    }

    /// Leave a choice, with the block of the slots.
    pub(super) fn push_step(&mut self, pc: usize, lo: usize) -> Flow<()> {
        let held = self.matcher.crowd.held as usize;
        self.push(pc, held, lo)
    }

    /// Pass another character of the loop at PC.
    pub(super) fn pass_another(&mut self, pc: usize, passed: usize, d: usize) -> Flow<()> {
        let Inst::Run { class, min, max, .. } = self.program.insts[pc] else { return Ok(()) };
        if passed == 0 && !self.goes_on(pc, d) { return Ok(()); }
        if d >= self.subject.stop { return if self.subject.more { Err(self.wants_more()) } else { Ok(()) }; }
        let len = self.program.classes[class as usize].step(&self.reader, self.subject.text, d);
        if len == 0 { return Ok(()); }
        // Past its least, a loop without a most is in one state.
        let passed = if max == 0 { (passed + 1).min(usize::from(min)) } else { passed + 1 };
        self.carry(pc, passed, d + len);
        Ok(())
    }
}
