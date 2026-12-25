//! Characters a pattern cannot tell apart, by a small number for each sort.
//!
//! What it may ask of a character is one list of questions: is it in this
//! class, does it fold to this one of its literals, does it end a line, is it
//! part of a word or a symbol. Those with the same answers are of one kind.

use super::super::class::regex_unibyte_to_char;
use super::super::facts::{Behind, text_char};
use super::super::gap;
use super::super::one_char::{Class, char_equal};
use super::{Machine, Stop};
use crate::emacs_char;

/// The kinds there may be, and the number of none: not known yet.
pub(super) const UNKNOWN: u8 = 63;
/// The questions there may be. Each new character is asked them all.
const QUESTIONS: usize = 1 << 10;
/// The first of them: does it end a line, is it part of a word, of a symbol.
const MARKS: [Behind; 3] = [Behind::NEWLINE, Behind::WORD, Behind::SYMBOL];
/// Tables whose characters are remembered.
const TABLES: usize = 4;
/// Those past ASCII are remembered in pages of so many, made as they are met.
const PAGE: usize = 1 << 9;
const PAGES: usize = (emacs_char::MAX_CHAR as usize + 1) / PAGE;

/// The kinds of the characters seen in one table.
pub(super) struct Map {
    table: u64,
    /// By byte: past ASCII none is known.
    ascii: [u8; 256],
    /// The page of each PAGE of codes. In the first none is known.
    pages: [u8; PAGES],
    wide: Vec<u8>,
}

impl Map {
    #[inline]
    pub(super) fn ascii(&self, byte: u8) -> u8 {
        self.ascii[usize::from(byte)]
    }

    /// The kind of the character at D, and its length.
    #[inline]
    pub(super) fn at(&self, text: &[u8], d: usize, multibyte: bool) -> (u8, usize) {
        let byte = text[d];
        if byte < 0x80 { return (self.ascii[usize::from(byte)], 1); }
        let (code, len) = match text[d..] {
            // Most letters past ASCII, in place.
            [lead @ 0xC2..=0xDF, next, ..] if multibyte => (usize::from(lead & 0x1F) << 6 | usize::from(next & 0x3F), 2),
            _ => match text_char(text, d, multibyte) { Some((code, len)) => (code as usize, len), None => return (UNKNOWN, 1) },
        };
        (self.wide[usize::from(self.pages[code / PAGE]) * PAGE + code % PAGE], len)
    }

    /// How many of the eight next characters from D on are of KINDS, a bit for
    /// each. None if the text ends before.
    #[inline]
    pub(super) fn all_of(&self, kinds: u64, text: &[u8], d: usize) -> Option<usize> {
        let eight = text.get(d..)?.first_chunk::<8>()?;
        let all = eight.iter().fold(1, |all, &byte| all & kinds >> (self.ascii[usize::from(byte)] & UNKNOWN));
        if all & 1 == 1 { return Some(8); }
        eight.iter().position(|&byte| kinds >> (self.ascii[usize::from(byte)] & UNKNOWN) & 1 == 0)
    }

    fn learn(&mut self, code: u32, kind: u8) {
        let code = code as usize;
        if code < 0x80 { self.ascii[code] = kind; return; }
        let page = &mut self.pages[code / PAGE];
        if *page == 0 {
            // A text with more is asked about each time.
            let Ok(new) = u8::try_from(self.wide.len() / PAGE) else { return };
            *page = new;
            self.wide.resize(self.wide.len() + PAGE, UNKNOWN);
        }
        self.wide[usize::from(*page) * PAGE + code % PAGE] = kind;
    }
}

#[derive(Default)]
pub(super) struct Kinds {
    /// The characters of the literals, each once.
    literals: Vec<u32>,
    /// The answers of each kind, so many words of them.
    answers: Vec<u64>,
    words: usize,
    /// The answers of the character in hand.
    asked: Vec<u64>,
    maps: Vec<Map>,
    /// The map to give up next.
    oldest: usize,
}

impl Kinds {
    /// The map of TABLE, one of the last few.
    pub(super) fn map(&mut self, table: u64) -> usize {
        if let Some(known) = self.maps.iter().position(|map| map.table == table) { return known; }
        let new = Map { table, ascii: [UNKNOWN; 256], pages: [0; PAGES], wide: vec![UNKNOWN; PAGE] };
        if self.maps.len() < TABLES {
            self.maps.push(new);
            return self.maps.len() - 1;
        }
        self.oldest = (self.oldest + 1) % TABLES;
        self.maps[self.oldest] = new;
        self.oldest
    }

    #[inline]
    pub(super) fn known(&self, map: usize) -> &Map {
        &self.maps[map]
    }

    /// The kind with the answers just given.
    fn answered(&mut self) -> Option<u8> {
        let known = self.answers.chunks_exact(self.words).position(|kind| kind == self.asked);
        let kind = known.unwrap_or_else(|| {
            let new = self.answers.len() / self.words;
            if new < usize::from(UNKNOWN) { self.answers.extend_from_slice(&self.asked); }
            new
        });
        u8::try_from(kind).ok().filter(|&kind| kind < UNKNOWN)
    }

    #[cfg(test)]
    pub(super) fn bytes(&self) -> usize {
        self.literals.capacity() * 4 + (self.answers.capacity() + self.asked.capacity()) * 8 + self.maps.capacity() * size_of::<Map>()
            + self.maps.iter().map(|map| map.wide.capacity()).sum::<usize>()
    }
}

impl Machine<'_> {
    /// Know no kinds yet, only the questions. False if they are too many.
    pub(super) fn begin_kinds(&mut self) -> Result<bool, Stop> {
        let (program, multibyte) = (self.program, self.subject.pattern.multibyte());
        let kinds = &mut self.matcher.scan.kinds;
        kinds.maps.clear();
        kinds.answers.clear();
        kinds.literals.clear();
        kinds.oldest = 0;
        if program.pool.len() > QUESTIONS * 16 { return Ok(false); }
        let mut at = 0;
        while at < program.pool.len() {
            let (code, len) = if multibyte { emacs_char::string_char(&program.pool[at..]) } else { (regex_unibyte_to_char(program.pool[at]), 1) };
            at += len;
            let literals = &mut self.matcher.scan.kinds.literals;
            if let Err(place) = literals.binary_search(&code) { literals.insert(place, code); }
            if literals.len() > QUESTIONS { return Ok(false); }
            self.matcher.spend(4);
            self.matcher.breathe(&self.subject)?;
        }
        let kinds = &mut self.matcher.scan.kinds;
        let questions = MARKS.len() + program.classes.len() + kinds.literals.len();
        kinds.words = questions.div_ceil(64);
        Ok(questions <= QUESTIONS)
    }

    /// Ask of the character at D all there is, for MAP to know its kind.
    /// None if there are too many kinds.
    pub(super) fn sort_out(&mut self, map: usize, d: usize) -> Result<Option<u8>, Stop> {
        let (text, program) = (self.subject.text, self.program);
        let Some((code, len)) = text_char(text, d, self.reader.multibyte) else { return Ok(None) };
        let marks = self.subject.behind(d + len, program.behind | program.ahead);
        // A class may be a union of thousands.
        let asked = program.classes.iter().map(Class::tested).sum::<usize>() + self.matcher.scan.kinds.literals.len();
        gap::step(self.matcher.scan.kinds.literals.len());
        self.matcher.fuel -= asked.cast_signed() as i64;
        self.matcher.breathe(&self.subject)?;
        let (kinds, reader) = (&mut self.matcher.scan.kinds, &self.reader);
        kinds.asked.clear();
        kinds.asked.resize(kinds.words, 0);
        let marks = MARKS.into_iter().map(|mark| marks.has(mark));
        let classes = program.classes.iter().map(|class| class.step(reader, text, d) != 0);
        let literals = kinds.literals.iter().map(|&wanted| char_equal(reader, code, wanted));
        for (n, yes) in marks.chain(classes).chain(literals).enumerate() {
            kinds.asked[n / 64] |= u64::from(yes) << (n % 64);
        }
        let Some(kind) = kinds.answered() else { return Ok(None) };
        kinds.maps[map].learn(code, kind);
        Ok(Some(kind))
    }
}
