//! Candidate starts from right to left.

use super::starts::{ASKED, StartAnchor};
use super::{End, Scan};
use crate::engine::syntax_lead::{LeadMemo, SyntaxLead};
use memchr::memmem::FinderRev;

impl Scan<'_, '_> {
    pub(super) fn backward(&mut self, start: usize) -> Option<End> {
        let subject = self.subject;
        let program = &subject.pattern.program;
        if self.matcher.filters_off() { return self.every_backward(start); }
        match program.anchor {
            StartAnchor::Text => return if self.last == 0 { self.candidate(0) } else { None },
            StartAnchor::Line => return self.lines_backward(start),
            StartAnchor::None => {}
        }
        // What a match here would begin with is not all in the window.
        if self.subject.more && start >= subject.stop { return self.candidate(start); }
        if let Some(lead) = &program.lead { return self.syntax_backward(start, lead); }
        if let Some(finder) = subject.pattern.literals.backward(subject.pattern)
            && (!self.subject.more || finder.needle().len() <= subject.stop - start)
        {
            return self.literal_backward(start, finder);
        }
        match &program.scan {
            Some(scan) => self.bytes::<true>(start, scan),
            None => self.every_backward(start),
        }
    }

    fn every_backward(&mut self, start: usize) -> Option<End> {
        (self.last..=start).rev().find_map(|pos| if self.inside_char(pos) { None } else { self.candidate(pos) })
    }

    fn lines_backward(&mut self, mut pos: usize) -> Option<End> {
        let text = self.subject.text;
        loop {
            if (pos == 0 || text[pos - 1] == b'\n') && let Some(end) = self.candidate(pos) { return Some(end); }
            if pos <= self.last { return None; }
            let lo = self.last.saturating_sub(1);
            pos = match memchr::memrchr(b'\n', &text[lo..pos - 1]) {
                Some(index) => lo + index + 1,
                None if self.last == 0 => 0,
                None => return None,
            };
        }
    }

    fn syntax_backward(&mut self, start: usize, lead: &SyntaxLead) -> Option<End> {
        let (text, reader) = (self.subject.text, self.subject.reader());
        let mut memo = LeadMemo::new();
        if start == text.len() && let Some(end) = self.candidate(start) { return Some(end); }
        let mut hi = (start + 1).min(text.len());
        while self.last < hi {
            let (table, run) = reader.stretch(hi - 1);
            let lo = run.start.max(self.last).max(hi.saturating_sub(ASKED));
            let found = text[lo..hi].iter().rposition(|&b| lead.admits(b, table, &mut memo, &reader));
            if let Err(stop) = self.led(table, true, hi - lo - found.unwrap_or(0)) { return Some(Err(stop)); }
            let Some(index) = found else { hi = lo; continue };
            hi = lo + index;
            if !self.inside_char(hi) && let Some(end) = self.candidate(hi) { return Some(end); }
        }
        None
    }

    fn literal_backward(&mut self, start: usize, finder: &FinderRev<'_>) -> Option<End> {
        let width = finder.needle().len();
        let mut upper = start.saturating_add(width).min(self.subject.stop);
        while self.last <= upper {
            let pos = self.last + finder.rfind(&self.subject.text[self.last..upper])?;
            if let Some(end) = self.candidate(pos) { return Some(end); }
            // Keep overlapping occurrences.
            upper = pos + width - 1;
        }
        None
    }
}
