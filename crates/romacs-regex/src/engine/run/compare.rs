//! Whether the text says the same as something else: a literal of the pattern,
//! or what an earlier group has matched. Each answers with where the text it
//! compared ends, and charges for its length.

use super::super::class::regex_unibyte_to_char;
use super::super::facts::text_char;
use super::super::gap;
use super::super::one_char::char_equal;
use super::super::translate::re_tr;
use super::{Flow, Machine, STRETCH, UNSET};
use crate::emacs_char;

/// A literal longer than this is work by its length too.
const LONG_LITERAL: usize = 64;

impl Machine<'_> {
    /// Whether the text at D is LITERAL, and where it ends if so.
    #[inline]
    pub(super) fn literal(&mut self, literal: &[u8], d: usize) -> (bool, usize) {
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
            return (false, if self.subject.more && literal.starts_with(text) { d + text.len() } else { d });
        }
        let (same, end) = self.folded_literal(literal, d);
        self.matcher.fuel -= ((end - d) / 4).cast_signed() as i64;
        (same, end)
    }

    fn folded_literal(&self, literal: &[u8], mut d: usize) -> (bool, usize) {
        let mut at = 0;
        while at < literal.len() {
            gap::step(1);
            let Some((width, len)) = self.literal_char(literal, at, d) else { return (false, d) };
            (at, d) = (at + width, d + len);
        }
        (true, d)
    }

    /// The lengths of the character of LITERAL at AT and of that of the text
    /// at D, if they are the same.
    #[inline]
    pub(super) fn literal_char(&self, literal: &[u8], at: usize, d: usize) -> Option<(usize, usize)> {
        let (text, stop, pattern) = (self.subject.text, self.subject.stop, self.subject.pattern);
        if d >= stop { return None; }
        let (byte, wanted) = (text[d], literal[at]);
        if byte < 0x80 && wanted < 0x80 {
            let folded = re_tr(self.reader.translate, u32::from(byte));
            if folded < 0x80 { return (folded == u32::from(wanted)).then_some((1, 1)); }
        }
        let (wanted, width) = if pattern.multibyte() {
            emacs_char::string_char(&literal[at..])
        } else {
            (regex_unibyte_to_char(wanted), 1)
        };
        let (code, len) = text_char(text, d, self.reader.multibyte)?;
        char_equal(&self.reader, code, wanted).then_some((width, len))
    }

    /// Whether the text at D repeats GROUP. It spans as many bytes, as in
    /// GNU, even where characters of other lengths fold together.
    pub(super) fn backref(&mut self, group: usize, d: usize) -> Flow<(bool, usize)> {
        let text = self.subject.text;
        let (start, end) = (self.matcher.slots[2 * group], self.matcher.slots[2 * group + 1]);
        let Some(captured) = (start != UNSET && end != UNSET).then(|| text.get(start..end)).flatten() else { return Ok((false, d)) };
        let next = d + captured.len();
        if next > self.subject.stop { return Ok((false, self.subject.stop.max(d))); }
        // Letters of other lengths: these bytes end inside a character.
        if self.reader.multibyte && text.get(next).is_some_and(|b| b & 0xC0 == 0x80) { return Ok((false, d)); }
        let window = &text[d..next];
        let mut same = true;
        for (a, b) in captured.chunks(STRETCH).zip(window.chunks(STRETCH)) {
            gap::step(a.len() / 16);
            self.matcher.fuel -= (a.len() / 128).cast_signed() as i64;
            same = a == b;
            if !same { break; }
            self.matcher.breathe(&self.subject)?;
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
