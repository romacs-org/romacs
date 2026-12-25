//! Loops over one character: where one can end, and which end to try next.

use super::super::one_char::Class;
use super::super::program::{First, Inst, Mode};
use super::super::gap;
use super::{End, Flow, Frame, Machine, STRETCH};

impl Machine<'_> {
    /// The answer depends on what follows the window, read from FROM on.
    #[cold]
    fn read_to_end(&mut self, from: usize) -> End {
        self.matcher.fuel -= (self.subject.stop - from).cast_signed() as i64;
        self.wants_more()
    }

    /// Where LEFT more characters of CLASS from FROM end, and how many bytes
    /// of them are charged already.
    #[inline]
    fn pass<const LEADS: bool>(&mut self, class: &Class, from: usize, mut left: usize) -> Flow<(usize, usize)> {
        let (text, mut stop) = (self.subject.text, self.subject.stop);
        // Where the last start entered it, that one's end is known.
        let known = LEADS && from <= self.matcher.fails.0 && self.matcher.fails.0 < stop;
        if known { stop = self.matcher.fails.0; }
        let (mut d, mut paid) = (from, 0);
        loop {
            for _ in 0..left.min(STRETCH) {
                if d >= stop { return if self.subject.more && !known { Err(self.read_to_end(from + paid)) } else { Ok((d, paid)) }; }
                gap::step(1);
                let len = class.step(&self.reader, text, d);
                if len == 0 { return Ok((d, paid)); }
                d += len;
            }
            left = left.saturating_sub(STRETCH);
            if left == 0 { return Ok((d, paid)); }
            self.stretched(d - from - paid, d)?;
            paid = d - from;
        }
    }

    /// Enter the one-character loop at PC. Returns its first exit.
    #[inline]
    pub(super) fn run_loop(&mut self, pc: usize, d: usize) -> Flow<Option<usize>> {
        if pc == self.matcher.run { self.leading_loop(pc, d) } else { self.enter_loop::<false>(pc, d) }
    }

    /// The loop every match begins with, entered at D. Entered anywhere from
    /// `fails.0` to `fails.1` it fails: what it can exit to from there it
    /// could from the first of them.
    fn leading_loop(&mut self, pc: usize, d: usize) -> Flow<Option<usize>> {
        let (from, to) = self.matcher.fails;
        if from <= d && d <= to { return Ok(None); }
        self.enter_loop::<true>(pc, d)
    }

    #[inline]
    fn enter_loop<const LEADS: bool>(&mut self, pc: usize, d: usize) -> Flow<Option<usize>> {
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
        if mode == Mode::Lazy { return self.lazy_exit(pc, lo, lo, true); }
        let (hi, paid) = self.pass::<LEADS>(class, lo, if max == 0 { usize::MAX } else { usize::from(max - min) })?;
        self.passed(hi - d - paid);
        if LEADS && d == self.matcher.at {
            let (from, to) = self.matcher.fails;
            self.matcher.passes = (d, if hi == from { to } else { hi });
        }
        if mode == Mode::Possessive || hi == lo { return Ok(Some(hi)); }
        let Some(at) = self.exit_below(pc, lo, hi)? else { return Ok(None) };
        if at > lo { self.push(pc, at, lo)?; }
        Ok(Some(at))
    }

    /// A loop at D that cannot make its minimum, ending at END, fails, or
    /// needs more text.
    fn short(&mut self, d: usize, end: usize) -> Flow<Option<usize>> {
        self.passed(end - d);
        if self.subject.more && end >= self.subject.stop { Err(self.wants_more()) } else { Ok(None) }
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
    /// none is left.
    pub(super) fn next_exit(&mut self, frame: Frame) -> Flow<Option<usize>> {
        let pc = frame.pc as usize;
        let Inst::Run { mode, .. } = self.program.insts[pc] else { return Ok(None) };
        if mode == Mode::Lazy { return self.lazy_exit(pc, frame.lo, frame.d, false); }
        let at = if frame.d > frame.lo { self.exit_below(pc, frame.lo, frame.d - 1)? } else { None };
        self.passed(frame.d - at.unwrap_or(frame.lo));
        match at {
            Some(at) if at > frame.lo => self.go_on(at),
            _ => { self.matcher.frames.pop(); }
        }
        Ok(at)
    }

    /// The first exit of a lazy loop at D, or the next one past it.
    fn lazy_exit(&mut self, pc: usize, lo: usize, mut d: usize, entering: bool) -> Flow<Option<usize>> {
        let Inst::Run { class, .. } = self.program.insts[pc] else { return Ok(None) };
        let class = &self.program.classes[class as usize];
        let (text, stop) = (self.subject.text, self.subject.stop);
        let first = self.program.first[pc + 1];
        let mut paid = d;
        let mut try_here = entering;
        let mut seen = 0usize;
        let found = loop {
            seen += 1;
            if seen.is_multiple_of(STRETCH) {
                self.stretched(d - paid, d)?;
                paid = d;
            }
            if try_here && (d >= stop || first.has(text[d])) { break Some(d); }
            try_here = true;
            if d >= stop {
                if self.subject.more { return Err(self.read_to_end(paid)); }
                break None;
            }
            gap::step(1);
            let len = class.step(&self.reader, text, d);
            if len == 0 { break None; }
            d += len;
        };
        self.passed(d - paid);
        match found {
            Some(at) if entering => self.push(pc, at, lo)?,
            Some(at) => self.go_on(at),
            None if entering => {}
            None => { self.matcher.frames.pop(); }
        }
        Ok(found)
    }

    /// The frame being retried, a loop, tries its exit at AT.
    fn go_on(&mut self, at: usize) {
        let frame = self.matcher.frames.last_mut().expect("the frame being retried");
        frame.d = at;
    }

    /// A loop has passed so many BYTES up to D and goes on: that may be all an
    /// attempt can pay for.
    #[cold]
    fn stretched(&mut self, bytes: usize, d: usize) -> Flow<()> {
        self.passed(bytes);
        self.matcher.check(&self.subject, d)
    }

    /// A loop passed so many BYTES.
    #[inline]
    pub(super) fn passed(&mut self, bytes: usize) {
        self.matcher.fuel -= bytes.cast_signed() as i64;
    }
}
