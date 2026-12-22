//! Loops over one character: where one can end, and which end to try next.

use super::super::one_char::Class;
use super::super::program::{First, Inst, Mode, NO_NODE};
use super::{End, Flow, Frame, Machine, STRETCH, Stop, poll};

impl Machine<'_> {
    /// Where LEFT more characters of CLASS from D end.
    #[inline]
    fn pass(&self, class: &Class, mut d: usize, mut left: usize) -> Flow<usize> {
        let (text, stop) = (self.subject.text, self.subject.stop);
        loop {
            for _ in 0..left.min(STRETCH) {
                if d >= stop { return if self.horizon { Err(End::Stopped(Stop::Horizon)) } else { Ok(d) }; }
                let len = class.step(&self.reader, text, d);
                if len == 0 { return Ok(d); }
                d += len;
            }
            left = left.saturating_sub(STRETCH);
            if left == 0 { return Ok(d); }
            poll()?;
        }
    }

    /// Enter the one-character loop at PC. Returns its first exit.
    #[inline]
    pub(super) fn run_loop<const RECORD: bool>(&mut self, pc: usize, d: usize) -> Flow<Option<usize>> {
        let Inst::Run { class, min, max, mode } = self.program.insts[pc] else { return Ok(None) };
        let class = &self.program.classes[class as usize];
        let (text, stop) = (self.subject.text, self.subject.stop);
        let mut lo = d;
        for _ in 0..min {
            let len = if lo < stop { class.step(&self.reader, text, lo) } else { 0 };
            if len == 0 { return self.short(d, lo); }
            lo += len;
        }
        if RECORD { return self.record_loop(pc, d, lo); }
        if mode == Mode::Lazy { return self.lazy_exit::<false>(pc, lo, lo, true); }
        let hi = self.pass(class, lo, if max == 0 { usize::MAX } else { usize::from(max - min) })?;
        self.matcher.fuel -= (hi - d).cast_signed() as i64;
        // A later start in the run a match begins with has only some of the
        // same exits. A loop may come back to it further on: that says
        // nothing of the starts there.
        if self.program.leading_run == Some(pc) && d == self.matcher.at { self.matcher.skip.1 = hi; }
        if mode == Mode::Possessive || hi == lo { return Ok(Some(hi)); }
        let Some(at) = self.exit_below(pc, lo, hi)? else { return Ok(None) };
        if at > lo { self.push(pc, at, lo)?; }
        Ok(Some(at))
    }

    /// A loop at D that cannot make its minimum, ending at END, fails, or
    /// needs more text.
    fn short(&mut self, d: usize, end: usize) -> Flow<Option<usize>> {
        self.matcher.fuel -= (end - d).cast_signed() as i64;
        if self.horizon && end >= self.subject.stop { Err(End::Stopped(Stop::Horizon)) } else { Ok(None) }
    }

    /// The last position in `lo..=hi` whose next byte can go on.
    #[inline]
    fn exit_below(&self, pc: usize, lo: usize, hi: usize) -> Flow<Option<usize>> {
        let first: First = self.program.first[pc + 1];
        let text = self.subject.text;
        if hi >= self.subject.stop { return Ok(Some(hi)); }
        let multibyte = self.reader.multibyte;
        let mut end = hi + 1;
        loop {
            let from = lo.max(end.saturating_sub(STRETCH));
            let found = text[from..end].iter().rposition(|&b| first.has(b) && !(multibyte && b & 0xC0 == 0x80));
            if let Some(at) = found { return Ok(Some(from + at)); }
            if from == lo { return Ok(None); }
            end = from;
            poll()?;
        }
    }

    /// The next exit of a loop whose last one failed; drops its frame when
    /// none is left.
    pub(super) fn next_exit<const RECORD: bool>(&mut self, frame: Frame) -> Flow<Option<usize>> {
        let pc = frame.pc as usize;
        let Inst::Run { mode, .. } = self.program.insts[pc] else { return Ok(None) };
        if mode == Mode::Lazy { return self.lazy_exit::<RECORD>(pc, frame.lo, frame.d, false); }
        let at = if frame.d > frame.lo { self.exit_below(pc, frame.lo, frame.d - 1)? } else { None };
        self.matcher.fuel -= (frame.d - at.unwrap_or(frame.lo)).cast_signed() as i64;
        if RECORD && self.program.reentrant {
            self.record_star(pc, at.map_or(frame.lo, |at| at + 1), frame.d)?;
        }
        match at {
            Some(at) if at > frame.lo || (RECORD && self.program.reentrant) => {
                self.matcher.frames.last_mut().expect("the frame being retried").d = at;
            }
            _ => { self.matcher.frames.pop(); }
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
        let mut seen = 0usize;
        let found = loop {
            seen += 1;
            if seen.is_multiple_of(STRETCH) { poll()?; }
            if try_here {
                if let Some(star) = star
                    && let Some(memo) = &mut self.matcher.memo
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
        self.matcher.fuel -= (d - from).cast_signed() as i64;
        match found {
            Some(at) if entering => self.push(pc, at, lo)?,
            Some(at) => self.matcher.frames.last_mut().expect("the frame being retried").d = at,
            None => {
                if RECORD && self.program.reentrant { self.record_star(pc, lo, d)?; }
                if !entering { self.matcher.frames.pop(); }
            }
        }
        Ok(found)
    }

    fn star(&self, pc: usize) -> Option<usize> {
        let node = self.program.stars[pc];
        (node.base != NO_NODE).then(|| self.state(node))
    }

    /// Every exit of the loop at PC from LO to HI has failed.
    fn record_star(&mut self, pc: usize, lo: usize, hi: usize) -> Flow<()> {
        let Some(star) = self.star(pc) else { return Ok(()) };
        for d in lo..=hi {
            self.record(star, d);
            if (d - lo) % STRETCH == STRETCH - 1 { poll()?; }
        }
        Ok(())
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
        let mut seen = 0usize;
        loop {
            seen += 1;
            if seen.is_multiple_of(STRETCH) { poll()?; }
            if let Some(star) = star && let Some(memo) = &mut self.matcher.memo {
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
        self.matcher.fuel -= (d - entry).cast_signed() as i64;
        let Some(hi) = hi else { return Ok(None) };
        if !reentrant && mode == Mode::Possessive { return Ok(Some(hi)); }
        let at = self.exit_below(pc, lo, hi)?;
        if reentrant {
            self.record_star(pc, at.map_or(lo, |at| at + 1), hi)?;
        }
        let Some(at) = at else { return Ok(None) };
        if at > lo || reentrant { self.push(pc, at, lo)?; }
        Ok(Some(at))
    }
}
