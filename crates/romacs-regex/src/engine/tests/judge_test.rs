//! Public searches, with the independent matcher for captures and the
//! engine's step counter for work between quit probes.
#[path = "../../../tests/common/mod.rs"]
mod common;

use super::plain::{Boundary, Changed, Plain, Set, Tree};
use crate::engine::{bound_tests::Random, gap};
use crate::{Answer, CompiledPattern, DefaultSyntaxLookup, Found, MatchRegisters, Search, Stop, Window, regex_compile};
use common::{BRANCHES, Case, REFBIB, SPARSE};
use std::cell::Cell;

fn window(text: &str) -> Window<'_> {
    Window { text: text.as_bytes(), stop: text.len(), more: false, point: 0, syntax: &DefaultSyntaxLookup, quit: &gap::look }
}

struct Run {
    answer: Answer,
    registers: Option<MatchRegisters>,
    work: u64,
    gap: usize,
}

/// A search told to quit after so many LOOKS, so that one whose work runs away
/// fails and does not hang.
fn run(pattern: &CompiledPattern, text: &str, (start, last): (usize, usize), looks: usize) -> Run {
    let mut search = Search::default();
    let mut answer = Ok(None);
    let gap = gap::longest(looks, || answer = search.find(pattern, window(text), start, last));
    let registers = matches!(answer, Ok(Some(_))).then(|| search.registers());
    Run { answer, registers, work: search.work(), gap }
}

fn check(case: Case, budget: u64) -> Run {
    let (source, text) = case.input();
    let pattern = regex_compile(&source, case == Case::Longest, false).expect("compiles");
    let looks = usize::try_from(budget / 1024).unwrap_or(usize::MAX).clamp(1 << 12, 1 << 17);
    let result = run(&pattern, &text, case.bounds(text.len()), looks);
    let Run { answer, work, gap, .. } = result;
    println!("{case:?}: {answer:?}, {work} work, {gap} longest gap");
    assert!(work <= budget && gap <= 32_768, "{case:?}: {answer:?}, work {work}/{budget}, gap {gap}/32768");
    result
}

// Counts past the ceiling may end in an error, which must name them.
fn counted(case: Case, end: usize, captures: usize) {
    // In proportion to the pattern as it is written and the text, with the
    // same start for a short one as every search has.
    let (source, text) = case.input();
    let result = check(case, 64 * (source.len() * (text.len() + 1024)) as u64);
    if let Err(Stop::GaveUp(reason)) = result.answer {
        assert!(names_counts(reason), "{case:?}: {reason}");
        return;
    }
    assert_eq!(result.answer, Ok(Some(Found { start: 0, end })));
    let regs = result.registers.expect("registers");
    let value = if case == Case::Rollback { -1 } else { 0 };
    assert_eq!(&regs.start[1..], vec![value; captures]);
    assert_eq!(&regs.end[1..], vec![value; captures]);
}

fn names_counts(reason: &str) -> bool {
    let reason = reason.to_ascii_lowercase();
    !reason.contains("back reference") && ["count", "repetition", "interval"].iter().any(|word| reason.contains(word))
}

#[test]
fn four_thousand_squared() { counted(Case::Square(4000), 1, 0); }

#[test]
fn sixty_thousand_squared() { counted(Case::Square(60_000), 1, 0); }

#[test]
fn nested_empty_captures() { counted(Case::Empty, 0, 1); }

#[test]
fn rolling_back_nine_captures() { counted(Case::Rollback, 1, 9); }

#[test]
fn repeating_nine_captures() { counted(Case::Captures, 0, 9); }

#[test]
fn nested_stars_do_not_multiply_states() {
    assert_eq!(check(Case::Stars, 1024 * 2048).answer, Ok(None));
}

#[test]
fn paths_need_no_copies_of_unused_slots() {
    // At each of 2,000 characters 1,501 paths, one for each place in the literal.
    assert_eq!(check(Case::Slots, 16 * 2000 * 1501).answer, Ok(None));
}

/// It took the most memory of all cases, then ran out of stack.
#[test]
fn a_loop_that_can_pass_nothing_needs_no_stack() {
    assert_eq!(check(Case::Anchored, 128 << 20).answer, Ok(None));
}

#[test]
fn an_ambiguous_burst_leaves_a_cheap_tail() {
    match check(Case::Burst(true), 1 << 23).answer {
        Err(Stop::GaveUp(reason)) => assert!(names_counts(reason), "{reason}"),
        answer => assert_eq!(answer, Ok(None)),
    }
    // Without a count there is no excuse.
    assert_eq!(check(Case::Burst(false), 1 << 23).answer, Ok(None));
}

/// 8,250 paths with 502 slots each: no count excuses giving up.
#[test]
fn paths_with_many_groups_are_answered() {
    assert_eq!(check(Case::Groups, 256 * 64 * 8250).answer, Ok(None));
}

#[test]
fn backward_search_filters_after_a_dense_run() {
    // A dense suffix can force a restart. The other MiB has no starts.
    let suffix = "a".repeat(4096);
    let pattern = regex_compile(SPARSE, false, false).expect("compiles");
    let dense = run(&pattern, &suffix, (suffix.len(), 0), 1 << 12);
    assert_eq!(dense.answer, Ok(None));
    let result = check(Case::Sparse, dense.work + (1 << 18));
    assert_eq!(result.answer, Ok(None));
}

#[test]
fn posix_replaces_an_early_best_and_its_groups() {
    let result = check(Case::Longest, 128 * 8192);
    assert_eq!(result.answer, Ok(Some(Found { start: 0, end: 8192 })));
    let regs = result.registers.expect("longest match");
    assert_eq!(&regs.start[..], &[0, -1, -1, 0]);
    assert_eq!(&regs.end[..], &[8192, -1, -1, 8192]);
}

fn repeat(id: usize, min: u32, body: Tree) -> Tree {
    Tree::Loop { id, body: Box::new(body), min, max: None, lazy: false }
}

fn reference(case: Case) -> (Tree, String, usize) {
    use Tree::{At, Char, Either, Group, Seq};
    match case {
        Case::Branches(hit) => {
            let arms = Either(vec![Char('a'), Char('b'), Seq(vec![Char('a'), Char('b')])]);
            let tree = Seq(vec![repeat(0, 0, Group(1, Box::new(arms))), Char('c')]);
            (tree, "ab".repeat(4) + if hit { "c" } else { "" }, 1)
        }
        Case::Refbib(hit) => {
            let any = Either(vec![Tree::Set(Set::NotNewline), Char('\n')]);
            let lines = repeat(0, 1, Group(2, Box::new(any)));
            let word = Group(3, Box::new(Tree::Set(Set::NoneOf(" \t\n"))));
            let tree = Seq(vec![At(Boundary::Text), Group(1, Box::new(lines)),
                repeat(1, 1, Tree::Set(Set::AnyOf(" \t\n"))), repeat(2, 1, word), At(Boundary::TextEnd)]);
            (tree, "a\nbb".repeat(2) + if hit { "\txy" } else { "\txy " }, 3)
        }
        _ => unreachable!("large stack cases only"),
    }
}

fn full_stack(case: Case) {
    let (tree, small, groups) = reference(case);
    let (source, text) = case.input();
    assert_eq!(tree.source(), source);
    let chars: Vec<_> = small.chars().collect();
    let plain = Plain { tree: &tree, groups, loops: groups, fold: false, posix: false,
        table: &Changed::default(), text: &chars, stop: chars.len(), point: 0 };
    let expected = plain.find(0..=chars.len()).expect("small reference search");
    let result = check(case, 128 * text.len() as u64);
    // Only the repeated prefix grew. Every positive endpoint in these
    // two matches is relative to the unchanged tail, including group 0.
    let shifted = expected.map(|(start, mut regs)| {
        let delta = i64::try_from(text.len() - small.len()).expect("1 MiB");
        for at in regs.start.iter_mut().chain(&mut regs.end) {
            if *at > 0 { *at += delta; }
        }
        assert_eq!(start, 0);
        regs
    });
    assert_eq!(result.answer, Ok(shifted.as_ref().map(|_| Found { start: 0, end: text.len() })));
    assert_eq!(result.registers, shifted);
}

#[test]
fn branches_hit() { full_stack(Case::Branches(true)); }

#[test]
fn branches_miss() { full_stack(Case::Branches(false)); }

#[test]
fn refbib_hit() { full_stack(Case::Refbib(true)); }

#[test]
fn refbib_miss() { full_stack(Case::Refbib(false)); }

/// A quit is obeyed at the look that asks for it, early, late or between.
#[test]
fn a_quit_ends_a_long_search_at_once() {
    for case in [Case::Branches(false), Case::Refbib(true), Case::Burst(false)] {
        let (source, text) = case.input();
        let pattern = regex_compile(&source, false, false).expect("compiles");
        let looks = |most: usize| {
            let seen = Cell::new(0);
            let quit = || { seen.set(seen.get() + 1); seen.get() >= most };
            let answer = Search::default().find(&pattern, Window { quit: &quit, ..window(&text) }, 0, text.len());
            (answer, seen.get())
        };
        let (_, all) = looks(usize::MAX);
        assert!(all > 2, "{case:?}: {all} looks");
        // Work left over from one search moves the looks of the next a little.
        for at in [1, all / 2, all - all / 8 - 1] { assert_eq!(looks(at), (Err(Stop::Quit), at), "{case:?}, of {all} looks"); }
    }
}

/// The only match is moved through the text a byte at a time, so that no
/// start is lost where one look back ends and the next begins. The starts
/// after it, all those of FILLER or a few at the end, take long to fail.
fn every_start_backward(filler: &str) {
    const LEN: usize = 4600;
    let pattern = regex_compile(r"\(?:a\|aa\)*[;,]\|\(X.\)", false, false).expect("compiles");
    for at in 0..=LEN {
        let text = filler.repeat(at) + "X1" + &filler.repeat(LEN - at) + &"a".repeat(48);
        let mut search = Search::default();
        assert_eq!(search.find(&pattern, window(&text), text.len(), 0), Ok(Some(Found { start: at, end: at + 2 })), "at {at}");
        assert_eq!(search.groups().nth(1), Some(Some((at, at + 2))), "at {at}");
    }
}

#[test]
fn no_start_is_lost_backward_among_starts_that_fail_at_once() { every_start_backward("x"); }

#[test]
fn no_start_is_lost_backward_among_starts_that_take_long() { every_start_backward("a"); }

/// No doubling may take more than 2.5 times the work, as in `bound_test`, nor
/// all four more than 24 times.
fn growth(source: &str, unit: &str, first: usize) {
    let pattern = regex_compile(source, false, false).expect("compiles");
    for backward in [false, true] {
        let mut costs = [0; 5];
        for (i, cost) in costs.iter_mut().enumerate() {
            let text = unit.repeat(first << i);
            let bounds = if backward { (text.len(), 0) } else { (0, text.len()) };
            let result = run(&pattern, &text, bounds, 1 << 14);
            assert!(result.answer.is_ok() && result.gap <= 32_768,
                "{source:?} on {unit:?} x {} backward={backward}: {:?}, gap {}", first << i, result.answer, result.gap);
            *cost = result.work;
        }
        // Below 32 units a byte a search is an ordinary one.
        let floor = 32 * (first * unit.len()) as u64;
        let doubles = costs.windows(2).enumerate().all(|(i, pair)| pair[1] <= floor << (i + 1) || 2 * pair[1] <= 5 * pair[0]);
        assert!(doubles && costs[4] <= 24 * costs[0].max(floor), "{source:?} on {unit:?} backward={backward}: {costs:?}");
    }
}

#[test]
fn documented_searches_grow_linearly() {
    for (source, unit) in [
        (r".*foo.*bar", "afoo!"), (r"\(?:\w+\s-+\)+zzz", "aa "),
        (BRANCHES, "ab"), (REFBIB, "ab\nx "), (SPARSE, "a"),
        (r"\(\(a*\)*\|b\)*c", "ab"), (r"a*a*a*b", "a"),
    ] {
        growth(source, unit, 4096 / unit.len());
    }
}

#[test]
fn seeded_searches_grow_linearly_and_poll_through_completion() {
    let mut random = Random(0x2026_1225);
    for _ in 0..32 {
        // A missing class, not a required literal the prefilter can reject.
        let source = random.pattern(2) + "[;,]";
        for unit in ["a", "ab a\n"] {
            growth(&source, unit, 512 / unit.len());
        }
    }
}
