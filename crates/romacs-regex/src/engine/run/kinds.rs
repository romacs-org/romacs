//! Characters a pattern cannot tell apart, by a small number for each sort.
//!
//! What it may ask of a character is one list of questions: is it in this
//! class, does it fold to this one of its literals, does it end a line, is it
//! part of a word or a symbol. Those with the same answers are of one kind.

use super::super::class::regex_unibyte_to_char;
use super::super::facts::{Behind, text_char};
use super::super::one_char::{Reader, char_equal};
use super::super::pattern::CompiledPattern;
use super::super::program::Inst;
use super::Machine;
use crate::emacs_char;

/// The kinds there may be, and the number of none: not known yet.
pub(super) const UNKNOWN: u8 = 63;
/// The questions there may be. Each new character is asked them all.
const QUESTIONS: usize = 1 << 10;
/// Tables whose characters are remembered, and those past ASCII of each.
const TABLES: usize = 4;
const WIDE: usize = 64;

/// The kinds of the characters seen in one table.
#[derive(Clone, Copy)]
pub(super) struct Map {
    table: u64,
    /// By byte: past ASCII none is known.
    ascii: [u8; 256],
    wide: [(u32, u8); WIDE],
}

const EMPTY: Map = Map { table: 0, ascii: [UNKNOWN; 256], wide: [(0, UNKNOWN); WIDE] };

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
        let Some((code, len)) = text_char(text, d, multibyte) else { return (UNKNOWN, 1) };
        let (known, kind) = self.wide[code as usize % WIDE];
        (if known == code { kind } else { UNKNOWN }, len)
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
        if code < 0x80 { self.ascii[code as usize] = kind; } else { self.wide[code as usize % WIDE] = (code, kind); }
    }
}

#[derive(Default)]
pub(super) struct Kinds {
    /// The characters of the literals, each once.
    literals: Vec<u32>,
    /// What the pattern asks of the character before a gap, and after it.
    pub(super) behind: Behind,
    ahead: Behind,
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
    /// Begin with PATTERN. False if it asks too much.
    pub(super) fn begin(&mut self, pattern: &CompiledPattern) -> bool {
        let program = &pattern.program;
        (self.behind, self.ahead) = (Behind::default(), Behind::default());
        for inst in &program.insts {
            if let Inst::Assert(mark) = inst {
                self.behind = self.behind | mark.asks_behind();
                self.ahead = self.ahead | mark.asks_ahead();
            }
        }
        self.maps.clear();
        self.answers.clear();
        self.oldest = 0;
        self.literals.clear();
        if program.pool.len() > QUESTIONS * 16 { return false; }
        let mut at = 0;
        while at < program.pool.len() {
            let (code, len) = if pattern.multibyte() { emacs_char::string_char(&program.pool[at..]) } else { (regex_unibyte_to_char(program.pool[at]), 1) };
            self.literals.push(code);
            at += len;
        }
        self.literals.sort_unstable();
        self.literals.dedup();
        let questions = 3 + program.classes.len() + self.literals.len();
        self.words = questions.div_ceil(64);
        questions <= QUESTIONS
    }

    /// The map of TABLE, one of the last few.
    pub(super) fn map(&mut self, table: u64) -> usize {
        if let Some(known) = self.maps.iter().position(|map| map.table == table) { return known; }
        let new = Map { table, ..EMPTY };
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
    }
}

impl Machine<'_> {
    /// Ask of the character at D all there is, for MAP to know its kind.
    /// None if there are too many kinds.
    pub(super) fn sort_out(&mut self, map: usize, d: usize) -> Option<u8> {
        let (text, program) = (self.subject.text, self.program);
        let (code, len) = text_char(text, d, self.reader.multibyte)?;
        let asked = self.matcher.scan.kinds.behind | self.matcher.scan.kinds.ahead;
        let marks = self.subject.behind(d + len, asked);
        self.matcher.spend(program.classes.len() + self.matcher.scan.kinds.literals.len());
        let kinds = &mut self.matcher.scan.kinds;
        kinds.asked.clear();
        kinds.asked.resize(kinds.words, 0);
        let reader: &Reader<'_> = &self.reader;
        let marks = [Behind::NEWLINE, Behind::WORD, Behind::SYMBOL].into_iter().map(|mark| marks.has(mark));
        let classes = program.classes.iter().map(|class| class.step(reader, text, d) != 0);
        let literals = kinds.literals.iter().map(|&wanted| char_equal(reader, code, wanted));
        for (n, yes) in marks.chain(classes).chain(literals).enumerate() {
            kinds.asked[n / 64] |= u64::from(yes) << (n % 64);
        }
        let kind = kinds.answered()?;
        kinds.maps[map].learn(code, kind);
        Some(kind)
    }
}
