//! Whether a match starts in a stretch of the text, without saying which: all
//! a long search needs to know of a text that has none.
//!
//! The paths of [`lockstep`](super::lockstep) again, but only as a set. Whether
//! some path matches depends neither on their order, nor on where each began,
//! nor on its groups. So a set of them is a state, and where the next character
//! takes it depends on that character's kind alone ([`super::kinds`]). Each
//! such transition is made once, by [`Machine::step`], and then read.
//!
//! Where a match shows, it starts no earlier than the last place at which no
//! path was under way. From there on the search goes on as it would without.

use super::super::gap;
use super::super::facts::Behind;
use super::super::program::Program;
use super::kinds::{Kinds, Map, UNKNOWN};
use super::{End, Machine, STRETCH, Stop};
use std::ops::Range;

/// States, the paths of all of them and the places to find them by: with 64
/// kinds, 256 KB, which holds what any pattern in use needs.
const STATES: usize = 1 << 10;
const PATHS: usize = 1 << 13;
const PLACES: usize = 1 << 11;
const KINDS: usize = 64;
/// Transitions whose storage is kept for the next search.
const KEPT: usize = 1 << 13;
/// Paths of one state: with more, few states would be left room.
const WIDEST: usize = 1 << 11;
/// Characters each state must have served since the start or the last time all
/// were dropped, for that to be worth doing again.
const WORTH: usize = 16;
/// With no path under way for so long, the next start is best looked for by
/// what it begins with.
const LONG: usize = 256;

/// A transition not made yet.
const ASK: u16 = 0;
/// A match ends before the character.
const MATCH: u16 = 1;
/// No path is left, and no start joins.
const DEAD: u16 = 2;
/// No path is under way, but a start joins: one for each [`Behind`].
const IDLE: u16 = 3;
/// The others.
const LIVE: u16 = IDLE + 8;

/// A path without its start and slots.
type Place = (u32, u32);

#[derive(Clone, Default)]
struct State {
    paths: Range<usize>,
    behind: Behind,
    /// A start joins at each character.
    joins: bool,
    /// The kinds of character that lead from it to itself, a bit for each.
    stays: u64,
}

/// How far a scan came in one window, to go on in the next.
#[derive(Clone, Copy)]
pub(super) struct Rest {
    /// Places in the whole text: no match starts before the first, and all is
    /// read up to the second.
    from: usize,
    at: usize,
    state: u16,
}

#[derive(Default)]
pub(super) struct Scan {
    pub(super) kinds: Kinds,
    /// Where each kind of character leads from each state.
    rows: Vec<u16>,
    states: Vec<State>,
    paths: Vec<Place>,
    places: Vec<u16>,
    /// The state being looked up.
    wanted: Vec<Place>,
    /// Characters read since all states were dropped, and how often they were.
    read: usize,
    drops: u32,
    begun: bool,
    /// The states are of no use to this search.
    off: bool,
    pub(super) rest: Option<Rest>,
    /// What attempts and scans had spent when the last one ended.
    pub(super) spent: u64,
    /// Some of these starts has a match, as a scan has shown.
    pub(super) some: Range<usize>,
    /// The states a test leaves room for, beside those without paths.
    #[cfg(test)]
    pub(crate) room: Option<usize>,
}

impl Scan {
    /// Another search begins.
    pub(super) fn renew(&mut self) {
        // Keep little for it.
        if self.rows.capacity().max(4 * self.paths.capacity()) > KEPT { self.rows = Vec::new(); self.paths = Vec::new(); }
        (self.begun, self.off, self.rest, self.spent) = (false, false, None, 0);
    }

    /// Another window: a place in it is another one.
    pub(super) fn enter(&mut self) {
        self.some = 0..0;
    }

    pub(super) fn goes_on(&self) -> bool {
        self.rest.is_some()
    }

    /// Whether to ask before a start at POS is tried further.
    pub(super) fn helps(&self, program: &Program, pos: usize) -> bool {
        !self.off && !program.alone && program.scans && !self.some.contains(&pos) && self.room() != Some(0)
    }

    #[inline]
    #[cfg_attr(not(test), expect(clippy::unused_self, reason = "only a test sets one"))]
    fn room(&self) -> Option<usize> {
        #[cfg(test)]
        return self.room;
        #[cfg(not(test))]
        None
    }

    /// The states there may be.
    fn most(&self) -> usize {
        self.room().map_or(STATES, |room| usize::from(LIVE) + room)
    }

    /// Whether the states have served enough to be dropped and made again.
    fn pays(&self) -> bool {
        self.room().is_some() || self.read >= WORTH * self.states.len()
    }

    /// Drop all states.
    fn clear(&mut self) {
        self.paths.clear();
        self.states.clear();
        self.states.resize(usize::from(LIVE), State::default());
        for behind in 0..8 { self.states[usize::from(IDLE) + usize::from(behind)] = State { behind: Behind(behind), joins: true, ..State::default() }; }
        self.rows.clear();
        self.rows.resize(usize::from(LIVE) * KINDS, ASK);
        self.places.clear();
        self.places.resize(PLACES, 0);
        self.read = 0;
        self.drops += 1;
    }

    /// The number of the state with the paths `wanted`. None if there is no room.
    fn number(&mut self, behind: Behind, joins: bool) -> Option<u16> {
        if self.wanted.is_empty() { return Some(if joins { IDLE + u16::from(behind.0) } else { DEAD }); }
        self.wanted.sort_unstable();
        self.wanted.dedup();
        let start = u64::from(behind.0) << 1 | u64::from(joins);
        let hash = self.wanted.iter().fold(start, |hash, &(pc, passed)| {
            (hash.rotate_left(5) ^ (u64::from(pc) << 32 | u64::from(passed))).wrapping_mul(0x517c_c1b7_2722_0a95)
        });
        let mut place = (hash >> 53) as usize;
        while let Some(state) = Some(self.places[place]).filter(|&state| state != 0) {
            let known = &self.states[usize::from(state)];
            if (known.behind, known.joins) == (behind, joins) && self.paths[known.paths.clone()] == self.wanted { return Some(state); }
            place = (place + 1) % PLACES;
        }
        let (new, from) = (self.states.len(), self.paths.len());
        if new >= self.most() || from + self.wanted.len() > PATHS { return None; }
        self.paths.extend_from_slice(&self.wanted);
        self.states.push(State { paths: from..self.paths.len(), behind, joins, stays: 0 });
        self.rows.resize(self.states.len() * KINDS, ASK);
        self.places[place] = u16::try_from(new).ok()?;
        Some(self.places[place])
    }

    /// Follow the characters of WHOLE that begin before END from D and STATE, as
    /// far as MAP and the transitions made so far tell, or till no path is under
    /// way for LONG. IDLE is where none last was. END may be anywhere in a
    /// character: to read that, it takes the whole text.
    #[inline]
    fn follow(&self, map: &Map, (whole, end, multibyte): (&[u8], usize, bool), long: usize, idle: &mut usize, at: (usize, u16)) -> (usize, u16) {
        let (mut d, mut state) = at;
        let (text, rows) = (&whole[..end], &self.rows[..]);
        while d < text.len() {
            let mut moved = 0;
            for _ in 0..4 {
                let Some(&byte) = text.get(d) else { break };
                let (kind, len) = if byte < 0x80 { (map.ascii(byte), 1) } else { map.at(whole, d, multibyte) };
                let next = rows[usize::from(state) * KINDS + usize::from(kind)];
                if next <= DEAD { return (d, state); }
                d += len;
                if next < LIVE { *idle = d; }
                moved |= next ^ state;
                state = next;
            }
            if moved != 0 { continue; }
            // Where four characters change nothing, most often more do not.
            let (stays, from) = (self.states[usize::from(state)].stays, d);
            while let Some(n) = map.all_of(stays, text, d) {
                d += n;
                if n < 8 { break; }
            }
            if state < LIVE {
                *idle = d;
                if d - from >= long { break; }
            }
        }
        (d, state)
    }

    #[cfg(test)]
    pub(super) fn bytes(&self) -> usize {
        self.kinds.bytes() + self.rows.capacity() * 2 + self.states.capacity() * size_of::<State>()
            + (self.paths.capacity() + self.wanted.capacity()) * size_of::<Place>() + self.places.capacity() * 2
    }
}

impl Machine<'_> {
    /// The earliest place where a match that starts from LOW to HIGH may start.
    /// None if none does. `Spent` if a scan cannot tell.
    #[cold]
    #[inline(never)]
    pub(super) fn scan(&mut self, low: usize, high: usize) -> Result<Option<usize>, End> {
        let base = self.subject.base;
        let scan = &mut self.matcher.scan;
        if !scan.begun {
            if !scan.kinds.begin(self.subject.pattern) {
                scan.off = true;
                return Err(End::Spent);
            }
            scan.begun = true;
            scan.clear();
            let steps = PLACES / 8 + self.program.pool.len() + self.program.insts.len();
            self.matcher.spend(steps);
        }
        let fresh = (low, self.idle_at(low));
        let rest = self.matcher.scan.rest.take().filter(|rest| (rest.from..=rest.at).contains(&(base + low)) && rest.at <= base + self.subject.stop);
        let mut at = rest.map_or(fresh, |rest| (rest.at - base, rest.state));
        let mut idle = low;
        loop {
            at = self.follow(at, high, &mut idle)?;
            self.matcher.at = low;
            self.matcher.saw(at.0);
            if at.1 == DEAD { return Ok(None); }
            if at.1 == MATCH { return Ok(Some(idle)); }
            if self.subject.more && at.0 >= self.subject.stop {
                // What starts later is for the next window to say.
                if at.1 < LIVE && at.0 > high { return Ok(None); }
                self.matcher.scan.rest = Some(Rest { from: base + idle, at: base + at.0, state: at.1 });
                return Err(End::Stopped(Stop::More(idle)));
            }
            at = self.beyond(at, high)?;
            if (IDLE..LIVE).contains(&at.1) { idle = at.0; }
        }
    }

    /// Go on by the transitions known, while they are.
    fn follow(&mut self, mut at: (usize, u16), high: usize, idle: &mut usize) -> Result<(usize, u16), End> {
        let (text, multibyte, stop) = (self.subject.text, self.reader.multibyte, self.subject.stop);
        // The gaps before the first character, at the caller's mark and at the
        // end are like no other.
        let mark = self.subject.mark.checked_sub(self.subject.base).filter(|_| self.program.placed);
        let (mut map, mut run) = (0, 0..0);
        while at.1 > DEAD && at.0 < stop && at.0 != 0 && Some(at.0) != mark {
            if self.matcher.scan.states[usize::from(at.1)].joins && at.0 > high {
                at.1 = self.joined_no_more(at.1)?;
                continue;
            }
            if at.0 >= run.end {
                let table;
                (table, run) = if self.program.reads_lookup { self.reader.stretch(at.0) } else { (0, 0..usize::MAX) };
                map = self.matcher.scan.kinds.map(table);
            }
            let from = at.0;
            let last = if from <= high { high + 1 } else { usize::MAX };
            let next_mark = mark.filter(|&mark| mark > from).unwrap_or(usize::MAX);
            let end = stop.min(run.end).min(last).min(next_mark).min(from + STRETCH);
            let long = if at.0 < high && self.program.scan.is_some() { LONG } else { usize::MAX };
            let scan = &mut self.matcher.scan;
            at = scan.follow(scan.kinds.known(map), (text, end, multibyte), long, idle, at);
            scan.read += at.0 - from;
            gap::step(at.0 - from);
            self.passed(at.0 - from);
            self.matcher.breathe(&self.subject)?;
            if at.1 < LIVE && at.0 - from >= long {
                let there = self.next_start(at.0, high)?;
                at = (there, self.idle_at(there));
                *idle = there;
                continue;
            }
            if at.0 >= end { continue; }
            if at.0 + self.length(at.0) > stop { break; }
            at = self.turn(at, map, high)?;
            if (IDLE..LIVE).contains(&at.1) { *idle = at.0; }
        }
        Ok(at)
    }

    /// Past the character at D from STATE, by the transition for its kind, which
    /// is made if there is none. D stays where that is the end.
    fn turn(&mut self, at: (usize, u16), map: usize, high: usize) -> Result<(usize, u16), End> {
        let (mut kind, len) = self.matcher.scan.kinds.known(map).at(self.subject.text, at.0, self.reader.multibyte);
        if kind == UNKNOWN {
            let Some(sorted) = self.sort_out(map, at.0) else {
                self.matcher.scan.off = true;
                return Err(End::Spent);
            };
            kind = sorted;
        }
        let cell = usize::from(at.1) * KINDS + usize::from(kind);
        let known = self.matcher.scan.rows[cell];
        if known != ASK { return Ok((if known > DEAD { at.0 + len } else { at.0 }, known)); }
        let drops = self.matcher.scan.drops;
        let next = self.beyond(at, high)?;
        // Dropped to make room, the state is another one now.
        let scan = &mut self.matcher.scan;
        if scan.drops == drops {
            scan.rows[cell] = next.1;
            if next.1 == at.1 { scan.states[usize::from(at.1)].stays |= 1 << kind; }
        }
        Ok(next)
    }

    /// The state at D of no path.
    fn idle_at(&self, d: usize) -> u16 {
        IDLE + u16::from(self.subject.behind(d, self.matcher.scan.kinds.behind).0)
    }

    /// STATE, once no later start counts.
    fn joined_no_more(&mut self, state: u16) -> Result<u16, End> {
        let scan = &mut self.matcher.scan;
        let State { paths, behind, .. } = scan.states[usize::from(state)].clone();
        scan.wanted.clear();
        scan.wanted.extend_from_slice(&scan.paths[paths]);
        self.number(behind, false)
    }

    /// The number of the state `wanted`. Without room for it, drop all others,
    /// unless they served too little.
    fn number(&mut self, behind: Behind, joins: bool) -> Result<u16, End> {
        let steps = self.matcher.scan.wanted.len();
        if steps > WIDEST {
            self.matcher.scan.off = true;
            return Err(End::Spent);
        }
        self.matcher.spend(4 * steps + KINDS / 8);
        self.matcher.breathe(&self.subject)?;
        let scan = &mut self.matcher.scan;
        if let Some(state) = scan.number(behind, joins) { return Ok(state); }
        if scan.pays() {
            scan.clear();
            if let Some(state) = scan.number(behind, joins) {
                self.matcher.spend(PLACES / 8);
                return Ok(state);
            }
        }
        scan.off = true;
        Err(End::Spent)
    }

    /// Past the character at D from STATE, by the program itself. Where that
    /// matches or nothing is left, D stays.
    fn beyond(&mut self, (d, state): (usize, u16), high: usize) -> Result<(usize, u16), End> {
        let State { paths, joins, .. } = self.matcher.scan.states[usize::from(state)].clone();
        let joins = joins && d <= high;
        let matcher = &mut *self.matcher;
        matcher.spend(paths.len());
        matcher.crowd.gather(self.program.states as usize, d, &matcher.scan.paths[paths]);
        let mut found = None;
        let stepped = self.step(d, true, if joins { d } else { 0 }, &mut found);
        let matcher = &mut *self.matcher;
        matcher.crowd.blind = false;
        matcher.best = None;
        stepped?;
        if found.is_some() { return Ok((d, MATCH)); }
        if d >= self.subject.stop { return Ok((d, DEAD)); }
        let there = matcher.crowd.scattered(&mut matcher.scan.wanted);
        let there = there.unwrap_or_else(|| d + self.length(d));
        let behind = self.subject.behind(there, self.matcher.scan.kinds.behind);
        gap::step(self.matcher.scan.wanted.len());
        let next = self.number(behind, joins)?;
        Ok((if next == DEAD { d } else { there }, next))
    }
}
