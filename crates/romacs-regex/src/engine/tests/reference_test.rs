//! Random patterns over small texts, answered as [`plain`] answers them:
//! every register, however the search goes, in both directions and at
//! one position.

#[path = "plain_test.rs"]
mod plain;
#[path = "judge_test.rs"]
mod judge;
#[path = "takeover_test.rs"]
mod takeover;

use crate::engine::pattern::{CompiledPattern, MatchRegisters, regex_compile};
use crate::standard::Standard;
use crate::test_utils::{Rng, re_match, re_search, as_good, by};
use crate::syntax_class::SyntaxClass;
use plain::{Boundary, Changed, Plain, Set, Tree};

/// The work an attempt may do, and the states a scan may hold.
const WAYS: [(Option<u64>, Option<usize>); 8] = [
    (None, None), (Some(u64::MAX), None), (Some(0), Some(0)), (Some(0), None), (Some(0), Some(3)), (Some(3), Some(0)), (Some(9), None), (Some(40), Some(6)),
];

type Answer = Option<(usize, MatchRegisters)>;

/// Letters dense enough to match, both cases of some, and characters whose
/// bytes a fold of bytes would confuse.
const MANY: &[char] = &['a', 'a', 'A', 'b', 'é', 'É', '\u{3a40}', 'k', '\u{212a}', 'c', ' ', '\n', '_', '-'];
const FEW: &[char] = &['a', 'a', 'a', 'b', 'b', 'x', 'c'];
const SETS: &[Set] = &[
    Set::NotNewline, Set::NotNewline, Set::AnyOf("ab"), Set::NoneOf("b"), Set::AnyOf("aé"), Set::Word, Set::NotWord,
    Set::Space, Set::NotSpace, Set::Alpha,
    Set::Class { class: SyntaxClass::Whitespace, negate: false }, Set::Class { class: SyntaxClass::Whitespace, negate: true },
    Set::Class { class: SyntaxClass::Word, negate: false }, Set::Class { class: SyntaxClass::Word, negate: true },
];
/// Every small letter that shares its capital with another, each beside that
/// other and the capital.
const SHARED: &[&[char]] = &[
    &['σ', 'ς', 'Σ', 'ς', 'β', 'ϐ', 'Β', 'a', ' '],
    &['θ', 'ϑ', 'Θ', 'φ', 'ϕ', 'Φ', 'π', 'ϖ', 'Π'],
    &['κ', 'ϰ', 'Κ', 'ρ', 'ϱ', 'Ρ', 'ε', 'ϵ', 'Ε'],
    &['ι', '\u{345}', '\u{1fbe}', 'Ι', 'μ', '\u{b5}', 'Μ', 'ṡ', 'ẛ', 'Ṡ'],
    &['в', '\u{1c80}', 'В', 'д', '\u{1c81}', 'Д', 'о', '\u{1c82}', 'О', 'с', '\u{1c83}', 'С'],
    &['т', '\u{1c84}', '\u{1c85}', 'Т', 'ъ', '\u{1c86}', 'Ъ', 'ѣ', '\u{1c87}', 'Ѣ', 'ꙋ', '\u{1c88}', 'Ꙋ'],
];
const SHARED_SETS: &[Set] = &[
    Set::Between('α', 'ω'), Set::Between('ς', 'ς'), Set::Between('Α', 'Ρ'), Set::Between('а', 'я'), Set::Between('ϐ', 'ϱ'),
    Set::AnyOf("ςϐ\u{b5}"), Set::AnyOf("ΣΘΤ"), Set::NoneOf("σρт"), Set::NoneOf("ς\u{1c82}"), Set::NotNewline, Set::Word,
    Set::Class { class: SyntaxClass::Word, negate: false },
];
const SYNTAXES: &[SyntaxClass] = &[SyntaxClass::Word, SyntaxClass::Whitespace, SyntaxClass::Whitespace, SyntaxClass::Symbol, SyntaxClass::Punctuation];
const BOUNDARIES: &[Boundary] = &[
    Boundary::Line, Boundary::LineEnd, Boundary::Text, Boundary::TextEnd, Boundary::Point, Boundary::Word,
    Boundary::NotWord, Boundary::WordStart, Boundary::WordEnd, Boundary::SymbolStart, Boundary::SymbolEnd,
];
/// Least, most and whether lazy.
const LOOPS: &[(u32, Option<u32>, bool)] = &[
    (0, None, false), (0, None, false), (1, None, false), (1, None, false), (0, Some(1), false), (0, None, true),
    (1, None, true), (0, Some(1), true), (0, Some(2), false), (2, None, false), (1, Some(3), false), (2, Some(2), false), (0, Some(0), false),
];

const COUNTED: &[(u32, Option<u32>, bool)] = &[(0, None, false), (0, None, true), (0, Some(1), true), (2, Some(2), false), (2, None, false), (1, Some(3), false), (3, None, false), (3, Some(3), false), (2, Some(5), false), (0, Some(3), false), (4, Some(6), false)];

/// A pattern in the making.
struct Maker<'r> {
    rng: &'r mut Rng,
    letters: &'static [char],
    sets: &'static [Set],
    loop_kinds: &'static [(u32, Option<u32>, bool)],
    /// One group in so many can match empty.
    empty: usize,
    groups: usize,
    /// Groups a back reference may name.
    closed: Vec<usize>,
    loops: usize,
}

impl Maker<'_> {
    fn one<T: Copy>(&mut self, of: &[T]) -> T {
        of[self.rng.below(of.len())]
    }

    fn odds(&mut self, of: usize) -> bool {
        self.rng.below(of) == 0
    }

    fn atom(&mut self) -> Tree {
        let few = self.letters.len() == FEW.len();
        match self.rng.below(if few { 12 } else { 20 }) {
            0 if !self.closed.is_empty() => { let group = self.rng.below(self.closed.len()); Tree::Again(self.closed[group]) }
            1 | 2 => Tree::Set(Set::NotNewline),
            12..=15 => Tree::Set(self.one(self.sets)),
            16 | 17 => Tree::At(self.one(BOUNDARIES)),
            _ => Tree::Char(self.one(self.letters)),
        }
    }

    fn looped(&mut self, body: Tree) -> Tree {
        let (min, max, lazy) = self.one(self.loop_kinds);
        self.loops += 1;
        Tree::Loop { id: self.loops - 1, body: Box::new(body), min, max, lazy }
    }

    /// A sequence. At a DEPTH, some parts are groups or alternatives.
    fn sequence(&mut self, depth: usize) -> Tree {
        let mut all = Vec::new();
        for part in 0..=self.rng.below(4) {
            let nested = depth > 0 && self.rng.below(5) < 2;
            let mut tree = if nested { self.nest(depth - 1) } else { self.atom() };
            if if part == 0 || nested { !self.odds(3) } else { self.odds(4) } { tree = self.looped(tree); }
            if self.odds(16) { tree = self.looped(tree); }
            all.push(tree);
        }
        Tree::Seq(all)
    }

    fn nest(&mut self, depth: usize) -> Tree {
        let group = (self.groups < 9 && !self.odds(3)).then(|| { self.groups += 1; self.groups });
        let arms = if self.odds(3) { 2 + self.rng.below(2) } else { 1 };
        let mut arms: Vec<_> = (0..arms).map(|_| if self.odds(self.empty) { Tree::Seq(Vec::new()) } else { self.sequence(depth) }).collect();
        let body = if arms.len() == 1 { arms.remove(0) } else { Tree::Either(arms) };
        self.grouped(group, body)
    }

    fn grouped(&mut self, group: Option<usize>, body: Tree) -> Tree {
        let Some(group) = group else { return body };
        self.closed.push(group);
        Tree::Group(group, Box::new(body))
    }

    /// A loop over a group that begins with a loop, one in another: what a
    /// search remembers of one visit must not speak for the next.
    fn loops_in_loops(&mut self, depth: usize) -> Tree {
        let group = (!self.odds(3)).then(|| { self.groups += 1; self.groups });
        let mut all = Vec::new();
        if self.odds(6) { all.push(Tree::At(self.one(BOUNDARIES))); }
        if depth > 0 && self.odds(2) {
            all.push(self.loops_in_loops(depth - 1));
        } else {
            let atom = self.atom();
            all.push(self.looped(atom));
        }
        for _ in 0..self.rng.below(4) {
            let atom = self.atom();
            let atom = if self.odds(self.empty) { Tree::Either(vec![atom, Tree::Seq(Vec::new())]) } else { atom };
            all.push(if self.odds(self.empty) { self.looped(atom) } else { atom });
        }
        let mut body = Tree::Seq(all);
        if self.odds(self.empty) { body = Tree::Either(vec![body, Tree::Seq(Vec::new())]); }
        let body = self.grouped(group, body);
        self.looped(body)
    }

    fn classes(&mut self) -> Tree {
        Tree::Seq((0..=self.rng.below(2)).map(|_| {
            let set = Tree::Set(self.one(&SETS[5..]));
            let one = if self.odds(3) { Tree::Either(vec![set, self.atom()]) } else { set };
            if self.odds(3) { self.looped(one) } else { one }
        }).collect())
    }

    /// Of these, one that a text of few letters often all but matches.
    fn nested_pattern(&mut self) -> Tree {
        let mut all = Vec::new();
        if self.odds(4) { all.push(self.atom()); }
        all.push(self.loops_in_loops(2));
        if self.odds(6) && let Some(&group) = self.closed.last() { all.push(Tree::Again(group)); }
        all.push(match self.rng.below(8) {
            0..=4 => Tree::Char('c'),
            5 => Tree::At(Boundary::Point),
            6 => Tree::At(self.one(BOUNDARIES)),
            _ => self.atom(),
        });
        Tree::Seq(all)
    }
}

/// What the patterns of a survey are made of.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Shape {
    Mixed,
    /// Loops in loops.
    Nested,
    /// A few sets that ask the syntax table, mostly folded: what a search
    /// for the first of them passes over.
    Classes,
    /// Letters that share a capital, mostly folded.
    Shared,
}

/// A search forward from `start` to `stop`, one backward to `back`, and a
/// match at `start`, in characters.
#[derive(Clone, Copy, Debug)]
struct Place {
    start: usize,
    stop: usize,
    back: usize,
    point: usize,
}

/// Half the time the whole text, which has the most starts.
fn place(rng: &mut Rng, len: usize) -> Place {
    let mut at = || rng.below(len + 1);
    let (start, stop, back, point) = (at(), at(), at(), at());
    match rng.below(4) {
        0 | 1 => Place { start: 0, stop: len, back: 0, point },
        2 => Place { start: len, stop: len, back: 0, point },
        _ => Place { start, stop: stop.max(start), back: back.min(start), point },
    }
}

fn expected(plain: &Plain<'_>, place: Place) -> Result<[Answer; 3], ()> {
    let Place { start, stop, back, .. } = place;
    let within = |stop| Plain { stop, ..*plain };
    Ok([within(stop).find(start..=stop)?, within(start).find((back..=start).rev())?, within(plain.text.len()).match_at(start)?])
}

fn found(pattern: &CompiledPattern, text: &str, plain: &Plain<'_>, place: Place) -> [Answer; 3] {
    let [start, stop, back, point] = [place.start, place.stop, place.back, place.point].map(|at| plain.byte(at));
    let (bytes, syntax) = (text.as_bytes(), plain.table);
    [
        re_search(pattern, bytes, start, (stop - start).cast_signed(), syntax, point),
        re_search(pattern, bytes, start, -(start - back).cast_signed(), syntax, point),
        re_match(pattern, bytes, start, text.len(), syntax, point),
    ]
}

#[derive(Debug, Default)]
struct Tally {
    compared: usize,
    matched: usize,
    too_long: usize,
    /// Backward searches to point that a tighter limit cut short.
    cut: usize,
    /// Windows that end early and left the answer to the next.
    more: usize,
}

/// A pattern that must end at point, searched back from it, has the same
/// answer within its tighter limit.
fn compare_to_point(pattern: &CompiledPattern, text: &str, plain: &Plain<'_>, tally: &mut Tally) -> Result<(), ()> {
    let point = plain.byte(plain.point);
    let Some(limit) = pattern.backward_point_limit(point, 0, point) else { return Ok(()) };
    let wanted = Plain { stop: plain.point, ..*plain }.find((0..=plain.point).rev())?;
    let found = re_search(pattern, text.as_bytes(), point, -(point - limit).cast_signed(), plain.table, point);
    assert_eq!(found, wanted, "{:?} (fold {}) back from {point} to {limit} in {text:?}", plain.tree.source(), plain.fold);
    tally.cut += 1;
    Ok(())
}

fn compare(pattern: &CompiledPattern, plain: &Plain<'_>, place: Place, tally: &mut Tally) {
    let text: String = plain.text.iter().collect();
    let Ok(expected) = expected(plain, place) else {
        tally.too_long += 1;
        return;
    };
    for how in WAYS {
        assert_eq!(
            by(how, || found(pattern, &text, plain, place)), expected,
            "{:?} (fold {}, {:?}) {how:?} on {text:?}, {place:?}", plain.tree.source(), plain.fold, plain.table,
        );
    }
    // A window that ends early, where the text goes on.
    let [start, stop, back, point] = [place.start, place.stop, place.back, place.point].map(|at| plain.byte(at));
    let early = |how| by(how, || {
        let (bytes, syntax) = (text.as_bytes(), plain.table as &dyn crate::engine::facts::Tables);
        [
            crate::test_utils::find_within(pattern, bytes, start, (stop - start).cast_signed(), (stop, true), syntax, point),
            crate::test_utils::find_within(pattern, bytes, start, -(start - back).cast_signed(), (stop, true), syntax, point),
            crate::test_utils::match_at(pattern, bytes, start, stop, syntax, point, true),
        ]
    });
    // Attempts alone say which start wants more; a scan may name an earlier place.
    let one = early((Some(u64::MAX), None));
    for how in [(None, None), (Some(0), Some(0)), (Some(0), None), (Some(0), Some(3)), (Some(12), None)] {
        let other = early(how);
        assert!(as_good(&other[0], &one[0], start, (text.as_bytes(), true)) && other[1..] == one[1..], "early {how:?} {:?} (fold {}) on {text:?}, {place:?}: {other:?}, not {one:?}",
            plain.tree.source(), plain.fold);
    }
    tally.more += one.iter().filter(|answer| matches!(answer, Err(crate::engine::run::Stop::More(_)))).count();
    tally.compared += 1;
    tally.matched += usize::from(expected[0].is_some());
    if compare_to_point(pattern, &text, plain, tally).is_err() { tally.too_long += 1; }
}

/// Half the time the standard table, else one with a few of LETTERS changed.
fn table(rng: &mut Rng, letters: &[char]) -> Changed {
    let count = if rng.below(2) == 0 { 0 } else { 1 + rng.below(3) };
    Changed((0..count).map(|_| (letters[rng.below(letters.len())], SYNTAXES[rng.below(SYNTAXES.len())])).collect())
}

/// PATTERNS random patterns of SHAPE over eight texts each.
fn compare_random(seed: u64, patterns: usize, shape: Shape) -> Tally {
    let mut rng = Rng(seed);
    let mut tally = Tally::default();
    for case in 0..patterns {
        let letters = match shape {
            Shape::Shared => SHARED[case % SHARED.len()],
            Shape::Classes => MANY,
            _ => if case % 4 == 0 { MANY } else { FEW },
        };
        let sets = if shape == Shape::Shared { SHARED_SETS } else { SETS };
        let (loop_kinds, empty) = if shape == Shape::Nested && case % 2 == 0 { (COUNTED, 2) } else { (LOOPS, 8) };
        let mut maker = Maker { rng: &mut rng, letters, sets, loop_kinds, empty, groups: 0, closed: Vec::new(), loops: 0 };
        let tree = match shape {
            Shape::Mixed | Shape::Shared => maker.sequence(2),
            Shape::Nested => maker.nested_pattern(),
            Shape::Classes => maker.classes(),
        };
        let (groups, loops) = (maker.groups, maker.loops);
        let fold = (rng.below(3) == 0) != matches!(shape, Shape::Classes | Shape::Shared);
        let pattern = regex_compile(&tree.source(), fold).unwrap_or_else(|_| panic!("{:?} compiles", tree.source()));
        for _ in 0..8 {
            let text: Vec<char> = (0..rng.below(13)).map(|_| letters[rng.below(letters.len())]).collect();
            let place = place(&mut rng, text.len());
            let table = table(&mut rng, letters);
            let plain = Plain { tree: &tree, groups, loops, fold, table: &table, text: &text, stop: text.len(), point: place.point };
            compare(&pattern, &plain, place, &mut tally);
        }
    }
    tally
}

#[test]
fn random_patterns_answer_as_the_plain_matcher() {
    let tally = compare_random(0x2026_1222, 12_000, Shape::Mixed);
    assert!(tally.compared > 90_000 && tally.matched > 25_000, "{tally:?}");
}

#[test]
fn loops_in_loops_answer_as_the_plain_matcher() {
    let tally = compare_random(0x2026_1223, 24_000, Shape::Nested);
    assert!(tally.compared > 170_000 && tally.matched > 25_000 && tally.cut > 100, "{tally:?}");
}

#[test]
fn sets_that_ask_the_syntax_table_answer_as_the_plain_matcher() {
    let tally = compare_random(0x2026_1224, 6000, Shape::Classes);
    assert!(tally.compared > 45_000 && tally.matched > 20_000, "{tally:?}");
}

/// However a search goes, it passes over no letter that only the case table
/// makes the same as the pattern's.
#[test]
fn letters_that_share_a_capital_answer_as_the_plain_matcher() {
    let tally = compare_random(0x2026_1225, 6000, Shape::Shared);
    assert!(tally.compared > 45_000 && tally.matched > 15_000, "{tally:?}");
}

/// More of the above: `SEED=N cargo test ... -- --ignored many_random_trees`.
#[test]
#[ignore = "a survey"]
fn many_random_trees() {
    let seed = std::env::var("SEED").ok().and_then(|seed| seed.parse().ok()).unwrap_or(1);
    for shape in [Shape::Nested, Shape::Mixed, Shape::Classes, Shape::Shared] { println!("{:?}", compare_random(seed, 40_000, shape)); }
}

/// An empty iteration in one round of a counted loop ends the inner loop in
/// the next. A path without it still has that iteration to try.
#[test]
fn an_empty_iteration_bars_only_the_paths_that_made_it() {
    let source = r"\(\(?:\<\)\{2\}\(?:\|xx\|\)\(b[[:alpha:]]??\|\)*\)\{2\}\_>";
    let pattern = regex_compile(source, false).expect("compiles");
    for how in WAYS {
        let regs = by(how, || re_search(&pattern, b"b\nK", 0, 3, &Standard, 0)).expect("matches").1;
        assert_eq!((&regs.start[..], &regs.end[..]), (&[0, 0, 1][..], &[1, 1, 1][..]), "{how:?}");
    }
}

/// The first loop of a match says nothing of one the outer loop begins
/// later: GNU's answers.
#[test]
fn a_leading_run_entered_again_passes_over_no_start() {
    for source in [r"\(a+..b\)+c", r"\(a+..b\)+?c", r"\(a*..b\)+c"] {
        let pattern = regex_compile(source, false).expect("compiles");
        let regs = re_search(&pattern, b"axababc", 0, 7, &Standard, 0).expect("matches").1;
        assert_eq!([regs.start[0], regs.end[0], regs.start[1], regs.end[1]], [2, 7, 2, 6], "{source}");
    }
}
