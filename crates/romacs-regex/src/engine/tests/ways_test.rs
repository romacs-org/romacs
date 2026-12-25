//! Attempts and lockstep give one answer over any text: unibyte or not, with
//! raw bytes, with a syntax that depends on the position, under a case table
//! that folds in and out of ASCII. `reference_test` tells whether it is the
//! right one, for multibyte text and one table. Patterns are strings here,
//! not trees: groups share a number, and any alternative may be empty.
use crate::EmacsStr;
use crate::case_table::CaseTable;
use crate::engine::pattern::{CompiledPattern, regex_compile_lisp_with_translation};
use crate::engine::run::Stop;
use crate::engine::facts::{Facts, Run, Tables};
use crate::engine::search::{Search, Window};
use crate::standard::Standard;
use crate::engine::translate::CaseTranslation;
use crate::syntax_class::SyntaxClass;
use crate::test_utils::{Answer, Rng, as_good, find_within, lab, match_at};
use std::cell::Cell;
use std::sync::Arc;

#[derive(Debug)]
struct Odd;

impl CaseTable for Odd {
    fn translate(&self, c: u32) -> u32 {
        let to = match char::from_u32(c) { Some('A') => 'a', Some('b' | 'É') => 'é', Some('ß') => 'x', Some('B') => 'c', _ => return c };
        to.into()
    }
}

/// Places that have a table of their own, as a text property gives one. The
/// host may tell how far each reaches, or of one character at a time.
struct Placed { places: u64, tells: bool }

impl Placed {
    /// Often the same for two or three in a row.
    fn table(&self, at: usize) -> u64 {
        if at >= 64 || self.places >> at & 1 == 0 { 0 } else { 1 + (at / 3 % 3) as u64 }
    }
}

impl Tables for Placed {
    fn class(&self, table: u64, code: u32) -> SyntaxClass {
        match table { 0 => Standard.class(0, code), 1 => SyntaxClass::Word, 2 => SyntaxClass::Whitespace, _ => SyntaxClass::Symbol }
    }

    fn member(&self, set: u8, code: u32) -> bool {
        Standard.member(set, code)
    }

    fn varies(&self) -> bool {
        self.places != 0
    }

    fn run(&self, at: usize) -> Run {
        let table = self.table(at);
        if !self.tells { return Run { table, start: at, end: at + 1 }; }
        let other = |place: &usize| self.table(*place) != table;
        Run { table, start: (0..at.min(65)).rev().find(other).map_or(0, |at| at + 1), end: (at..65).find(other).unwrap_or(usize::MAX) }
    }
}

type Letters = &'static [&'static [u8]];
const MULTIBYTE: Letters = &[
    b"a", b"a", b"b", b"c", b"x", b"A", b"B", b" ", b"\n", b"_", "é".as_bytes(), "É".as_bytes(), "ß".as_bytes(), "\u{212a}".as_bytes(), "\u{3a40}".as_bytes(),
    // Raw bytes, as Emacs holds them.
    b"\xC1\xA9", b"\xC0\x80",
];
const UNIBYTE: Letters = &[b"a", b"a", b"b", b"c", b"x", b"A", b"B", b" ", b"\n", b"_", b"\xE9", b"\xC9", b"\xC3", b"\xA9", b"\x80",
    // Two characters here, one elsewhere.
    b"\xC3\xA9",
];
const FEW: Letters = &[b"a", b"a", b"b", b"x"];

const SETS: &[&str] = &[
    ".", "[ab]", "[^b]", "[^a\n]", "[[:space:]a]", "[[:word:]]", "[^[:space:]]", "[[:upper:]]", "[[:alpha:]b]",
    r"\w", r"\W", r"\s-", r"\S-", r"\s_", r"\Sw", r"\ca", r"\Ca", r"\c|",
];
const PLACES: &[&str] = &[r"\b", r"\B", r"\<", r"\>", r"\_<", r"\_>", r"\=", r"\'", r"\`", r"\(?:^\)", r"\(?:$\)"];
const REPEATS: &[&str] = &["", "", "*", "*", "*", "+", "?", "*?", "+?", "??", r"\{2\}", r"\{0,2\}", r"\{1,3\}", r"\{2,\}", r"\{,1\}", r"\{0\}", r"\{2,4\}"];

struct Maker<'r> { rng: &'r mut Rng, letters: Letters, left: usize, out: Vec<u8> }

impl Maker<'_> {
    fn say(&mut self, of: &[&str]) {
        self.out.extend_from_slice(of[self.rng.below(of.len())].as_bytes());
    }

    fn arms(&mut self, depth: usize) {
        for arm in 0..=self.rng.below(3) {
            if arm > 0 { self.say(&[r"\|"]); }
            if self.rng.below(5) > 0 { self.sequence(depth); }
        }
    }

    fn sequence(&mut self, depth: usize) {
        for _ in 0..=self.rng.below(3) {
            if self.left == 0 { return; }
            self.left -= 1;
            match self.rng.below(if depth == 0 { 14 } else { 24 }) {
                0..=8 => self.out.extend_from_slice(self.letters[self.rng.below(self.letters.len())]),
                9..=11 => self.say(SETS),
                12 | 13 => {
                    self.say(PLACES);
                    continue;
                }
                _ => {
                    self.say(&[r"\(", r"\(", r"\(?:", r"\(?:", r"\(?1:", r"\(?2:", r"\(?3:"]);
                    self.arms(depth - 1);
                    self.say(&[r"\)"]);
                }
            }
            self.say(REPEATS);
        }
    }
}

thread_local!(static LOOKS: Cell<u32> = const { Cell::new(0) });

/// A case that takes too long, as one may with attempts alone, is left out.
fn impatient() -> bool {
    LOOKS.set(LOOKS.get().saturating_sub(1));
    LOOKS.get() == 0
}

/// The work an attempt may do, the states a scan may hold, and whether every
/// start is tried.
const WAYS: [(Option<u64>, Option<usize>, bool); 7] = [
    (Some(0), Some(0), false), (Some(0), None, false), (Some(0), Some(3), false), (Some(2), None, false), (Some(17), Some(0), false), (None, None, false), (None, None, true),
];

struct Case<'a> {
    pattern: &'a CompiledPattern,
    text: &'a [u8],
    /// Where to start, to try the last start and to end by; where point is.
    at: [usize; 4],
    more: bool,
    table: Placed,
    looks: u32,
}

impl Case<'_> {
    /// The answers with this allowance, states of a scan and filters off or on.
    fn ask(&self, allowance: Option<u64>, states: Option<usize>, every_start: bool) -> [Answer; 2] {
        let [start, last, stop, point] = self.at;
        LOOKS.set(self.looks);
        lab(|lab| (lab.allowance, lab.states, lab.every_start, lab.quit) = (allowance, states, every_start, impatient), || [
            find_within(self.pattern, self.text, start, last.cast_signed() - start.cast_signed(), (stop, self.more), &self.table, point),
            match_at(self.pattern, self.text, start, stop, &self.table, point, self.more),
        ]).0
    }

    /// Where the match a forward search finds lies, and that of its groups,
    /// when one search sees the text in pieces that end at random.
    fn in_pieces(&self, multibyte: bool, states: usize, rng: &mut Rng) -> Option<Vec<Option<(usize, usize)>>> {
        let ([mut from, last, stop, mark], facts) = (self.at, Facts::new(&self.table as &dyn Tables));
        let places = starts(self.text, multibyte);
        let mut search = Search::default();
        search.matcher().allowance = Some(0);
        search.matcher().set_states(Some(states));
        let mut end = from;
        while from <= last {
            // The character before the start is always there.
            let low = places.iter().rev().find(|&&at| at < from).copied().unwrap_or(0);
            end = places.iter().copied().filter(|&at| at > end).nth(rng.below(3)).unwrap_or(stop).min(stop);
            let text = &self.text[low..if end == stop { self.text.len() } else { end }];
            let window = Window { text, stop: end - low, more: end < stop, base: low, facts: Some(&facts), mark, quit: &|| false };
            match search.find(self.pattern, window, from - low, last - low) {
                Ok(Some(_)) => return Some(search.groups().map(|group| group.map(|(start, end)| (start + low, end + low))).collect()),
                Ok(None) if end == stop => return None,
                Ok(None) => from = end,
                Err(Stop::More(at)) => from = low + at,
                Err(stop) => panic!("{stop:?}"),
            }
        }
        None
    }
}

fn starts(text: &[u8], multibyte: bool) -> Vec<usize> {
    (0..=text.len()).filter(|&at| !multibyte || text.get(at).is_none_or(|b| b & 0xC0 != 0x80)).collect()
}

/// A text and a search of it, either way.
fn case<'a>(pattern: &'a CompiledPattern, text: &'a [u8], multibyte: bool, rng: &mut Rng) -> Case<'a> {
    let places = starts(text, multibyte);
    let mut any = || places[rng.below(places.len())];
    let (one, other, end, point) = (any(), any(), any(), any());
    let (start, last, stop) = match rng.below(4) {
        0 => (0, text.len(), text.len()),
        1 => (text.len(), 0, text.len()),
        2 => (one.min(other), one.max(other), end.max(one.min(other))),
        _ => (one.max(other), one.min(other), end.max(one.max(other))),
    };
    let table = Placed { places: if rng.below(3) == 0 { rng.0 } else { 0 }, tells: rng.below(2) == 0 };
    Case { pattern, text, at: [start, last, stop, point], more: rng.below(3) == 0, table, looks: 60 }
}

#[derive(Debug, Default)]
struct Tally { compared: usize, matched: usize, more: usize, slow: usize, pieces: usize }

fn compare(seed: u64, patterns: usize) -> Tally {
    let mut rng = Rng(seed);
    let mut tally = Tally::default();
    for _ in 0..patterns {
        let (of_pattern, of_text) = [(false, false), (true, false), (false, true), (true, true), (true, true)][rng.below(5)];
        let few = rng.below(2) == 0;
        let letters = |multibyte| if few { FEW } else if multibyte { MULTIBYTE } else { UNIBYTE };
        let mut maker = Maker { rng: &mut rng, letters: letters(of_pattern), left: 14, out: Vec::new() };
        maker.arms(3);
        let source = maker.out;
        let translate = [None, None, Some(CaseTranslation::standard()), Some(CaseTranslation::from_case_table(Arc::new(Odd)))][rng.below(4)].clone();
        let Ok(mut pattern) = regex_compile_lisp_with_translation(&EmacsStr::new(&source, of_pattern), rng.below(4) == 0, translate, &|| false) else { continue };
        pattern.set_target_multibyte(of_text);
        for _ in 0..6 {
            let text: Vec<u8> = (0..rng.below(13)).flat_map(|_| letters(of_text)[rng.below(letters(of_text).len())]).copied().collect();
            let case = case(&pattern, &text, of_text, &mut rng);
            let alone = case.ask(Some(u64::MAX), None, false);
            if alone.iter().any(|answer| matches!(answer, Err(Stop::Quit))) { tally.slow += 1; continue; }
            for (allowance, states, every_start) in WAYS {
                // With every start tried, others may need the text to come.
                if every_start && case.more { continue; }
                let other = case.ask(allowance, states, every_start);
                assert!(as_good(&other[0], &alone[0], case.at[0], (case.text, of_text)) && other[1] == alone[1],
                    "{allowance:?} {states:?} {every_start}: {other:?}, not {alone:?}: {:?} (multibyte {of_pattern}) on {:?} (multibyte {of_text}), {:?} {:x}, more {}",
                    String::from_utf8_lossy(&source), String::from_utf8_lossy(&text), case.at, case.table.places, case.more);
            }
            if !case.more && case.at[0] <= case.at[1] && case.at[1] <= case.at[2] && let Ok(whole) = &alone[0] {
                let whole = whole.as_ref().map(|(_, found)| {
                    found.start.iter().zip(&found.end).map(|(&start, &end)| Some((usize::try_from(start).ok()?, usize::try_from(end).ok()?))).collect()
                });
                for states in [0, 3, 1000] {
                    assert_eq!(case.in_pieces(of_text, states, &mut rng), whole, "in pieces, {states}: {:?} (multibyte {of_pattern}) on {:?} (multibyte {of_text}), {:?} {:x}",
                        String::from_utf8_lossy(&source), String::from_utf8_lossy(&text), case.at, case.table.places);
                }
                tally.pieces += 1;
            }
            tally.compared += 1;
            tally.matched += usize::from(matches!(alone[0], Ok(Some(_))));
            tally.more += usize::from(matches!(alone[0], Err(Stop::More(_))));
        }
    }
    tally
}

#[test]
fn attempts_and_lockstep_agree_over_any_text() {
    let tally = compare(0x2026_1228, 6000);
    assert!(tally.compared > 20_000 && tally.matched > 5000 && tally.more > 2000 && tally.slow < 200 && tally.pieces > 5000, "{tally:?}");
}

/// Patterns and texts as small as those above never do much in a row. These
/// have thousands of something: copies, arms, groups, loops in each other or
/// bytes in a literal, of small random parts, over texts of one letter or few.
struct Large<'r> { rng: &'r mut Rng, out: Vec<u8> }

impl Large<'_> {
    /// Any size up to 2^MOST, half the time one of the largest.
    fn size(&mut self, most: usize) -> usize {
        let bits = if self.rng.below(2) == 0 { most } else { self.rng.below(most) };
        1 + self.rng.below(1 << bits)
    }

    /// Something of at most so many items.
    fn part(&mut self, most: usize) {
        let left = 1 + self.rng.below(most);
        let mut maker = Maker { rng: self.rng, letters: FEW, left, out: Vec::new() };
        maker.sequence(1);
        self.out.append(&mut maker.out);
    }

    fn many(&mut self, n: usize, of: &str) {
        for _ in 0..n { self.out.extend_from_slice(of.as_bytes()); }
    }

    fn any(&mut self, of: &[&str]) {
        let one = of[self.rng.below(of.len())];
        self.many(1, one);
    }

    fn piece(&mut self) {
        match self.rng.below(5) {
            0 => {
                self.many(1, r"\(?:");
                self.part(3);
                let copies = self.size(16).min(65_535);
                self.many(1, &format!(r"\)\{{{copies}\}}"));
            }
            1 => {
                // The same arm each time, or some would have counts, and then
                // the pattern is too large for lockstep.
                let (arms, bytes) = (self.size(13), self.size(7));
                let start = self.out.len();
                self.any(&[r"\|\(?1:", r"\|\(?:"]);
                self.many(bytes, "a");
                self.part(1);
                self.many(1, r"\)");
                let arm = self.out.split_off(start);
                self.many(1, r"\(?:");
                self.out.extend(arm.repeat(arms.min(5000)));
                self.many(1, r"\)");
            }
            2 => {
                let deep = self.size(6);
                self.many(deep, r"\(?:");
                self.part(3);
                for _ in 0..deep { self.any(&[r"\)*", r"b?\)*", r"\)*?", r"\)\{2\}"]); }
            }
            3 => {
                let groups = self.size(8).min(255);
                self.many(1, r"\(?:");
                for group in 1..=groups {
                    self.many(1, &format!(r"\(?{group}:"));
                    if self.rng.below(4) == 0 { self.part(1); }
                    self.many(1, r"\)");
                }
                self.part(2);
                let copies = self.size(11);
                self.many(1, &format!(r"\)\{{{copies}\}}"));
            }
            _ => self.part(3),
        }
    }

    fn pattern(mut self) -> Vec<u8> {
        // Half of them make every start take long.
        if self.rng.below(2) == 0 { self.many(1, r"\(?:a\|a\)*\(?:a\|a\)*q\|"); }
        for _ in 0..=self.rng.below(3) { self.piece(); }
        self.any(&["z", "[;,]", ""]);
        self.out
    }

    fn text(&mut self) -> Vec<u8> {
        let unit: &[u8] = [&b"a"[..], b"a", b"b", b"ab", b"aab "][self.rng.below(5)];
        unit.repeat(self.size(13) / unit.len() + 1)
    }
}

/// Every search here fails if it does not look for `C-g` in time
/// (`test_utils`), given up or not.
fn compare_large(seed: u64, patterns: usize) -> Tally {
    let mut rng = Rng(seed);
    let mut tally = Tally::default();
    for _ in 0..patterns {
        let source = Large { rng: &mut rng, out: Vec::new() }.pattern();
        let Ok(pattern) = regex_compile_lisp_with_translation(&EmacsStr::new(&source, true), rng.below(4) == 0, None, &|| false) else { continue };
        for _ in 0..2 {
            let text = Large { rng: &mut rng, out: Vec::new() }.text();
            let case = Case { more: false, looks: 120, ..case(&pattern, &text, true, &mut rng) };
            let [alone, at_once, usual] = [Some(u64::MAX), Some(0), None].map(|allowance| case.ask(allowance, None, false));
            for (one, other) in [(&alone, &at_once), (&alone, &usual), (&at_once, &usual)].iter().flat_map(|(one, other)| one.iter().zip(*other)) {
                if one.is_err() || other.is_err() { tally.slow += 1; continue; }
                assert_eq!(one, other, "{:.300} on {} bytes, {:?} {:x}", String::from_utf8_lossy(&source), text.len(), case.at, case.table.places);
                tally.compared += 1;
                tally.matched += usize::from(matches!(one, Ok(Some(_))));
            }
        }
    }
    tally
}

#[test]
fn large_patterns_agree_and_look_in_time() {
    let tally = compare_large(8, 500);
    assert!(tally.compared > 3000 && tally.matched > 700 && tally.slow < 2500, "{tally:?}");
}
