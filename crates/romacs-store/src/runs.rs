//! A run-length map from byte ranges to values, on the persistent tree.
//!
//! Adjacent runs always hold different values (`==`), so a run boundary is a
//! change: `next_change` is GNU's `next-property-change` over these runs.

mod samples;
#[cfg(test)]
mod slice_tests;
pub use samples::Samples;

#[cfg(test)]
use crate::live::Seen;
use crate::tree::{Branch, Item, MonoidSummary, SubtreeDecision, Summarized, Summary, Tree};
use std::ops::Range;

/// The most runs a slice copies instead of sharing. A copy costs a node per
/// run, sharing two paths now and more for later edits: about even here.
const COPIED_RUNS: usize = 32;

/// The longest slice copied. A whole buffer's string shares the root, where a
/// copy would compare the property sets of neighbours again.
const COPIED_BYTES: usize = 4096;

/// A value and the byte run it covers.
pub(crate) type RunView<'a, V> = (&'a V, Range<usize>);

/// Direction for range and single-key property searches on [`Runs`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Dir {
    Forward,
    Backward,
}

/// 64-bit presence mask and fast representation-identity checks for [`Runs`].
pub trait Masked {
    fn mask(&self) -> u64 {
        0
    }

    /// True only when two values share the exact same underlying representation
    /// (O(1) pointer check), allowing `map_changed` to skip writes.
    fn same_repr(&self, other: &Self) -> bool
    where
        Self: PartialEq,
    {
        self == other
    }

    /// True when two equal values have identical enumeration order (e.g. plist
    /// key order); runs merge only then, so no seam reorders a plist.
    fn same_order(&self, other: &Self) -> bool
    where
        Self: PartialEq,
    {
        self == other
    }
}

/// Monoidal seam-difference mask between two values of [`Runs`].
///
/// Any key bit where `self` and `other` differ must be set in `diff_mask`, so
/// `diff_mask == 0` implies `self == other`.
pub trait DiffMasked: Masked + Clone {
    fn diff_mask(&self, other: &Self) -> u64;

    /// Same as `diff_mask`, skipping any bits already set in `already`.
    #[inline]
    fn diff_mask_excluding(&self, other: &Self, already: u64) -> u64 {
        self.diff_mask(other) & !already
    }
}

impl Masked for char {}

impl DiffMasked for char {
    fn diff_mask(&self, other: &Self) -> u64 {
        u64::from(self != other)
    }
}

#[derive(Clone, Debug, Default)]
pub(crate) struct RunSummary {
    pub(crate) len: usize,
    pub(crate) mask: u64,
    pub(crate) changed_mask: u64,
}

impl Summary for RunSummary {
    #[inline]
    fn len(&self) -> usize {
        self.len
    }
}

impl MonoidSummary for RunSummary {
    #[inline]
    fn add_len(&mut self, delta: isize) {
        self.len = self.len.wrapping_add_signed(delta);
    }
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Run<V> {
    pub(crate) len: usize,
    pub(crate) value: V,
}

impl<V> Summarized for Run<V> {
    type Summary = RunSummary;
    #[inline]
    fn item_len(&self) -> usize {
        self.len
    }
}

impl<V: DiffMasked + PartialEq + Default> Item for Run<V> {
    #[inline]
    fn summary(&self) -> RunSummary {
        RunSummary {
            len: self.len,
            mask: self.value.mask(),
            changed_mask: 0,
        }
    }

    #[inline]
    fn fix_summary(
        &self,
        dst: &mut RunSummary,
        left: Option<Branch<'_, Self>>,
        right: Option<Branch<'_, Self>>,
    ) {
        let mut len = self.len;
        let mut mask = self.value.mask();
        let mut changed = left.as_ref().map_or(0, |l| l.summary().changed_mask)
            | right.as_ref().map_or(0, |r| r.summary().changed_mask);
        // Any run witnesses a constant key. The child root already
        // owns one, and variation within the child is in its mask.
        if let Some(l) = left {
            len += l.summary().len;
            mask |= l.summary().mask;
            changed |= l.item().value.diff_mask_excluding(&self.value, changed);
        }
        if let Some(r) = right {
            len += r.summary().len;
            mask |= r.summary().mask;
            changed |= self.value.diff_mask_excluding(&r.item().value, changed);
        }
        *dst = RunSummary { len, mask, changed_mask: changed };
    }

    fn split(&self, at: usize) -> (Self, Self) {
        (
            Run {
                len: at,
                value: self.value.clone(),
            },
            Run {
                len: self.len - at,
                value: self.value.clone(),
            },
        )
    }
}

/// Values over a length of text, in runs no neighbour of which holds the
/// same value in the same order.
#[derive(Clone)]
pub struct Runs<V> {
    tree: Tree<Run<V>>,
}

impl<V> Default for Runs<V> {
    fn default() -> Self {
        Self { tree: Tree::default() }
    }
}

impl<V: PartialEq + DiffMasked + Default> Runs<V> {
    /// LEN bytes of VALUE (none when LEN is 0).
    pub fn new(len: usize, value: V) -> Self {
        let mut tree = Tree::default();
        if len > 0 {
            tree.push(Run { len, value });
        }
        Self { tree }
    }

    /// Runs from (length, value) pairs, merging neighbours equal in the same
    /// order in O(k).
    pub fn from_runs(runs: impl IntoIterator<Item = (usize, V)>) -> Self {
        let iter = runs.into_iter();
        let mut merged: Vec<Run<V>> = Vec::with_capacity(iter.size_hint().0);
        for (len, value) in iter {
            if len == 0 {
                continue;
            }
            if let Some(last) = merged.last_mut()
                && last.value.same_order(&value)
            {
                last.len += len;
            } else {
                merged.push(Run { len, value });
            }
        }
        Self { tree: Tree::from_items(merged) }
    }

    /// Build `Runs` directly from non-empty, already-coalesced `(length, value)`
    /// runs in O(k). Exact-size iterators need no intermediate `Vec`.
    pub fn from_coalesced(runs: impl IntoIterator<Item = (usize, V)>) -> Self {
        Self {
            tree: Tree::from_items(runs.into_iter().map(|(len, value)| {
                debug_assert!(len > 0);
                Run { len, value }
            })),
        }
    }

    /// Union of every run's mask in O(1).
    #[must_use]
    #[inline]
    pub fn summary_mask(&self) -> u64 {
        self.tree.summary_ref().map_or(0, |s| s.mask)
    }

    /// Union of every internal seam's difference mask in O(1).
    #[must_use]
    #[inline]
    pub fn summary_changed_mask(&self) -> u64 {
        self.tree.summary_ref().map_or(0, |s| s.changed_mask)
    }

    /// The root summary and its item, which represents every constant key.
    #[inline]
    pub(crate) fn root_sample(&self) -> Option<(&RunSummary, &V)> {
        self.tree.branch().map(|n| (n.summary(), &n.item().value))
    }

    #[cfg(test)]
    pub(crate) fn root_branch(&self) -> Option<Branch<'_, Run<V>>> {
        self.tree.branch()
    }

    #[cfg(test)]
    pub(crate) fn depth(&self) -> usize {
        self.tree.depth()
    }

    /// The length covered.
    #[must_use]
    #[inline]
    pub fn len(&self) -> usize {
        self.tree.len()
    }

    /// Calls F on the values of the runs SEEN has not met.
    #[cfg(test)]
    pub(crate) fn walk_new(&self, seen: &mut Seen, f: &mut impl FnMut(&V)) {
        self.tree.walk_new(seen, &mut |run| f(&run.value));
    }

    /// Whether nothing is covered.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.tree.len() == 0
    }

    /// How many runs there are.
    #[must_use]
    pub fn count(&self) -> usize {
        self.tree.count()
    }

    /// The value at byte AT, its run, and the next run if any — in one descent.
    #[must_use]
    #[inline]
    pub(crate) fn at_with_next(&self, at: usize) -> Option<(RunView<'_, V>, Option<RunView<'_, V>>)> {
        let ((r0, s0), next) = self.tree.seek_pair(at)?;
        if at >= s0 + r0.len {
            return None;
        }
        let next = next.map(|(r1, s1)| (&r1.value, s1..s1 + r1.len));
        Some(((&r0.value, s0..s0 + r0.len), next))
    }

    /// The value at byte AT, its run, and the previous run if any — in one descent.
    #[must_use]
    #[inline]
    pub(crate) fn at_with_prev(&self, at: usize) -> Option<(RunView<'_, V>, Option<RunView<'_, V>>)> {
        let ((r0, s0), prev) = self.tree.seek_prev_pair(at)?;
        if at >= s0 + r0.len {
            return None;
        }
        let prev = prev.map(|(r1, s1)| (&r1.value, s1..s1 + r1.len));
        Some(((&r0.value, s0..s0 + r0.len), prev))
    }

    /// The value at byte AT and its run, or None past the end.
    #[must_use]
    pub fn at(&self, at: usize) -> Option<(&V, Range<usize>)> {
        let (run, start) = self.tree.seek(at)?;
        (at < start + run.len).then(|| (&run.value, start..start + run.len))
    }

    /// Insert LEN bytes of VALUE at AT. They join the run before AT when it
    /// holds VALUE in the same order, else the run after.
    pub(crate) fn insert(&mut self, at: usize, len: usize, value: V) {
        if len == 0 {
            return;
        }
        if at > 0 && self.at(at - 1).is_some_and(|(v, _)| v.same_order(&value)) {
            self.adjust_len(at - 1, len.cast_signed());
        } else if self.at(at).is_some_and(|(v, _)| v.same_order(&value)) {
            self.adjust_len(at, len.cast_signed());
        } else {
            self.splice(at..at, Runs::new(len, value));
        }
    }

    fn adjust_len(&mut self, at: usize, delta: isize) {
        self.tree.update_len(at, delta, |r| r.len = r.len.wrapping_add_signed(delta));
    }

    /// RANGE's runs in nodes of their own (sharing `V` only), unless there are
    /// more than `COPIED_RUNS`.
    fn copied(&self, range: Range<usize>) -> Option<Self> {
        let mut runs = self.iter(range);
        let few: Vec<_> = runs.by_ref().take(COPIED_RUNS).collect();
        runs.next().is_none().then(|| Self::from_coalesced(few.into_iter().map(|(r, v)| (r.len(), v.clone()))))
    }

    /// Slice RANGE into a new `Runs`. A short slice of few runs is copied, so a
    /// small substring never puts the buffer's next edits on COW paths. Any
    /// other shares its subtrees in O(log n).
    #[must_use]
    pub fn slice(&self, range: Range<usize>) -> Self {
        if range.is_empty() { return Self::default(); }
        if self.summary_mask() == 0 { return Self::new(range.len(), V::default()); }
        if let Some((val, run)) = self.at(range.start) && run.end >= range.end {
            return Self::new(range.len(), val.clone());
        }
        if range.len() <= COPIED_BYTES && let Some(copy) = self.copied(range.clone()) {
            return copy;
        }
        let mut copy = self.tree.clone();
        let mut mid = copy.split_off(range.start);
        let _ = mid.split_off(range.len());
        Self { tree: mid }
    }

    /// Insert RUNS at AT.
    pub(crate) fn insert_runs(&mut self, at: usize, runs: Runs<V>) {
        self.splice(at..at, runs);
    }

    /// Remove RANGE and give back its runs.
    #[must_use]
    pub(crate) fn remove(&mut self, range: Range<usize>) -> Runs<V> {
        let mut mid = self.tree.split_off(range.start);
        let rest = mid.split_off(range.end - range.start);
        self.join(Runs { tree: rest });
        Runs { tree: mid }
    }

    /// Replace RANGE with RUNS (any length).
    pub fn splice(&mut self, range: Range<usize>, runs: Runs<V>) {
        let mut mid = self.tree.split_off(range.start);
        let rest = mid.split_off(range.end - range.start);
        self.join(runs);
        self.join(Runs { tree: rest });
    }

    /// Map the values over RANGE through F, skipping entire subtrees where
    /// `can_skip` proves every run in the subtree is unchanged, and merging
    /// runs that become equal in the same order. Returns `(changed, visits)`.
    pub(crate) fn map_changed_pruned_counted(
        &mut self,
        range: Range<usize>,
        can_skip: impl Fn(&RunSummary, &V) -> bool,
        mut f: impl FnMut(Range<usize>, &V) -> V,
    ) -> (bool, usize) {
        let range = range.start..range.end.min(self.len());
        if range.is_empty() {
            return (false, 0);
        }
        if let Some((summary, sample)) = self.root_sample()
            && can_skip(summary, sample)
        {
            return (false, 1);
        }
        if let Some((cur, run)) = self.at(range.start)
            && run.end >= range.end
        {
            let now = f(range.clone(), cur);
            if now.same_repr(cur) || now.same_order(cur) {
                return (false, 1);
            }
            let changed = now != *cur;
            let diff_bits = if changed && range.start > run.start && range.end < run.end {
                cur.diff_mask(&now)
            } else {
                0
            };
            return (self.edit_single_run(range, run, now, changed, diff_bits), 1);
        }
        let mut changed = false;
        let (_, visits) = self.tree.map_range_pruned(
            &range,
            |s, r| can_skip(s, &r.value),
            |clipped, run| {
                let now = f(clipped.clone(), &run.value);
                if now.same_repr(&run.value) {
                    return None;
                }
                if now != run.value {
                    changed = true;
                }
                if now.same_order(&run.value) {
                    return None;
                }
                Some(Run { len: clipped.len(), value: now })
            },
            |a, b| a.value.same_order(&b.value),
            |dst, extra| dst.len += extra,
        );
        (changed, visits)
    }

    /// Map the values over RANGE through F, skipping entire subtrees where
    /// `can_skip` proves every run is unchanged. Returns whether any run changed.
    pub(crate) fn map_changed_pruned(
        &mut self,
        range: Range<usize>,
        can_skip: impl Fn(&RunSummary, &V) -> bool,
        f: impl FnMut(Range<usize>, &V) -> V,
    ) -> bool {
        self.map_changed_pruned_counted(range, can_skip, f).0
    }

    /// Map the values over RANGE through F, given each run's range clipped
    /// to RANGE, merging runs that become equal in the same order. Returns
    /// whether any run changed.
    pub(crate) fn map_changed(&mut self, range: Range<usize>, f: impl FnMut(Range<usize>, &V) -> V) -> bool {
        self.map_changed_pruned(range, |_, _| false, f)
    }

    /// Edit one run, copying the path if shared. Merge a
    /// neighbour only when equal in the same order (S3B-04 / S3B-06).
    fn edit_single_run(
        &mut self,
        range: Range<usize>,
        run: Range<usize>,
        now: V,
        changed: bool,
        diff_bits: u64,
    ) -> bool {
        let (len, delta) = (range.len(), range.len().cast_signed());
        let (at_start, at_end) = (range.start == run.start, range.end == run.end);
        let left_eq = at_start && run.start > 0 && self.at(run.start - 1).is_some_and(|(v, _)| v.same_order(&now));
        let right_eq = at_end && self.at(run.end).is_some_and(|(v, _)| v.same_order(&now));

        if !left_eq && !right_eq {
            if at_start && at_end {
                self.tree.update_at(range.start, |r| r.value = now);
                return changed;
            }
            if changed && !at_start && !at_end {
                let add_mask = now.mask();
                self.tree.insert_interior(range.start, Run { len, value: now }, |r| r.len -= len, |s| {
                    s.mask |= add_mask;
                    s.changed_mask |= diff_bits;
                });
                return true;
            }
            if changed {
                self.adjust_len(run.start, -delta);
                let mut rest = self.tree.split_off(range.start);
                rest.push_front(Run { len, value: now });
                self.tree.append(rest);
                return true;
            }
        } else if at_start && !at_end && left_eq {
            self.adjust_len(run.start - 1, delta);
            self.adjust_len(range.end, -delta);
            return changed;
        } else if !at_start && at_end && right_eq {
            self.adjust_len(run.start, -delta);
            self.adjust_len(range.start, delta);
            return changed;
        }
        self.splice(range, Runs::new(len, now));
        changed
    }

    /// Directional monoid byte search over RANGE, returning `(edge_byte, node_visits)`.
    pub(crate) fn find_byte_counted(
        &self,
        dir: Dir,
        range: Range<usize>,
        classify: impl Fn((&RunSummary, &V)) -> SubtreeDecision,
        item_ok: impl Fn(&V) -> bool,
    ) -> (Option<usize>, usize) {
        let (hit, visits) = self.tree.find_in(dir == Dir::Forward, range.start, range.end, |s, r| classify((s, &r.value)), |r| item_ok(&r.value));
        (hit.map(|(b, _)| b), visits)
    }

    /// The first run overlapping RANGE whose mask intersects MASK and satisfies PRED,
    /// clipped to RANGE. Skips entire subtrees whose summary mask misses MASK.
    pub fn find_first_in(
        &self,
        range: Range<usize>,
        mask: u64,
        pred: impl Fn(&V) -> bool,
    ) -> Option<(Range<usize>, &V)> {
        let (hit, _) = self.tree.find_in(
            true,
            range.start,
            range.end,
            |s, _| if (s.mask & mask) != 0 { SubtreeDecision::Descend } else { SubtreeDecision::Skip },
            |r| (r.value.mask() & mask) != 0 && pred(&r.value),
        );
        let (run, start) = hit?.1?;
        Some((start.max(range.start)..(start + run.len).min(range.end), &run.value))
    }

    /// The last run overlapping RANGE whose mask intersects MASK and satisfies
    /// PRED, clipped to RANGE: `find_first_in` searched from RANGE's end.
    pub fn find_last_in(
        &self,
        range: Range<usize>,
        mask: u64,
        pred: impl Fn(&V) -> bool,
    ) -> Option<(Range<usize>, &V)> {
        let (hit, _) = self.tree.find_in(
            false,
            range.start,
            range.end,
            |s, _| if (s.mask & mask) != 0 { SubtreeDecision::Descend } else { SubtreeDecision::Skip },
            |r| (r.value.mask() & mask) != 0 && pred(&r.value),
        );
        let (run, start) = hit?.1?;
        Some((start.max(range.start)..(start + run.len).min(range.end), &run.value))
    }

    /// Map the values over RANGE through F, given each run's range clipped
    /// to RANGE, merging runs that become equal in the same order.
    pub(crate) fn map(&mut self, range: Range<usize>, f: impl FnMut(Range<usize>, &V) -> V) {
        let _ = self.map_changed(range, f);
    }

    /// Append OTHER, merging the runs that meet when equal in the same order,
    /// so no seam reorders either side's plist (GNU keeps each interval's).
    pub fn join(&mut self, mut other: Runs<V>) {
        let merge_info = self
            .tree
            .last()
            .zip(other.tree.first())
            .and_then(|((a, a_start), (b, b_len))| {
                a.value.same_order(&b.value).then(|| (a_start, a.len + b_len, b_len, a.value.clone()))
            });
        if let Some((start, merged_len, first_end, a)) = merge_info {
            let _ = self.tree.split_off(start);
            let tail = other.tree.split_off(first_end);
            self.tree.push(Run {
                len: merged_len,
                value: a,
            });
            self.tree.append(tail);
            return;
        }
        self.tree.append(other.tree);
    }

    /// The runs meeting RANGE, clipped to it, each with its range.
    pub fn iter(&self, range: Range<usize>) -> impl Iterator<Item = (Range<usize>, &V)> {
        self.tree
            .iter_from(range.start)
            .take_while(move |(_, start)| *start < range.end)
            .map(move |(run, start)| {
                (
                    start.max(range.start)..(start + run.len).min(range.end),
                    &run.value,
                )
            })
    }

    /// Every run as (length, value).
    pub fn runs(&self) -> impl Iterator<Item = (usize, &V)> {
        self.tree.items().map(|run| (run.len, &run.value))
    }

    /// The first change of value after AT and before LIMIT, else LIMIT: a
    /// seam between equal runs (another plist order) is none, as GNU's
    /// `intervals_equal` walk skips it.
    #[must_use]
    pub fn next_change(&self, at: usize, limit: usize) -> usize {
        self.next_change_counted(at, limit).0
    }

    fn next_change_counted(&self, at: usize, limit: usize) -> (usize, usize) {
        let len = self.len();
        if at >= limit || at >= len {
            return (limit, 0);
        }
        let stop = limit.min(len);
        if self.summary_changed_mask() == 0 {
            return (stop, 0);
        }
        let Some(((value, run), next)) = self.at_with_next(at) else {
            return (limit, 0);
        };
        if run.end >= stop {
            return (stop, 0);
        }
        let Some((next_val, next_run)) = next else {
            return (stop, 0);
        };
        if next_val != value {
            return (next_run.start, 0);
        }
        if next_run.end >= stop {
            return (stop, 0);
        }
        let (hit, visits) = self.find_byte_counted(
            Dir::Forward,
            next_run.end..stop,
            |s| classify_value_unlike(s, value),
            |v| v != value,
        );
        (hit.unwrap_or(stop), visits)
    }

    /// The last change of value before AT and after LIMIT, else LIMIT
    /// (`next_change` backwards).
    #[must_use]
    pub fn previous_change(&self, at: usize, limit: usize) -> usize {
        self.previous_change_counted(at, limit).0
    }

    fn previous_change_counted(&self, at: usize, limit: usize) -> (usize, usize) {
        if at <= limit || at > self.len() || self.summary_changed_mask() == 0 {
            return (limit, 0);
        }
        let Some(((value, run), prev)) = self.at_with_prev(at - 1) else {
            return (limit, 0);
        };
        if run.start <= limit {
            return (limit, 0);
        }
        let Some((prev_val, prev_run)) = prev else {
            return (limit, 0);
        };
        if prev_val != value {
            return (run.start, 0);
        }
        if prev_run.start <= limit {
            return (limit, 0);
        }
        let (hit, visits) = self.find_byte_counted(
            Dir::Backward,
            limit..prev_run.start,
            |s| classify_value_unlike(s, value),
            |v| v != value,
        );
        (hit.unwrap_or(limit), visits)
    }
}

/// Classify a subtree when searching for any run whose value differs from VALUE.
/// A zero `changed_mask` proves every run in the subtree equals `sample` under
/// `PartialEq`, regardless of plist order (`same_order`).
fn classify_value_unlike<V: PartialEq>(
    (summary, sample): (&RunSummary, &V),
    value: &V,
) -> SubtreeDecision {
    if summary.changed_mask == 0 {
        if sample == value {
            SubtreeDecision::Skip
        } else {
            SubtreeDecision::AllMatch
        }
    } else {
        SubtreeDecision::Descend
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn flat(r: &Runs<char>) -> Vec<(usize, char)> {
        r.runs().map(|(l, v)| (l, *v)).collect()
    }

    #[test]
    fn insert_joins_an_equal_neighbour() {
        let mut r = Runs::from_runs([(3, 'a'), (3, 'b')]);
        r.insert(3, 2, 'a');
        assert_eq!(flat(&r), vec![(5, 'a'), (3, 'b')]);
        r.insert(5, 1, 'b');
        assert_eq!(flat(&r), vec![(5, 'a'), (4, 'b')]);
        r.insert(2, 1, 'c');
        assert_eq!(flat(&r), vec![(2, 'a'), (1, 'c'), (3, 'a'), (4, 'b')]);
    }

    #[test]
    fn remove_and_map_merge_what_becomes_equal() {
        let mut r = Runs::from_runs([(2, 'a'), (2, 'b'), (2, 'a')]);
        let gone = r.remove(2..4);
        assert_eq!(flat(&gone), vec![(2, 'b')]);
        assert_eq!(flat(&r), vec![(4, 'a')]);
        r.map(1..3, |_, _| 'z');
        assert_eq!(flat(&r), vec![(1, 'a'), (2, 'z'), (1, 'a')]);
        r.map(0..4, |_, _| 'q');
        assert_eq!(flat(&r), vec![(4, 'q')]);
    }

    #[test]
    fn changes_and_clipped_iteration() {
        let r = Runs::from_runs([(2, 'a'), (3, 'b'), (4, 'c')]);
        assert_eq!(r.next_change(0, 9), 2);
        assert_eq!(r.next_change(3, 4), 4);
        assert_eq!(r.previous_change(6, 0), 5);
        assert_eq!(r.previous_change(5, 0), 2);
        let got: Vec<_> = r.iter(1..6).map(|(range, v)| (range, *v)).collect();
        assert_eq!(got, vec![(1..2, 'a'), (2..5, 'b'), (5..6, 'c')]);
    }

    #[test]
    fn appending_alternating_runs_keeps_the_tree_shallow() {
        // Agent rows: one run per row, faces alternating. With a seed per
        // tree each fresh run had the same priority and the runs formed a
        // spine, so appends went quadratic (review S1).
        let mut r = Runs::new(0, 'a');
        let n = 100_000;
        for i in 0..n {
            let at = r.len();
            r.insert_runs(at, Runs::new(1, if i % 2 == 0 { 'a' } else { 'b' }));
        }
        assert_eq!((r.len(), r.count()), (n, n));
        assert!(r.tree.depth() < 80, "depth {}", r.tree.depth());
    }

    #[test]
    fn joined_snapshots_can_outgrow_a_buffer() {
        let mut runs = Runs::from_runs([(1, 'a'), (1, 'b')]);
        for _ in 0..(usize::BITS - 2).min(34) {
            runs.join(runs.clone());
        }
        let last = runs.len() - 1;
        assert_eq!(runs.at(last), Some((&'b', last..last + 1)));
    }

    #[test]
    fn reusing_string_runs_stays_shallow_through_insertions_and_deletions() {
        let unit = Runs::from_runs([(1, 'a'), (1, 'b')]);
        let letters = [Runs::new(1, 'a'), Runs::new(1, 'b')];
        let mut seed = 55_u64;
        let mut pick = |n: usize| {
            seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
            usize::try_from(seed >> 40).expect("24 bits") % n
        };
        let mut repeated = unit.clone();
        let mut alternating = unit.clone();
        let mut doubled = unit.clone();
        let mut middle = unit.clone();
        let mut scattered = unit.clone();
        for i in 1_usize..4096 {
            repeated.insert_runs(repeated.len(), unit.clone());
            for letter in &letters {
                alternating.insert_runs(alternating.len(), letter.clone());
            }
            if i.is_power_of_two() {
                doubled.join(doubled.clone());
            }
            middle.insert_runs(2 * (i / 2), unit.clone());
            scattered.insert_runs(2 * pick(i + 1), unit.clone());
            if (i + 1).is_power_of_two() {
                for tree in [&repeated, &alternating, &doubled, &middle, &scattered] {
                    assert_eq!(tree.count(), 2 * (i + 1));
                    check_depth(tree);
                }
            }
        }
        let snapshot = scattered.clone();
        for i in (2..=4096).rev() {
            let at = 2 * pick(i);
            assert_eq!(flat(&scattered.remove(at..at + 2)), flat(&unit));
            if (i - 1).is_power_of_two() {
                check_depth(&scattered);
            }
        }
        assert_eq!(flat(&scattered), flat(&unit));
        assert!(snapshot.runs().eq([(1, &'a'), (1, &'b')].into_iter().cycle().take(8192)));
    }

    fn check_depth(runs: &Runs<char>) {
        let depth = runs.tree.depth();
        let count = runs.count();
        assert!(depth <= 6 * count.ilog2() as usize, "depth {depth} for {count} runs");
    }

    fn oracle_next_change<V: PartialEq + DiffMasked + Default>(runs: &Runs<V>, at: usize, limit: usize) -> usize {
        let mut pos = 0usize;
        let mut flat = Vec::new();
        for (len, v) in runs.runs() {
            flat.push((pos..pos + len, v));
            pos += len;
        }
        let Some(idx) = flat.iter().position(|(r, _)| at >= r.start && at < r.end) else {
            return limit;
        };
        let value = flat[idx].1;
        let mut end = flat[idx].0.end;
        let mut j = idx + 1;
        while end < limit && j < flat.len() && flat[j].1 == value {
            end = flat[j].0.end;
            j += 1;
        }
        end.min(limit)
    }

    fn oracle_previous_change<V: PartialEq + DiffMasked + Default>(runs: &Runs<V>, at: usize, limit: usize) -> usize {
        let Some(before) = at.checked_sub(1) else {
            return limit;
        };
        let mut pos = 0usize;
        let mut flat = Vec::new();
        for (len, v) in runs.runs() {
            flat.push((pos..pos + len, v));
            pos += len;
        }
        let Some(idx) = flat.iter().position(|(r, _)| before >= r.start && before < r.end) else {
            return limit;
        };
        let value = flat[idx].1;
        let mut start = flat[idx].0.start;
        let mut j = idx;
        while start > limit && j > 0 && flat[j - 1].1 == value {
            j -= 1;
            start = flat[j].0.start;
        }
        start.max(limit)
    }

    #[test]
    fn next_and_previous_change_match_linear_oracle_across_random_edits_and_permutations() {
        use crate::props::{Key, PropSet, Typed, key_bit, tests::V};
        let h1 = Key(32);
        let h2 = (33..1024).map(Key).find(|&k| key_bit(k) == key_bit(h1)).expect("hash collision");
        let make = |pairs: &[(Key, u32)]| {
            pairs.iter().rev().fold(PropSet::default(), |s, &(k, v)| s.put(k, &V::N(v), &Typed::None))
        };
        let palette = [
            PropSet::default(),
            make(&[(Key(1), 1), (Key(2), 2)]),
            make(&[(Key(2), 2), (Key(1), 1)]),
            make(&[(Key(1), 1), (Key(2), 3)]),
            make(&[(h1, 1)]),
            make(&[(h2, 1)]),
            make(&[(h1, 1), (h2, 2)]),
            make(&[(h2, 2), (h1, 1)]),
            make(&[(h1, 1), (h2, 9)]),
            make(&[(Key(1), 1), (h1, 1), (h2, 2)]),
            make(&[(h2, 2), (Key(1), 1), (h1, 1)]),
        ];
        let mut seed = 0xD1B5_4A32_D192_ED03_u64;
        let mut next = |n: usize| {
            seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
            usize::try_from(seed >> 32).expect("32 bits") % n
        };
        let check_all = |runs: &Runs<PropSet<V>>, next: &mut dyn FnMut(usize) -> usize| {
            let len = runs.len();
            let mut positions = vec![0, 1, len.saturating_sub(1), len, len + 1, len + 5];
            let mut limits = vec![0, 1, len.saturating_sub(1), len, len + 1, usize::MAX];
            for _ in 0..8 {
                positions.push(next(len + 3));
                limits.push(next(len + 3));
            }
            for &at in &positions {
                for &limit in &limits {
                    assert_eq!(runs.next_change(at, limit), oracle_next_change(runs, at, limit), "next at={at} limit={limit} len={len}");
                    assert_eq!(runs.previous_change(at, limit), oracle_previous_change(runs, at, limit), "prev at={at} limit={limit} len={len}");
                }
            }
        };

        let mut runs = Runs::<PropSet<V>>::default();
        check_all(&runs, &mut next);
        for step in 0..300 {
            let len = runs.len();
            match next(5) {
                0 => {
                    let at = next(len + 1);
                    let n = 1 + next(6);
                    let val = palette[next(palette.len())].clone();
                    runs.insert(at, n, val);
                }
                1 if len > 0 => {
                    let a = next(len);
                    let b = a + 1 + next(len - a);
                    let _ = runs.remove(a..b);
                }
                2 if len > 0 => {
                    let a = next(len);
                    let b = a + 1 + next(len - a);
                    let val = palette[next(palette.len())].clone();
                    runs.map(a..b, |_, _| val.clone());
                }
                3 => {
                    let a = next(len + 1);
                    let b = a + next(len + 1 - a);
                    let pieces = (0..=next(4)).map(|_| (1 + next(4), palette[next(palette.len())].clone()));
                    runs.splice(a..b, Runs::from_runs(pieces));
                }
                _ => {
                    let val = palette[next(palette.len())].clone();
                    runs.join(Runs::new(1 + next(5), val));
                }
            }
            if step % 6 == 0 {
                check_all(&runs, &mut next);
            }
        }
        check_all(&runs, &mut next);
    }

    #[test]
    fn change_queries_skip_order_permuted_runs_in_logarithmic_visits() {
        use crate::props::{Key, PropSet, Typed, key_bit, tests::V};
        let h1 = Key(32);
        let h2 = (33..1024).map(Key).find(|&k| key_bit(k) == key_bit(h1)).expect("hash collision");
        let make = |pairs: &[(Key, u32)]| {
            pairs.iter().rev().fold(PropSet::default(), |s, &(k, v)| s.put(k, &V::N(v), &Typed::None))
        };
        let ab = make(&[(Key(1), 1), (h1, 2), (h2, 3)]);
        let ba = make(&[(h2, 3), (Key(1), 1), (h1, 2)]);
        let diff_colliding = make(&[(Key(1), 1), (h1, 2), (h2, 9)]);
        assert_eq!(ab, ba);
        assert!(!ab.same_order(&ba));

        // All 50k runs equal (reordered): O(1) zero-visit fast return, including clipped & oversized limits.
        let uniform = Runs::from_runs((0..50_000).map(|i| (2, if i % 2 == 0 { ab.clone() } else { ba.clone() })));
        assert_eq!(uniform.count(), 50_000);
        assert_eq!(uniform.next_change_counted(0, 100_000), (100_000, 0));
        assert_eq!(uniform.next_change_counted(0, usize::MAX), (100_000, 0));
        assert_eq!(uniform.next_change_counted(100_000, usize::MAX), (usize::MAX, 0));
        assert_eq!(uniform.previous_change_counted(100_000, 0), (0, 0));
        assert_eq!(uniform.previous_change_counted(50_000, 123), (123, 0));

        // Distant real change on a colliding hashed key at both ends of 50k permuted runs.
        let mut bounded = Vec::with_capacity(50_002);
        bounded.push((2, diff_colliding.clone()));
        for i in 0..50_000 {
            bounded.push((2, if i % 2 == 0 { ab.clone() } else { ba.clone() }));
        }
        bounded.push((2, diff_colliding));
        let runs = Runs::from_runs(bounded);
        assert_eq!(runs.count(), 50_002);

        // Adjacent change hits in 0 subtree visits via at_with_next.
        assert_eq!(runs.next_change_counted(0, runs.len()), (2, 0));
        let (fwd, fwd_visits) = runs.next_change_counted(2, runs.len());
        assert_eq!(fwd, runs.len() - 2);
        assert!(fwd_visits < 120, "expected O(log R) visits, got {fwd_visits}");

        let (bwd, bwd_visits) = runs.previous_change_counted(runs.len() - 2, 0);
        assert_eq!(bwd, 2);
        assert!(bwd_visits < 120, "expected O(log R) visits, got {bwd_visits}");
    }
}
