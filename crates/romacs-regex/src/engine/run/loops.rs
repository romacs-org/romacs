//! Loops over one character: where one can end, and which end to try next.

use super::super::one_char::Class;
use super::super::program::{First, Inst, Mode, NO_NODE};
use super::super::gap;
use super::{End, Flow, Frame, Machine, STRETCH};

impl Machine<'_> {
    /// The answer depends on what follows the window, read from FROM on.
    #[cold]
    fn read_to_end(&mut self, from: usize) -> End {
        self.matcher.fuel -= (self.subject.stop - from).cast_signed() as i64;
        self.wants_more()
    }

    /// Where LEFT more characters of CLASS from D end.
    #[inline]
    fn pass(&mut self, class: &Class, from: usize, mut left: usize) -> Flow<usize> {
        let (text, stop) = (self.subject.text, self.subject.stop);
        let mut d = from;
        loop {
            for _ in 0..left.min(STRETCH) {
                if d >= stop { return if self.more { Err(self.read_to_end(from)) } else { Ok(d) }; }
                gap::step(1);
                let len = class.step(&self.reader, text, d);
                if len == 0 { return Ok(d); }
                d += len;
            }
            left = left.saturating_sub(STRETCH);
            if left == 0 { return Ok(d); }
            self.subject.poll()?;
        }
    }

    /// Enter the one-character loop at PC. Returns its first exit.
    #[inline]
    pub(super) fn run_loop<const RECORD: bool>(&mut self, pc: usize, d: usize) -> Flow<Option<usize>> {
        let Inst::Run { class, min, max, mode } = self.program.insts[pc] else { return Ok(None) };
        let class = &self.program.classes[class as usize];
        let (text, stop) = (self.subject.text, self.subject.stop);
        let mut lo = d;
        for made in 0..usize::from(min) {
            if made % STRETCH == STRETCH - 1 { self.subject.poll()?; }
            gap::step(1);
            let len = if lo < stop { class.step(&self.reader, text, lo) } else { 0 };
            if len == 0 { return self.short(d, lo); }
            lo += len;
        }
        if RECORD { return self.record_loop(pc, d, lo); }
        if mode == Mode::Lazy { return self.lazy_exit::<false>(pc, lo, lo, true); }
        let hi = self.pass(class, lo, if max == 0 { usize::MAX } else { usize::from(max - min) })?;
        self.matcher.passed(hi - d, if max == 0 { lo - d } else { hi - d });
        if mode == Mode::Possessive || hi == lo { return Ok(Some(hi)); }
        let Some(at) = self.exit_below(pc, lo, hi)? else { return Ok(None) };
        if at > lo { self.push(pc, at, lo)?; }
        Ok(Some(at))
    }

    /// A loop at D that cannot make its minimum, ending at END, fails, or
    /// needs more text.
    fn short(&mut self, d: usize, end: usize) -> Flow<Option<usize>> {
        self.matcher.passed(end - d, end - d);
        if self.more && end >= self.subject.stop { Err(self.wants_more()) } else { Ok(None) }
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
            gap::step(end - from - found.unwrap_or(0));
            if let Some(at) = found { return Ok(Some(from + at)); }
            if from == lo { return Ok(None); }
            end = from;
            self.subject.poll()?;
        }
    }

    /// The next exit of a loop whose last one failed; drops its frame when
    /// none is left. A PRIVATE failure says nothing of other paths.
    pub(super) fn next_exit<const RECORD: bool>(&mut self, frame: Frame, private: bool) -> Flow<Option<usize>> {
        let pc = frame.pc as usize;
        // The exit that failed, if the record may hear of it.
        let failed = usize::from(!private);
        let Inst::Run { mode, .. } = self.program.insts[pc] else { return Ok(None) };
        if mode == Mode::Lazy {
            if RECORD && self.program.reentrant { self.record_star(pc, frame.d, frame.d + failed)?; }
            return self.lazy_exit::<RECORD>(pc, frame.lo, frame.d, false);
        }
        let at = if frame.d > frame.lo { self.exit_below(pc, frame.lo, frame.d - 1)? } else { None };
        self.matcher.fuel -= (frame.d - at.unwrap_or(frame.lo)).cast_signed() as i64;
        if RECORD && self.program.reentrant {
            self.record_star(pc, at.map_or(frame.lo, |at| at + 1), frame.d + failed)?;
        }
        match at {
            Some(at) if at > frame.lo || (RECORD && self.program.reentrant) => {
                self.go_on(at);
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
            if seen.is_multiple_of(STRETCH) { self.subject.poll()?; }
            if try_here {
                if let Some(star) = star {
                    if self.matcher.failed(star, d) { break None; }
                    if !self.program.reentrant { self.matcher.record(star, d); }
                }
                if d >= stop || first.has(text[d]) { break Some(d); }
            }
            try_here = true;
            if d >= stop {
                if self.more { return Err(self.read_to_end(from)); }
                break None;
            }
            gap::step(1);
            let len = class.step(&self.reader, text, d);
            if len == 0 { break None; }
            d += len;
        };
        self.matcher.fuel -= (d - from).cast_signed() as i64;
        if RECORD && self.program.reentrant {
            self.record_star(pc, from + usize::from(!entering), d + usize::from(found.is_none()))?;
        }
        match found {
            Some(at) if entering => self.push(pc, at, lo)?,
            Some(at) => self.go_on(at),
            None if entering => {}
            None => { self.matcher.frames.pop(); }
        }
        Ok(found)
    }

    fn star(&self, pc: usize) -> Option<usize> {
        let node = self.program.stars[pc];
        (node.base != NO_NODE).then(|| self.state(node))
    }

    /// The frame being retried, a loop, tries its exit at AT.
    fn go_on(&mut self, at: usize) {
        let frame = self.matcher.frames.last_mut().expect("the frame being retried");
        frame.d = at;
    }

    /// Every exit of the loop at PC from LO up to HI has failed.
    fn record_star(&mut self, pc: usize, lo: usize, hi: usize) -> Flow<()> {
        let Some(star) = self.star(pc) else { return Ok(()) };
        for d in lo..hi {
            gap::step(1);
            self.matcher.record(star, d);
            if (d - lo) % STRETCH == STRETCH - 1 { self.subject.poll()?; }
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
            if seen.is_multiple_of(STRETCH) { self.subject.poll()?; }
            if let Some(star) = star {
                if self.matcher.failed(star, d) {
                    // The longest run is the only one that could match.
                    if mode == Mode::Possessive && !reentrant { hi = None; }
                    break;
                }
                if !reentrant { self.matcher.record(star, d); }
            }
            hi = Some(d);
            if left == 0 { break; }
            if d >= stop {
                if self.more { return Err(self.read_to_end(entry)); }
                break;
            }
            gap::step(1);
            let len = class.step(&self.reader, text, d);
            if len == 0 { break; }
            d += len;
            left -= 1;
        }
        self.matcher.passed(d - entry, if max == 0 { lo - entry } else { d - entry });
        let Some(hi) = hi else { return Ok(None) };
        if !reentrant && mode == Mode::Possessive { return Ok(Some(hi)); }
        let at = self.exit_below(pc, lo, hi)?;
        if reentrant {
            self.record_star(pc, at.map_or(lo, |at| at + 1), hi + 1)?;
        }
        let Some(at) = at else { return Ok(None) };
        if at > lo || reentrant { self.push(pc, at, lo)?; }
        Ok(Some(at))
    }
}
