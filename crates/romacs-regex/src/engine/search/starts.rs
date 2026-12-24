//! Where a search tries a match: the starts a pattern's first characters
//! or anchor allow, in search order.

use super::{End, Scan};
use crate::engine::gap;
use crate::engine::literals::{LITERAL_SCAN_SPAN, LiteralScan};
use crate::engine::program::{First, Inst, Program};
use crate::engine::facts::Mark;
use crate::engine::run::Stop;
use crate::engine::syntax_lead::{LeadMemo, SyntaxLead};
use regex_automata::Span;

/// The assertion every match of a pattern begins with.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum StartAnchor {
    #[default]
    None,
    /// Every path meets `^` or `` \` `` before anything else, and one meets
    /// `^`: a match can start only at a line start.
    Line,
    /// Every path meets `` \` `` first: only position 0.
    Text,
}

impl StartAnchor {
    pub(crate) fn of(program: &Program) -> Self {
        let mut found = Self::Text;
        let mut seen = vec![false; program.insts.len()];
        let mut left = vec![0];
        while let Some(pc) = left.pop() {
            if std::mem::replace(&mut seen[pc], true) { continue; }
            match program.insts[pc] {
                Inst::Assert(Mark::TextStart) => {}
                Inst::Assert(Mark::LineStart) => found = Self::Line,
                // The count is no longer zero.
                inst if !matches!(inst, Inst::Need { .. }) && inst.successors(pc).any(|to| to <= pc) => return Self::None,
                Inst::Split { .. } | Inst::Jump(_) | Inst::Save(_) => left.extend(program.insts[pc].successors(pc)),
                Inst::Zero(_) | Inst::Open(_) | Inst::Inc { .. } => left.push(pc + 1),
                // The count is zero on the way in.
                Inst::Need { body, .. } if body as usize > pc => left.push(body as usize),
                _ => return Self::None,
            }
        }
        found
    }
}

/// The bytes a match can start with, in the form that finds one soonest.
#[derive(Clone, Debug)]
pub(crate) enum ByteScan {
    One(u8),
    Two(u8, u8),
    Three(u8, u8, u8),
    Table(Box<[bool; 256]>),
}

impl ByteScan {
    /// `None` when a match can start with any byte.
    pub(crate) fn new(first: First) -> Option<Self> {
        if first == First::ALL { return None; }
        let bytes: Vec<u8> = (0..=u8::MAX).filter(|&byte| first.has(byte)).take(4).collect();
        Some(match bytes[..] {
            [a] => Self::One(a),
            [a, b] => Self::Two(a, b),
            [a, b, c] => Self::Three(a, b, c),
            _ => {
                let mut table = [false; 256];
                for byte in 0..=u8::MAX { table[usize::from(byte)] = first.has(byte); }
                Self::Table(Box::new(table))
            }
        })
    }

    #[inline]
    pub(crate) fn find<const REVERSE: bool>(&self, text: &[u8]) -> Option<usize> {
        let found = match (self, REVERSE) {
            (&Self::One(a), false) => memchr::memchr(a, text),
            (&Self::One(a), true) => memchr::memrchr(a, text),
            (&Self::Two(a, b), false) => memchr::memchr2(a, b, text),
            (&Self::Two(a, b), true) => memchr::memrchr2(a, b, text),
            (&Self::Three(a, b, c), false) => memchr::memchr3(a, b, c, text),
            (&Self::Three(a, b, c), true) => memchr::memrchr3(a, b, c, text),
            (Self::Table(set), false) => text.iter().position(|&b| set[usize::from(b)]),
            (Self::Table(set), true) => text.iter().rposition(|&b| set[usize::from(b)]),
        };
        gap::pass(found.map_or(text.len(), |at| if REVERSE { text.len() - at } else { at }) / 16);
        found
    }
}

/// Bytes a lead is asked about at once.
pub(super) const ASKED: usize = 1024;

impl Scan<'_, '_> {
    pub(super) fn forward(&mut self, start: usize) -> Option<End> {
        let pattern = self.subject.pattern;
        let program = &pattern.program;
        if start > self.last { return None; }
        if self.matcher.filters_off() { return self.every(start); }
        match program.anchor {
            StartAnchor::Text => return if start == 0 { self.candidate(0) } else { None },
            StartAnchor::Line => return self.lines(start),
            StartAnchor::None => {}
        }
        if let Some(lead) = &program.lead { return self.syntax(start, lead); }
        let long = self.subject.text.len() - start >= LITERAL_SCAN_SPAN;
        if let Some(scan) = pattern.literals.forward(pattern, long) { return self.literals(start, scan); }
        match &program.scan {
            Some(scan) => self.bytes::<false>(start, scan),
            None => self.every(start),
        }
    }

    fn every(&mut self, start: usize) -> Option<End> {
        (start..=self.last).find_map(|pos| if self.inside_char(pos) { None } else { self.candidate(pos) })
    }

    fn lines(&mut self, mut pos: usize) -> Option<End> {
        let text = self.subject.text;
        let mut at_start = pos == 0 || text[pos - 1] == b'\n';
        loop {
            if at_start && let Some(end) = self.candidate(pos) { return Some(end); }
            pos += memchr::memchr(b'\n', &text[pos..self.last])? + 1;
            at_start = true;
        }
    }

    /// The starts LEAD admits, over each stretch with the classes of one table.
    fn syntax(&mut self, mut pos: usize, lead: &SyntaxLead) -> Option<End> {
        let subject = self.subject;
        let text = subject.text;
        let (mut memo, reader) = (LeadMemo::new(), subject.reader());
        let (mut table, mut run) = (0, 0..0);
        while pos <= self.last {
            if pos < text.len() {
                let turns = pos >= run.end;
                if turns { (table, run) = reader.stretch(pos); }
                let hi = run.end.min(text.len()).min(self.last + 1).min(pos + ASKED);
                let found = text[pos..hi].iter().position(|&b| lead.admits(b, table, &mut memo, &reader));
                if let Err(stop) = self.led(table, turns, found.unwrap_or(hi - pos)) { return Some(Err(stop)); }
                let Some(index) = found else { pos = hi; continue };
                pos += index;
            }
            if !self.inside_char(pos) && let Some(end) = self.candidate(pos) { return Some(end); }
            pos += 1;
        }
        None
    }

    /// Account for a stretch of so many BYTES a lead was asked about, which
    /// began with a question for its TABLE if that TURNS. Only the answers of
    /// table 0 are kept.
    pub(super) fn led(&mut self, table: u64, turns: bool, bytes: usize) -> Result<(), Stop> {
        gap::pass(bytes);
        let asked = usize::from(turns) + if table == 0 { 0 } else { bytes };
        self.matcher.asked(&self.subject, asked)
    }

    fn literals(&mut self, start: usize, scan: &LiteralScan) -> Option<End> {
        let text = self.subject.text;
        // A shorter, complete literal must not outrank an earlier one cut
        // short by the horizon: from there on, try every start.
        let cut = if self.subject.more { self.subject.stop.saturating_sub(scan.longest - 1).max(start) } else { usize::MAX };
        // Past the last start, one may be cut by the scan's own end.
        let tail = cut.min(self.last + 1);
        let mut window = Span { start, end: self.last.saturating_add(scan.longest).min(self.subject.stop) };
        while let Some(hit) = scan.find(text, window) {
            gap::pass((hit - window.start) / 16);
            if hit >= tail { break; }
            window.start = hit + 1;
            if !self.inside_char(hit) && let Some(end) = self.candidate(hit) { return Some(end); }
        }
        if tail > self.last { None } else { self.every(tail) }
    }

    pub(super) fn bytes<const REVERSE: bool>(&mut self, start: usize, scan: &ByteScan) -> Option<End> {
        let text = self.subject.text;
        let (mut lo, highest) = if REVERSE { (self.last, start) } else { (start, self.last) };
        let mut hi = (highest + 1).min(text.len());
        let at_end = highest == text.len();
        if REVERSE && at_end && let Some(end) = self.candidate(highest) { return Some(end); }
        while lo < hi && let Some(index) = scan.find::<REVERSE>(&text[lo..hi]) {
            let pos = lo + index;
            if !self.inside_char(pos) && let Some(end) = self.candidate(pos) { return Some(end); }
            if REVERSE { hi = pos; } else { lo = pos + 1; }
        }
        if !REVERSE && at_end { self.candidate(highest) } else { None }
    }
}
