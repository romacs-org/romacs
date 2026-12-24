//! Random patterns answered after an attempt has run out of allowance. A
//! part that can never match, but only after 65,536 ways to pass nothing,
//! is put into each: whatever answers then is not the first attempt. The
//! independent matcher never sees that part, which changes no answer.

use super::plain::{Plain, Set, Tree};
use super::{Answer, FEW, LOOPS, COUNTED, MANY, Maker, expected, found, place, table};
use crate::engine::pattern::{MatchRegisters, regex_compile};
use crate::engine::syntax::DefaultSyntaxLookup;
use crate::test_utils::{Rng, match_at};
use crate::{CompiledPattern, Search, Stop, Window};

/// Two ways to pass nothing, so often: at least 131,072 instructions run
/// before an attempt has tried them all. An allowance for a text of a few
/// characters must be less, or these tests see attempts only.
const BURN_ARMS: usize = 16;
const BURN_WORK: u64 = 2 << BURN_ARMS;

/// Characters no text here has.
const NEVER: Set = Set::AnyOf("%&");

fn burn() -> Tree {
    let nothing = || Tree::Seq(Vec::new());
    let mut all: Vec<_> = (0..BURN_ARMS).map(|_| Tree::Either(vec![nothing(), nothing()])).collect();
    // Any character may come first, so that no look ahead spares the work.
    all.extend([Tree::Either(vec![Tree::Set(Set::NotNewline), Tree::Char('\n')]), Tree::Set(NEVER)]);
    Tree::Seq(all)
}

fn again(tree: &Tree) -> bool {
    match tree {
        Tree::Again(_) => true,
        Tree::Seq(all) | Tree::Either(all) => all.iter().any(again),
        Tree::Group(_, body) | Tree::Loop { body, .. } => again(body),
        _ => false,
    }
}

fn sequences(tree: &Tree) -> usize {
    match tree {
        Tree::Seq(all) => 1 + all.iter().map(sequences).sum::<usize>(),
        Tree::Either(all) => all.iter().map(sequences).sum(),
        Tree::Group(_, body) | Tree::Loop { body, .. } => sequences(body),
        _ => 0,
    }
}

/// Put `\(?:BURN\|\)` into the sequence of TREE that LEFT counts down to.
fn burn_within(tree: &mut Tree, left: &mut usize, rng: &mut Rng) {
    match tree {
        Tree::Seq(all) => {
            if *left == 0 { all.insert(rng.below(all.len() + 1), Tree::Either(vec![burn(), Tree::Seq(Vec::new())])); }
            // Past zero it matches no other.
            *left = left.wrapping_sub(1);
            for part in all { burn_within(part, left, rng); }
        }
        Tree::Either(all) => for arm in all { burn_within(arm, left, rng); },
        Tree::Group(_, body) | Tree::Loop { body, .. } => burn_within(body, left, rng),
        _ => {}
    }
}

/// TREE with a part that burns the allowance before it, after it has failed
/// or matched, or somewhere within.
fn burning(tree: &Tree, rng: &mut Rng) -> Tree {
    match rng.below(4) {
        0 => Tree::Either(vec![burn(), tree.clone()]),
        1 => Tree::Either(vec![tree.clone(), burn()]),
        _ => {
            let mut tree = tree.clone();
            let mut at = rng.below(sequences(&tree));
            burn_within(&mut tree, &mut at, rng);
            tree
        }
    }
}

/// A pattern without a back reference, and its groups and loops.
fn random_tree(rng: &mut Rng, case: usize, letters: &'static [char]) -> (Tree, usize, usize) {
    let (loop_kinds, empty) = if case.is_multiple_of(3) { (COUNTED, 2) } else { (LOOPS, 4) };
    loop {
        let mut maker = Maker { rng, letters, loop_kinds, empty, groups: 0, closed: Vec::new(), loops: 0 };
        let tree = if case.is_multiple_of(2) { maker.nested_pattern() } else { maker.sequence(2) };
        let (groups, loops) = (maker.groups, maker.loops);
        if !again(&tree) { return (tree, groups, loops); }
    }
}

/// The search did not try all the ways to pass nothing.
#[test]
fn the_burning_part_uses_up_an_attempt() {
    let pattern = regex_compile(&burn().source(), false, false).expect("compiles");
    let mut search = Search::default();
    let window = Window { text: b"a", stop: 1, more: false, point: 0, syntax: &DefaultSyntaxLookup, quit: &|| false };
    assert_eq!(search.match_at(&pattern, window, 0), Ok(None));
    assert!(search.work() > 4 * BURN_ARMS as u64, "{} work: the compiler dropped the empty arms", search.work());
    assert!(search.work() < BURN_WORK, "{} work: an attempt may do it all, so BURN_ARMS is too low", search.work());
}

#[derive(Debug, Default)]
struct Tally { compared: usize, matched: usize, early: usize }

/// What a window that ends early may say: nothing the whole text belies.
fn compare_early(pattern: &CompiledPattern, plain: &Plain<'_>, text: &str, rng: &mut Rng, tally: &mut Tally) {
    let (start, stop) = (rng.below(plain.text.len() + 1), rng.below(plain.text.len() + 1));
    if start >= stop { return; }
    let Ok(whole) = plain.find(start..stop) else { return };
    let mut search = Search::default();
    let window = Window { text: text.as_bytes(), stop: plain.byte(stop), more: true, point: plain.byte(plain.point), syntax: plain.table, quit: &|| false };
    let answer = search.find(pattern, window, plain.byte(start), plain.byte(stop));
    let what = || format!("{:?} (fold {}, posix {}) on {text:?} from {start} to {stop}, more after", plain.tree.source(), plain.fold, plain.posix);
    match answer {
        Err(Stop::More(from)) => assert!(whole.is_none_or(|(at, _)| at >= from), "{}: More({from})", what()),
        Err(stop) => panic!("{}: {stop:?}", what()),
        Ok(found) => {
            assert_eq!(found.map(|found| (found.start, search.registers())), whole, "{}", what());
            tally.early += 1;
        }
    }
}

#[test]
fn what_takes_over_answers_as_the_plain_matcher() {
    let mut rng = Rng(0x2026_1226);
    let mut tally = Tally::default();
    for case in 0..1500 {
        let letters = if case % 4 == 0 { MANY } else { FEW };
        let (tree, groups, loops) = random_tree(&mut rng, case, letters);
        let (fold, posix) = (rng.below(3) == 0, rng.below(4) == 0);
        let source = burning(&tree, &mut rng).source();
        let pattern = regex_compile(&source, posix, fold).unwrap_or_else(|_| panic!("{source:?} compiles"));
        for _ in 0..4 {
            let text: Vec<char> = (0..rng.below(13)).map(|_| letters[rng.below(letters.len())]).collect();
            let place = place(&mut rng, text.len());
            let table = table(&mut rng, letters);
            let plain = Plain { tree: &tree, groups, loops, fold, posix, table: &table, text: &text, stop: text.len(), point: place.point };
            let Ok(expected) = expected(&plain, place) else { continue };
            let text: String = text.iter().collect();
            assert_eq!(found(&pattern, &text, &plain, place), expected,
                "{:?} as {source:?} (fold {fold}, posix {posix}, {table:?}) on {text:?}, {place:?}", tree.source());
            tally.compared += 1;
            tally.matched += usize::from(expected[0].is_some());
            compare_early(&pattern, &plain, &text, &mut rng, &mut tally);
        }
    }
    assert!(tally.compared > 5000 && tally.matched > 1000 && tally.early > 300, "{tally:?}");
}

/// The next match from ORIGIN down or up, as ALONE has it for each start.
fn nearest(alone: &[Answer], origin: usize, forward: bool) -> Option<(usize, &MatchRegisters)> {
    let of = |at: usize| alone[at].as_ref().map(|(_, registers)| (at, registers));
    if forward { (origin..alone.len()).find_map(of) } else { (0..=origin).rev().find_map(of) }
}

/// Every match from one end of TEXT to the other, or the first few.
fn walk(pattern: &CompiledPattern, text: &str, alone: &[Answer], forward: bool) -> usize {
    let mut origin = if forward { 0 } else { text.len() };
    for seen in 0..12 {
        let mut search = Search::default();
        let window = Window { text: text.as_bytes(), stop: text.len(), more: false, point: 0, syntax: &DefaultSyntaxLookup, quit: &|| false };
        let found = search.find(pattern, window, origin, if forward { text.len() } else { 0 }).expect("an answer");
        let found = found.map(|found| (found.start, search.registers()));
        let wanted = nearest(alone, origin, forward);
        assert_eq!(found.as_ref().map(|(at, regs)| (*at, regs)), wanted, "from {origin}, forward {forward}");
        let Some((at, _)) = wanted else { return seen };
        if at == if forward { text.len() } else { 0 } { return seen + 1; }
        origin = if forward { at + 1 } else { at - 1 };
    }
    12
}

/// Matches that need one of a few characters far apart in 5,000 or more.
#[test]
fn long_searches_agree_with_every_start_alone() {
    let mut rng = Rng(0x2026_1227);
    let (mut matches, mut patterns) = (0, 0);
    while patterns < 40 {
        let (tree, ..) = random_tree(&mut rng, patterns, FEW);
        let rare = Tree::Seq(vec![tree, Tree::Set(Set::AnyOf(";,"))]);
        let apart = [150, 1500][patterns % 2];
        let text: String = (0..5000 + rng.below(1000)).map(|_| if rng.below(apart) == 0 { ';' } else { [' ', '\n', 'a', 'a', 'b', 'x', 'c'][rng.below(7)] }).collect();
        let pattern = regex_compile(&rare.source(), false, false).expect("compiles");
        let alone: Vec<Answer> = (0..=text.len()).map(|at| match_at(&pattern, text.as_bytes(), at, text.len(), &DefaultSyntaxLookup, 0, false).expect("an answer")).collect();
        let burning = regex_compile(&burning(&rare, &mut rng).source(), false, false).expect("compiles");
        println!("{:?}", rare.source());
        matches += walk(&burning, &text, &alone, false) + walk(&burning, &text, &alone, true);
        patterns += 1;
    }
    assert!(matches > 150, "{matches} matches");
}
