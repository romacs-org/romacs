use super::{COPIED_RUNS, DiffMasked, Masked, Runs};
use crate::live::Seen;
use crate::props::tests::{V, assert_canonical_and_summaries};
use crate::{Key, PropSet, Typed};
use std::cell::Cell;
use std::ops::Range;
use std::rc::Rc;

type Sets = Runs<PropSet<V>>;

fn set(pairs: &[(u32, u32)]) -> PropSet<V> {
    let pairs: Vec<_> = pairs.iter().map(|&(k, v)| (Key(k), V::N(v), Typed::None)).collect();
    PropSet::from_pairs(&pairs)
}

fn striped(runs: usize, len: usize) -> Sets {
    let sets = [set(&[(1, 0)]), set(&[(1, 1)])];
    Runs::from_runs((0..runs).map(|i| (len, sets[i % 2].clone())))
}

/// The nodes of RUNS that SEEN has not met.
fn new_nodes(seen: &mut Seen, runs: &Sets) -> usize {
    let mut n = 0;
    runs.walk_new(seen, &mut |_| n += 1);
    n
}

/// Where each node of RUNS lives, parents first.
fn addresses(runs: &Sets) -> Vec<usize> {
    let mut found = Vec::new();
    let mut left: Vec<_> = runs.root_branch().into_iter().collect();
    while let Some(node) = left.pop() {
        found.push(node.address());
        left.extend(node.children());
    }
    found
}

/// K whole runs of four bytes, less a byte at each end.
fn inside(k: usize) -> Range<usize> {
    20_001..20_000 + 4 * k - 1
}

#[test]
fn a_kept_slice_of_few_runs_leaves_edits_in_place() {
    // Whole runs first: no cut copies a node there, so sharing would keep both.
    for (runs, range) in [(2, 0..8), (10_000, inside(2)), (10_000, inside(5)), (10_000, inside(COPIED_RUNS))] {
        let mut source = striped(runs, 4);
        let kept = source.slice(range.clone());
        let edited = range.start / 4..range.end.div_ceil(4);
        assert_eq!(kept.count(), edited.len());
        let before = addresses(&source);
        for i in edited {
            source.map(4 * i..4 * i + 4, |_, _| set(&[(1, 2), (2, i.try_into().expect("small"))]));
        }
        let moved = before.iter().zip(addresses(&source)).filter(|&(a, b)| *a != b).count();
        assert_eq!(moved, 0, "nodes copied by edits in {range:?} of {runs} runs");
    }
}

#[test]
fn a_long_slice_of_few_runs_compares_no_property_sets() {
    // Two plists equal in opposite orders: a rebuilt node would search one for
    // each property of the other.
    let pairs: Vec<_> = (1..=64).map(|k| (k, k)).collect();
    let reversed: Vec<_> = pairs.iter().rev().copied().collect();
    let source = Runs::from_runs([(4_096, set(&pairs)), (4_096, set(&reversed))]);
    assert_eq!(source.count(), 2);
    assert_eq!(addresses(&source.slice(0..8_192)), addresses(&source));
}

#[test]
fn a_slice_of_many_runs_shares_their_subtrees() {
    let source = striped(10_000, 4);
    for k in [COPIED_RUNS + 1, 100, 500, 1_000] {
        let mut seen = Seen::default();
        new_nodes(&mut seen, &source);
        let slice = source.slice(inside(k));
        let (new, log) = (new_nodes(&mut seen, &slice), k.ilog2() as usize);
        assert_eq!(slice.count(), k);
        assert!(new < k && new <= 6 * log, "{new} new nodes for {k} runs");
        assert!(slice.depth() <= 6 * log, "depth {} for {k} runs", slice.depth());
    }
}

/// A value that counts the comparisons summaries make with a large one (2 up).
#[derive(Clone, Default, PartialEq)]
struct Watched(u32, Rc<Cell<usize>>);

impl Masked for Watched {
    fn mask(&self) -> u64 {
        1
    }
}

impl DiffMasked for Watched {
    fn diff_mask(&self, other: &Self) -> u64 {
        self.1.set(self.1.get() + usize::from(self.0.max(other.0) >= 2));
        u64::from(self.0 != other.0)
    }
}

#[test]
fn a_slice_never_compares_the_runs_it_leaves_out() {
    let small: Vec<u32> = (0..45).map(|i| i % 2).collect();
    for (values, range) in [([&small[..], &[2, 3]].concat(), 0..45), ([&[2, 3], &small[..]].concat(), 2..47)] {
        // Each build draws another shape, so the large pair meets the cut in many ways.
        for _ in 0..100 {
            let compared = Rc::new(Cell::new(0));
            let source = Runs::from_runs(values.iter().map(|&v| (1, Watched(v, Rc::clone(&compared)))));
            compared.set(0);
            let slice = source.slice(range.clone());
            assert_eq!((slice.count(), compared.get()), (45, 0), "slicing {range:?}");
        }
    }
}

/// Runs beside the palette index of each byte they cover.
struct Modelled {
    runs: Sets,
    bytes: Vec<usize>,
}

impl Modelled {
    fn slice(&self, range: Range<usize>) -> Self {
        let runs = self.runs.slice(range.clone());
        assert_canonical_and_summaries(&runs);
        Self { runs, bytes: self.bytes[range].to_vec() }
    }

    fn splice(&mut self, range: Range<usize>, pieces: &[(usize, usize)], palette: &[PropSet<V>]) {
        self.runs.splice(range.clone(), Runs::from_runs(pieces.iter().map(|&(len, i)| (len, palette[i].clone()))));
        self.bytes.splice(range, pieces.iter().flat_map(|&(len, i)| std::iter::repeat_n(i, len)));
    }

    #[track_caller]
    fn check(&self, palette: &[PropSet<V>]) {
        let expected: Vec<_> = self.bytes.chunk_by(|a, b| a == b).map(|run| (run.len(), &palette[run[0]])).collect();
        let found: Vec<_> = self.runs.runs().collect();
        assert_eq!(found.len(), expected.len());
        assert!(found.iter().zip(&expected).all(|(a, b)| a.0 == b.0 && a.1.same_order(b.1)));
    }
}

#[test]
fn slices_and_their_source_never_see_each_others_edits() {
    // The second and third are equal in another order, so they stay apart.
    let palette = [PropSet::default(), set(&[(1, 1), (2, 2)]), set(&[(2, 2), (1, 1)]), set(&[(1, 3)])];
    let mut seed = 0x9E37_79B9_7F4A_7C15_u64;
    let mut pick = |n: usize| {
        seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        usize::try_from(seed >> 33).expect("31 bits") % n
    };
    let mut source = Modelled { runs: Sets::default(), bytes: Vec::new() };
    let first: Vec<_> = (0..600).map(|_| (1 + pick(4), pick(palette.len()))).collect();
    source.splice(0..0, &first, &palette);
    let mut kept: Vec<Modelled> = Vec::new();
    for _ in 0..400 {
        let len = source.bytes.len();
        let start = pick(len);
        // Half the slices are short, to fall on both sides of the limit.
        let most = if pick(2) == 0 { 60.min(len - start) } else { len - start };
        kept.push(source.slice(start..start + pick(most + 1)));
        if kept.len() > 12 {
            kept.swap_remove(pick(12));
        }
        let slot = pick(kept.len());
        for edited in [&mut source, &mut kept[slot]] {
            let at = pick(edited.bytes.len() + 1);
            let end = at + pick((edited.bytes.len() - at).min(8) + 1);
            let pieces: Vec<_> = (0..pick(5)).map(|_| (1 + pick(4), pick(palette.len()))).collect();
            edited.splice(at..end, &pieces, &palette);
            assert_canonical_and_summaries(&edited.runs);
        }
        source.check(&palette);
        for slice in &kept {
            slice.check(&palette);
        }
    }
    drop(source);
    for slice in &kept {
        slice.check(&palette);
    }
}
