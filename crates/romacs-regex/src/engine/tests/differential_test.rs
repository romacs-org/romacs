//! The matcher against the plainest one: [`answer`] below runs the same
//! program from every start, trying every choice, with no record, no leading
//! run, no filter and no pruning. Random patterns, small texts.

use crate::engine::one_char::{Reader, char_equal};
use crate::engine::pattern::{CompiledPattern, MatchRegisters, regex_compile, register_position};
use crate::engine::program::{Inst, Mode};
use crate::engine::run::Recording;
use crate::engine::search::{re_match, re_search};
use crate::engine::subject::{Subject, text_char};
use crate::engine::syntax::DefaultSyntaxLookup;
use crate::engine::translate::re_tr;
use crate::take_matcher_error;
use crate::test_utils::{Rng, recording};

const WAYS: [Recording; 3] = [Recording::WHEN_BUSY, Recording::ALWAYS, Recording::TINY];
const UNSET: usize = usize::MAX;
/// Steps one start may take before its case is left out.
const STEPS: usize = 50_000;

/// It has taken too many steps.
#[derive(Debug, PartialEq, Eq)]
struct TooLong;

type Answer = Option<(usize, MatchRegisters)>;

/// The character at AT of a pattern's literal and its length.
fn wanted(pattern: &CompiledPattern, literal: &[u8], at: usize) -> Option<(u32, usize)> {
    text_char(literal, at, pattern.multibyte())
}

/// Where the text at D has passed LITERAL.
fn literal(subject: &Subject<'_>, reader: &Reader<'_>, literal: &[u8], mut d: usize) -> Option<usize> {
    let mut at = 0;
    while let Some((want, width)) = wanted(subject.pattern, literal, at) {
        let (code, len) = text_char(&subject.text[..subject.stop], d, reader.multibyte)?;
        if !char_equal(reader, code, want) { return None; }
        (at, d) = (at + width, d + len);
    }
    Some(d)
}

/// Where the text at D has repeated FROM..TO, as many bytes, folded.
fn repeated(subject: &Subject<'_>, reader: &Reader<'_>, from: usize, to: usize, d: usize) -> Option<usize> {
    let end = d + (to - from);
    if end > subject.stop { return None; }
    let folded = |from: usize, to: usize| {
        let mut at = from;
        std::iter::from_fn(move || {
            let (code, len) = text_char(&subject.text[..to], at, reader.multibyte)?;
            at += len;
            Some(re_tr(reader.translate, code))
        })
    };
    folded(from, to).eq(folded(d, end)).then_some(end)
}

/// Every end of a one-character loop at D, the first to try last.
fn exits(subject: &Subject<'_>, reader: &Reader<'_>, inst: Inst, mut d: usize) -> Vec<usize> {
    let Inst::Run { class, min, max, mode } = inst else { return Vec::new() };
    let class = &subject.pattern.program.classes[class as usize];
    let mut ends = vec![d];
    while (max == 0 || ends.len() <= usize::from(max)) && d < subject.stop {
        let len = class.step(reader, subject.text, d);
        if len == 0 { break; }
        d += len;
        ends.push(d);
    }
    let mut ends = ends.split_off(usize::from(min).min(ends.len()));
    if mode == Mode::Lazy { ends.reverse(); }
    ends
}

/// The match at POS and its end.
fn match_at(subject: &Subject<'_>, pos: usize) -> Result<Option<(usize, MatchRegisters)>, TooLong> {
    let program = &subject.pattern.program;
    let reader = Reader { translate: subject.pattern.translation(), syntax: subject.syntax, multibyte: subject.pattern.target_multibyte() };
    let mut left = vec![(0, pos, vec![UNSET; program.slots])];
    let mut best: Option<(usize, Vec<usize>)> = None;
    let mut steps = 0;
    while let Some((mut pc, mut d, mut slots)) = left.pop() {
        loop {
            steps += 1;
            if steps > STEPS { return Err(TooLong); }
            let next = pc + 1;
            pc = match program.insts[pc] {
                Inst::Lit { at, len } => match literal(subject, &reader, &program.pool[at as usize..(at + len) as usize], d) {
                    Some(end) => { d = end; next }
                    None => break,
                },
                Inst::One(class) => {
                    let len = if d < subject.stop { program.classes[class as usize].step(&reader, subject.text, d) } else { 0 };
                    if len == 0 { break; }
                    d += len;
                    next
                }
                run @ Inst::Run { .. } => {
                    left.extend(exits(subject, &reader, run, d).into_iter().map(|end| (next, end, slots.clone())));
                    break;
                }
                Inst::Split { first, second } => {
                    left.push((second as usize, d, slots.clone()));
                    first as usize
                }
                Inst::Jump(to) => to as usize,
                Inst::Arrive => next,
                Inst::Save(slot) | Inst::Open(slot) => { slots[slot as usize] = d; next }
                Inst::Check { slot, exit } => if slots[slot as usize] == d { exit as usize } else { next },
                Inst::Zero(slot) => { slots[slot as usize] = 0; next }
                Inst::Need { slot, min, body } => if slots[slot as usize] < usize::from(min) { body as usize } else { next },
                Inst::Full { slot, max, exit } => if slots[slot as usize] >= usize::from(max) { exit as usize } else { next },
                Inst::Inc { slot, limit } => {
                    let count = &mut slots[slot as usize];
                    *count = usize::from(limit).min(*count + 1);
                    next
                }
                Inst::Assert(assertion) => if subject.holds(assertion, d) { next } else { break },
                Inst::Backref(group) => {
                    let (from, to) = (slots[2 * usize::from(group)], slots[2 * usize::from(group) + 1]);
                    let end = if from == UNSET || to == UNSET || from > to { None } else { repeated(subject, &reader, from, to, d) };
                    match end { Some(end) => { d = end; next } None => break }
                }
                Inst::Match => {
                    if best.as_ref().is_none_or(|&(end, _)| d > end) { best = Some((d, slots)); }
                    if !program.posix { left.clear(); }
                    break;
                }
                Inst::Fail => break,
            }
        }
    }
    let position = |slot: usize| if slot == UNSET { -1 } else { register_position(slot) };
    Ok(best.map(|(end, slots)| {
        let mut registers = MatchRegisters::new(program.groups + 1);
        (registers.start[0], registers.end[0]) = (register_position(pos), register_position(end));
        for group in 1..=program.groups {
            (registers.start[group], registers.end[group]) = (position(slots[2 * group]), position(slots[2 * group + 1]));
        }
        (end, registers)
    }))
}

/// The first match from STARTS, a match ending by STOP.
fn answer(pattern: &CompiledPattern, text: &[u8], starts: impl Iterator<Item = usize>, stop: usize, point: usize) -> Result<Answer, TooLong> {
    let subject = Subject { pattern, text, stop, syntax: &DefaultSyntaxLookup, point };
    let boundary = |at: usize| !pattern.target_multibyte() || text.get(at).is_none_or(|b| b & 0xC0 != 0x80);
    for start in starts.filter(|&at| boundary(at)) {
        if let Some((_, registers)) = match_at(&subject, start)? { return Ok(Some((start, registers))); }
    }
    Ok(None)
}

/// A place to search: forward from START to STOP, backward from START to
/// STOP, and a match at START up to the text's end.
#[derive(Clone, Copy, Debug)]
struct Place {
    start: usize,
    stop: usize,
    back: usize,
    point: usize,
}

fn expected(pattern: &CompiledPattern, text: &[u8], place: Place) -> Result<[Answer; 3], TooLong> {
    let Place { start, stop, back, point } = place;
    let subject = Subject { pattern, text, stop: text.len(), syntax: &DefaultSyntaxLookup, point };
    Ok([
        answer(pattern, text, start..=stop, stop, point)?,
        answer(pattern, text, (back..=start).rev(), start, point)?,
        match_at(&subject, start)?,
    ])
}

fn found(pattern: &CompiledPattern, text: &[u8], place: Place) -> [Answer; 3] {
    let Place { start, stop, back, point } = place;
    let syntax = &DefaultSyntaxLookup;
    let answers = [
        re_search(pattern, text, start, (stop - start).cast_signed(), syntax, point),
        re_search(pattern, text, start, -(start - back).cast_signed(), syntax, point),
        re_match(pattern, text, start, text.len(), syntax, point),
    ];
    assert_eq!(take_matcher_error(), None);
    answers
}

const ATOMS: &[&str] = &[
    "a",
    "b",
    "ab",
    ".",
    "[ab]",
    "[^a]",
    "\\w",
    "\\W",
    "\\s-",
    "\\S-",
    "\\sw",
    "é",
    "\\b",
    "\\B",
    "\\<",
    "\\>",
    "\\_<",
    "\\_>",
    "^",
    "$",
    "\\`",
    "\\'",
    "\\=",
    "\\cl",
    "[[:alpha:]]",
    "_",
];
const QUANTIFIERS: &[&str] = &["", "", "", "*", "+", "?", "*?", "+?", "??", "\\{0,2\\}", "\\{2,3\\}"];

fn gen_pattern(rng: &mut Rng, depth: usize) -> String {
    let mut out = String::new();
    let terms = 1 + rng.below(3);
    for _ in 0..terms {
        if depth > 0 && rng.below(3) == 0 {
            out.push_str(rng.pick(&["\\(", "\\(?:"]));
            let arms = 1 + rng.below(3);
            for arm in 0..arms {
                if arm > 0 {
                    out.push_str("\\|");
                }
                // An empty arm makes the group nullable.
                if rng.below(5) != 0 {
                    out.push_str(&gen_pattern(rng, depth - 1));
                }
            }
            out.push_str("\\)");
        } else {
            out.push_str(rng.pick(ATOMS));
        }
        out.push_str(rng.pick(QUANTIFIERS));
    }
    out
}

fn gen_text(rng: &mut Rng, max_len: usize) -> Vec<u8> {
    let mut text = String::new();
    for _ in 0..rng.below(max_len + 1) {
        text.push_str(rng.pick(&["a", "a", "b", " ", "\n", "é", "_", "-"]));
    }
    text.into_bytes()
}

fn char_boundaries(text: &[u8]) -> Vec<usize> {
    (0..=text.len())
        .filter(|&i| i == text.len() || (text[i] & 0xC0) != 0x80)
        .collect()
}

/// A loop over a group that begins with a loop, one in another: what a
/// search remembers of one visit must not speak for the next. FEW letters
/// make the visits meet.
fn gen_nest(rng: &mut Rng, depth: usize, few: bool) -> String {
    const LOOPS: &[&str] = &["*", "+", "+", "?", "*?", "+?", "\\{2,\\}", "\\{0,2\\}", "\\{1,3\\}", "*\\{2\\}", "+\\{1,2\\}"];
    let letters: &[&str] = if few { &["a", "a", "b", "."] } else { &["a", "a", "b", ".", "[ab]", "[^b]", "\\w", "é", "k", "\\_<"] };
    let mut out = rng.pick(&["\\(", "\\(", "\\(?:"]).to_owned();
    if depth > 0 && rng.below(3) == 0 {
        out += &gen_nest(rng, depth - 1, few);
    } else {
        out += rng.pick(letters);
        out += rng.pick(LOOPS);
    }
    for _ in 0..rng.below(4) {
        out += rng.pick(letters);
        if rng.below(6) == 0 { out += rng.pick(LOOPS); }
    }
    if rng.below(6) == 0 { out += &("\\|".to_owned() + rng.pick(letters)); }
    out += "\\)";
    out + rng.pick(LOOPS)
}

fn gen_nested_pattern(rng: &mut Rng, few: bool) -> String {
    let mut out = rng.pick(&["", "", "", "", "b", "^"]).to_owned();
    out += &gen_nest(rng, 2, few);
    if rng.below(6) == 0 { out += "\\1"; }
    out + rng.pick(&["", "a", "b", "c", "c", "c", "c", "\\'"])
}

/// Letters dense enough to match, or both cases of some, and characters
/// whose bytes a fold of bytes would confuse.
fn gen_nested_text(rng: &mut Rng, few: bool) -> Vec<u8> {
    let letters: &[&str] = if few { &["a", "a", "b", "x", "c"] } else { &["a", "A", "b", "é", "É", "\u{3a40}", "k", "\u{212a}", "c", "\n"] };
    (0..rng.below(13)).map(|_| rng.pick(letters)).collect::<String>().into_bytes()
}

/// Half the time the whole text, which has the most starts.
fn gen_place(rng: &mut Rng, text: &[u8]) -> Place {
    let bounds = char_boundaries(text);
    let mut at = || bounds[rng.below(bounds.len())];
    let (start, stop, back, point) = (at(), at(), at(), at());
    match rng.below(4) {
        0 | 1 => Place { start: 0, stop: text.len(), back: 0, point },
        2 => Place { start: text.len(), stop: text.len(), back: 0, point },
        _ => Place { start, stop: stop.max(start), back: back.min(start), point },
    }
}

#[derive(Debug, Default)]
struct Tally {
    compared: usize,
    matched: usize,
    too_long: usize,
}

/// SOURCE over TEXT answers as the plainest matcher has it, whatever the
/// search records, in both directions and at one position.
fn compare(pattern: &CompiledPattern, source: &str, text: &[u8], place: Place, tally: &mut Tally) {
    let Ok(expected) = expected(pattern, text, place) else {
        tally.too_long += 1;
        return;
    };
    for how in WAYS {
        assert_eq!(
            recording(how, || found(pattern, text, place)),
            expected,
            "{source:?} (fold {}, posix {}, multibyte {}) {how:?} on {:?}, {place:?}",
            pattern.translation().is_some(),
            pattern.program.posix,
            pattern.target_multibyte(),
            String::from_utf8_lossy(text)
        );
    }
    tally.compared += 1;
    tally.matched += usize::from(expected[0].is_some());
}

/// The pattern of SOURCE, some of them folded, POSIX or for unibyte text.
fn gen_compiled(rng: &mut Rng, source: &str) -> Option<CompiledPattern> {
    let (fold, posix) = (rng.below(3) == 0, rng.below(6) == 0);
    let mut pattern = regex_compile(source, posix, fold).ok()?;
    pattern.set_target_multibyte(rng.below(8) != 0);
    Some(pattern)
}

#[test]
fn loops_in_loops_answer_as_the_plainest_matcher() {
    let mut rng = Rng(0x2026_1222);
    let mut tally = Tally::default();
    for case in 0..12_000 {
        let few = case % 4 != 0;
        let source = gen_nested_pattern(&mut rng, few);
        let Some(pattern) = gen_compiled(&mut rng, &source) else { continue };
        for _ in 0..12 {
            let text = gen_nested_text(&mut rng, few);
            let place = gen_place(&mut rng, &text);
            compare(&pattern, &source, &text, place, &mut tally);
        }
    }
    let Tally { compared, matched, too_long } = tally;
    assert!(compared > 100_000 && matched > 30_000 && too_long * 50 < compared, "{tally:?}");
}

/// Every construct: assertions, classes, empty arms.
#[test]
fn every_construct_answers_as_the_plainest_matcher() {
    let mut rng = Rng(0x5105_2026_1018);
    let mut tally = Tally::default();
    for _ in 0..40_000 {
        let source = gen_pattern(&mut rng, 2);
        let Some(pattern) = gen_compiled(&mut rng, &source) else { continue };
        let text = gen_text(&mut rng, 10);
        let place = gen_place(&mut rng, &text);
        compare(&pattern, &source, &text, place, &mut tally);
    }
    assert!(tally.compared > 30_000 && tally.too_long * 50 < tally.compared, "{tally:?}");
}

/// The leading run of a match says nothing of one the outer loop begins
/// later: GNU's answers.
#[test]
fn a_leading_run_entered_again_passes_over_no_start() {
    for (source, text, expected) in [
        (r"\(a+..b\)+c", "axababc", [2, 7, 2, 6]),
        (r"\(a+..b\)+?c", "axababc", [2, 7, 2, 6]),
        (r"\(a*..b\)+c", "axababc", [2, 7, 2, 6]),
    ] {
        for posix in [false, true] {
            let pattern = regex_compile(source, posix, false).expect("compiles");
            let regs = re_search(&pattern, text.as_bytes(), 0, 7, &DefaultSyntaxLookup, 0).expect("matches").1;
            assert_eq!([regs.start[0], regs.end[0], regs.start[1], regs.end[1]], expected, "{source} posix={posix}");
        }
    }
}
