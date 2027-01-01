//! A persistent randomized search tree of items that each cover a length of text.
//!
//! Nodes are shared through `Arc`: cloning a tree is O(1), and a write
//! copies only the nodes on its path (`Arc::make_mut`), so a snapshot taken
//! before the write keeps its own. Nothing a reader does mutates a node.

mod cover;
mod map;
mod slice;
#[cfg(test)]
mod tests;

pub(crate) use cover::{Branch, Cover, WeakBranch};
#[cfg(test)]
use crate::live::Seen;
use std::cell::Cell;
use std::sync::Arc;

/// Length-bearing summary cached at each tree node (zero bounds on holders).
pub(crate) trait Summary {
    fn len(&self) -> usize;
}

/// Summary supporting in-place length adjustment (no cumulative `add` required).
pub(crate) trait MonoidSummary: Summary + Clone + Default {
    fn add_len(&mut self, delta: isize);
}

/// Cumulative summary supporting left-to-right prefix addition for weighted seeks (`Text`).
pub(crate) trait CumulativeSummary: MonoidSummary {
    fn add(&self, other: &Self) -> Self;
}

impl Summary for usize {
    #[inline]
    fn len(&self) -> usize {
        *self
    }
}

impl MonoidSummary for usize {
    #[inline]
    fn add_len(&mut self, delta: isize) {
        *self = self.wrapping_add_signed(delta);
    }
}

impl CumulativeSummary for usize {
    #[inline]
    fn add(&self, other: &Self) -> Self {
        self + other
    }
}

/// An item with a cached summary (no `Clone` or `MonoidSummary` bound so
/// holders of [`Tree`] need not bound their value type).
pub(crate) trait Summarized {
    type Summary: Summary;
    fn item_len(&self) -> usize;
}

/// A splittable, cloneable item of a [`Tree`]: it covers `summary().len()`
/// bytes, never zero, and can be cut in two inside that length.
pub(crate) trait Item: Summarized + Clone
where
    Self::Summary: MonoidSummary,
{
    fn summary(&self) -> Self::Summary;
    /// Recompute DST in place from LEFT, SELF, and RIGHT without temporary clones.
    fn fix_summary(
        &self,
        dst: &mut Self::Summary,
        left: Option<Branch<'_, Self>>,
        right: Option<Branch<'_, Self>>,
    );
    /// The item cut at AT, 0 < AT < `summary().len()`: before and after.
    fn split(&self, at: usize) -> (Self, Self);
}

struct Node<T: Summarized> {
    item: T,
    summary: T::Summary,
    count: usize,
    left: Link<T>,
    right: Link<T>,
}

impl<T: Summarized + Clone> Clone for Node<T>
where
    T::Summary: Clone,
{
    fn clone(&self) -> Self {
        Self {
            item: self.item.clone(),
            summary: self.summary.clone(),
            count: self.count,
            left: self.left.clone(),
            right: self.right.clone(),
        }
    }
}

type Link<T> = Option<Arc<Node<T>>>;
/// An item and the offset it starts at.
pub(crate) type Placed<'a, T> = (&'a T, usize);
/// The edge byte a range search stopped at, and the item there unless a whole subtree matched.
pub(crate) type Hit<'a, T> = (usize, Option<Placed<'a, T>>);

#[inline]
fn total<T: Summarized>(link: Option<&Arc<Node<T>>>) -> usize {
    link.map_or(0, |n| n.summary.len())
}

#[inline]
fn item_len<T: Summarized>(n: &Node<T>) -> usize {
    n.item.item_len()
}

#[inline]
fn count<T: Summarized>(link: Option<&Arc<Node<T>>>) -> usize {
    link.map_or(0, |n| n.count)
}

impl<T: Item> Node<T>
where
    T::Summary: MonoidSummary,
{
    #[inline]
    fn fix(&mut self) {
        self.item.fix_summary(
            &mut self.summary,
            self.left.as_ref().map(Branch),
            self.right.as_ref().map(Branch),
        );
        self.count = count(self.left.as_ref()) + 1 + count(self.right.as_ref());
    }
}

fn node<T: Item>(item: T, left: Link<T>, right: Link<T>) -> Arc<Node<T>>
where
    T::Summary: MonoidSummary,
{
    let mut n = Node { summary: item.summary(), item, count: 1, left, right };
    if n.left.is_some() || n.right.is_some() {
        n.fix();
    }
    Arc::new(n)
}

fn single<T: Item>(item: T) -> Arc<Node<T>>
where
    T::Summary: MonoidSummary,
{
    node(item, None, None)
}

/// Choose a root in proportion to the number of items on each side
/// (Martínez and Roura). Draw anew at each join, even when both inputs
/// share the very same nodes. Stored priorities made repeated copies tie
/// forever, turning ordinary appends of a propertized string into a spine.
fn merge<T: Item>(a: Link<T>, b: Link<T>) -> Link<T>
where
    T::Summary: MonoidSummary,
{
    match (a, b) {
        (None, b) => b,
        (a, None) => a,
        (Some(mut a), Some(mut b)) => {
            if rank(a.count + b.count) < a.count {
                let n = Arc::make_mut(&mut a);
                n.right = merge(n.right.take(), Some(b));
                n.fix();
                Some(a)
            } else {
                let n = Arc::make_mut(&mut b);
                n.left = merge(Some(a), n.left.take());
                n.fix();
                Some(b)
            }
        }
    }
}

thread_local! {
    static NEXT_DRAW: Cell<u32> = const { Cell::new(1) };
}

const PRIORITY_STEP: u32 = 0x9E37_79B9;

/// Scale a 32-bit draw into 0..n. Shared run maps can exceed the buffer
/// byte limit, so the product needs 32 bits beyond the item count.
fn rank(n: usize) -> usize {
    let seed = NEXT_DRAW.get();
    NEXT_DRAW.set(seed.wrapping_add(PRIORITY_STEP));
    let draw = mix_priority(seed);
    usize::try_from((u128::from(draw) * n as u128) >> 32).unwrap_or(0)
}

/// The anchor and overlay trees recompute each priority from its arena slot.
pub(crate) fn slot_priority(slot: u32) -> u32 {
    mix_priority(slot.wrapping_mul(PRIORITY_STEP))
}

fn mix_priority(n: u32) -> u32 {
    let mut x = n ^ 0x85EB_CA6B;
    x ^= x >> 16;
    x = x.wrapping_mul(0x7FEB_352D);
    x ^ (x >> 15)
}

/// Keep the initial part of a divided item in place. Its other half is
/// a new item, so it must compete for the root of the entire right tree.
fn split_apart<T: Item>(link: Link<T>, at: usize) -> (Link<T>, Link<T>, Option<T>)
where
    T::Summary: MonoidSummary,
{
    if at == 0 || at >= total(link.as_ref()) {
        return if at == 0 { (None, link, None) } else { (link, None, None) };
    }
    let Some(mut node) = link else { return (None, None, None) };
    let n = Arc::make_mut(&mut node);
    let before = total(n.left.as_ref());
    let len = item_len(n);
    if at <= before {
        let (a, b, cut) = split_apart(n.left.take(), at);
        n.left = b;
        n.fix();
        (a, Some(node), cut)
    } else if at >= before + len {
        let (a, b, cut) = split_apart(n.right.take(), at - before - len);
        n.right = a;
        n.fix();
        (Some(node), b, cut)
    } else {
        let (x, y) = n.item.split(at - before);
        let right = n.right.take();
        n.item = x;
        n.fix();
        (Some(node), right, Some(y))
    }
}

/// Replacing a strict interior adds two items: NOW and the tail. Each
/// has one chance in n+2 to take the root. If neither does, only descend
/// towards AT and extend the summaries of the unchanged ancestors.
fn insert_interior<T: Item>(
    link: &mut Link<T>,
    at: usize,
    now: T,
    shrink: &impl Fn(&mut T),
    update: &impl Fn(&mut T::Summary),
) where
    T::Summary: MonoidSummary,
{
    let Some(root) = link.as_mut() else { return };
    let choice = rank(root.count + 2);
    if choice < 2 {
        let (left, right, Some(mut tail)) = split_apart(link.take(), at) else {
            unreachable!("an interior replacement always splits an item")
        };
        shrink(&mut tail);
        *link = Some(if choice == 0 {
            node(now, left, merge(Some(single(tail)), right))
        } else {
            node(tail, merge(left, Some(single(now))), right)
        });
        return;
    }
    let n = Arc::make_mut(root);
    let before = total(n.left.as_ref());
    let item_bytes = item_len(n);
    if at < before {
        insert_interior(&mut n.left, at, now, shrink, update);
    } else if at >= before + item_bytes {
        insert_interior(&mut n.right, at - before - item_bytes, now, shrink, update);
    } else {
        let (left_part, mut tail) = n.item.split(at - before);
        shrink(&mut tail);
        n.item = left_part;
        n.right = merge(merge(Some(single(now)), Some(single(tail))), n.right.take());
    }
    n.count += 2;
    update(&mut n.summary);
}

/// Copy a shared path while descending to AT. BUMP adjusts each node on it
/// after a successful edit. Weak readers keep only the old identity.
fn update_node<T: Item>(
    link: &mut Link<T>,
    at: usize,
    bump: &impl Fn(&mut Node<T>),
    f: impl FnOnce(&mut T, usize) -> bool,
) -> bool
where
    T::Summary: MonoidSummary,
{
    let Some(node) = link.as_mut() else { return false };
    let n = Arc::make_mut(node);
    let (before, len) = (total(n.left.as_ref()), item_len(n));
    let edited = if at < before {
        update_node(&mut n.left, at, bump, f)
    } else if at < before + len || n.right.is_none() {
        f(&mut n.item, at - before)
    } else {
        update_node(&mut n.right, at - before - len, bump, f)
    };
    if edited { bump(n); }
    edited
}

#[cfg(test)]
fn walk_new<T: Summarized>(link: Option<&Arc<Node<T>>>, seen: &mut Seen, f: &mut impl FnMut(&T)) {
    let Some(n) = link else { return };
    if seen.first(Arc::as_ptr(n)) {
        walk_new(n.left.as_ref(), seen, f);
        f(&n.item);
        walk_new(n.right.as_ref(), seen, f);
    }
}

/// Subtree pruning decision for monoid-summary range searches.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum SubtreeDecision {
    /// No item in this subtree can match: skip it whole.
    Skip,
    /// Every item in this subtree matches: its boundary is immediately the answer.
    AllMatch,
    /// Descend into children and item.
    Descend,
}

/// One directional range walk serving both presence queries (`Some((item, start))`)
/// and monoid byte searches (`edge` byte + `visits`).
    fn find_in_node<'a, T: Summarized, const FORWARD: bool>(
        link: Option<&'a Arc<Node<T>>>,
        base: usize,
        start: usize,
        end: usize,
        classify: &impl Fn(&T::Summary, &T) -> SubtreeDecision,
        item_ok: &impl Fn(&T) -> bool,
        visits: &mut usize,
    ) -> Option<Hit<'a, T>> {
        let n = link?;
        let sub_end = base + n.summary.len();
        if sub_end <= start || base >= end { return None; }
        *visits += 1;
        match classify(&n.summary, &n.item) {
            SubtreeDecision::Skip => return None,
            SubtreeDecision::AllMatch => return Some((if FORWARD { base.max(start) } else { sub_end.min(end) }, None)),
            SubtreeDecision::Descend => {}
        }
        let item_start = base + total(n.left.as_ref());
        let item_end = item_start + item_len(n);
        let first = if FORWARD { (start < item_start).then(|| (n.left.as_ref(), base)) } else { (item_end < end).then(|| (n.right.as_ref(), item_end)) };
        if let Some((child, child_base)) = first
            && let Some(hit) = find_in_node::<T, FORWARD>(child, child_base, start, end, classify, item_ok, visits)
        {
            return Some(hit);
        }
        if item_end > start && item_start < end && item_ok(&n.item) {
            let edge = if FORWARD { item_start.max(start) } else { item_end.min(end) };
            return Some((edge, Some((&n.item, item_start))));
        }
        let second = if FORWARD { (item_end < end).then(|| (n.right.as_ref(), item_end)) } else { (start < item_start).then(|| (n.left.as_ref(), base)) };
        second.and_then(|(child, child_base)| find_in_node::<T, FORWARD>(child, child_base, start, end, classify, item_ok, visits))
    }

/// A persistent sequence of items, addressed by offset or summary.
pub(crate) struct Tree<T: Summarized> {
    root: Link<T>,
}

impl<T: Summarized> Clone for Tree<T> {
    fn clone(&self) -> Self {
        Self {
            root: self.root.clone(),
        }
    }
}

impl<T: Summarized> Default for Tree<T> {
    fn default() -> Self {
        Self { root: None }
    }
}

impl<T: Summarized> Tree<T> {
    #[inline]
    pub(crate) fn branch(&self) -> Option<Branch<'_, T>> {
        self.root.as_ref().map(Branch)
    }

    /// Borrow the root summary without cloning.
    #[inline]
    pub(crate) fn summary_ref(&self) -> Option<&T::Summary> {
        self.root.as_ref().map(|n| &n.summary)
    }

    #[inline]
    pub(crate) fn len(&self) -> usize {
        self.root.as_ref().map_or(0, |n| n.summary.len())
    }

    #[inline]
    pub(crate) fn count(&self) -> usize {
        count(self.root.as_ref())
    }

    /// Borrow the first (leftmost) item and its length in O(log n).
    pub(crate) fn first(&self) -> Option<(&T, usize)> {
        let mut cur = self.root.as_deref()?;
        while let Some(left) = cur.left.as_deref() {
            cur = left;
        }
        Some((&cur.item, item_len(cur)))
    }

    /// Borrow the last (rightmost) item and its start offset in O(log n).
    pub(crate) fn last(&self) -> Option<(&T, usize)> {
        let mut cur = self.root.as_deref()?;
        let mut base = 0;
        loop {
            let left_len = total(cur.left.as_ref());
            if let Some(right) = cur.right.as_deref() {
                base += left_len + item_len(cur);
                cur = right;
            } else {
                return Some((&cur.item, base + left_len));
            }
        }
    }

    /// One directional range search serving presence queries and monoid byte searches.
    pub(crate) fn find_in(
        &self,
        forward: bool,
        start: usize,
        end: usize,
        classify: impl Fn(&T::Summary, &T) -> SubtreeDecision,
        item_ok: impl Fn(&T) -> bool,
    ) -> (Option<Hit<'_, T>>, usize) {
        if start >= end { return (None, 0); }
        let mut visits = 0;
        let hit = if forward {
            find_in_node::<T, true>(self.root.as_ref(), 0, start, end, &classify, &item_ok, &mut visits)
        } else {
            find_in_node::<T, false>(self.root.as_ref(), 0, start, end, &classify, &item_ok, &mut visits)
        };
        (hit, visits)
    }

    /// Byte descent with optional compile-time successor tracking (`NEXT`).
    #[inline]
    fn seek_inner<const NEXT: bool>(&self, at: usize) -> Option<(Placed<'_, T>, Option<Placed<'_, T>>)> {
        let mut link = &self.root;
        let mut base = 0usize;
        let mut next_anc: Option<(&Node<T>, usize)> = None;
        while let Some(n) = link {
            let before = base + total(n.left.as_ref());
            if at < before {
                if NEXT {
                    next_anc = Some((n, before));
                }
                link = &n.left;
            } else {
                let after = before + item_len(n);
                if at < after || n.right.is_none() {
                    let next = if NEXT {
                        if let Some(mut r) = n.right.as_deref() {
                            while let Some(l) = r.left.as_deref() {
                                r = l;
                            }
                            Some((&r.item, after))
                        } else {
                            next_anc.map(|(p, p_start)| (&p.item, p_start))
                        }
                    } else {
                        None
                    };
                    return Some(((&n.item, before), next));
                }
                base = after;
                link = &n.right;
            }
        }
        None
    }

    /// The item holding offset AT and where it starts; at the end, the last.
    #[inline]
    pub(crate) fn seek(&self, at: usize) -> Option<(&T, usize)> {
        self.seek_inner::<false>(at).map(|(hit, _)| hit)
    }

    /// The item holding offset AT and its in-order successor in one descent.
    #[inline]
    pub(crate) fn seek_pair(&self, at: usize) -> Option<(Placed<'_, T>, Option<Placed<'_, T>>)> {
        self.seek_inner::<true>(at)
    }

    /// The item holding offset AT and its in-order predecessor in one descent.
    #[inline]
    pub(crate) fn seek_prev_pair(&self, at: usize) -> Option<(Placed<'_, T>, Option<Placed<'_, T>>)> {
        let mut link = &self.root;
        let mut base = 0usize;
        let mut prev_anc: Option<(&Node<T>, usize)> = None;
        while let Some(n) = link {
            let before = base + total(n.left.as_ref());
            if at < before {
                link = &n.left;
            } else {
                let after = before + item_len(n);
                if at < after || n.right.is_none() {
                    let prev = if let Some(mut l) = n.left.as_deref() {
                        while let Some(r) = l.right.as_deref() {
                            l = r;
                        }
                        Some((&l.item, before - item_len(l)))
                    } else {
                        prev_anc.map(|(p, p_start)| (&p.item, p_start))
                    };
                    return Some(((&n.item, before), prev));
                }
                prev_anc = Some((n, before));
                base = after;
                link = &n.right;
            }
        }
        None
    }

    /// The items from the one holding AT on, each with its start.
    pub(crate) fn iter_from(&self, at: usize) -> Iter<'_, T> {
        let mut iter = Iter::new();
        let mut link = &self.root;
        let mut base = 0;
        while let Some(n) = link {
            let start = base + total(n.left.as_ref());
            let len = item_len(n);
            if at < start {
                iter.push((n, start));
                link = &n.left;
            } else if at < start + len {
                iter.push((n, start));
                break;
            } else {
                base = start + len;
                link = &n.right;
            }
        }
        iter
    }

    /// Every item, in order.
    pub(crate) fn items(&self) -> impl Iterator<Item = &T> {
        self.iter_from(0).map(|(item, _)| item)
    }
}

impl<T: Item> Tree<T>
where
    T::Summary: MonoidSummary,
{
    /// Calls F on the items of the nodes SEEN has not met, in order,
    /// skipping a subtree whose root it has.
    #[cfg(test)]
    pub(crate) fn walk_new(&self, seen: &mut Seen, f: &mut impl FnMut(&T)) {
        walk_new(self.root.as_ref(), seen, f);
    }

    /// Choose a uniform root for each subtree and consume the items in
    /// order, in O(n). Only an iterator of unknown length needs staging.
    pub(crate) fn from_items(items: impl IntoIterator<Item = T>) -> Self {
        let mut items = items.into_iter();
        let (n, upper) = items.size_hint();
        if upper == Some(n) {
            Self::build(&mut items, n)
        } else {
            let staged = items.collect::<Vec<_>>();
            let len = staged.len();
            Self::build(&mut staged.into_iter(), len)
        }
    }

    fn build(items: &mut impl Iterator<Item = T>, n: usize) -> Self {
        if n == 0 { return Self::default(); }
        let before = if n == 1 { 0 } else { rank(n) };
        let left = Self::build(items, before);
        let Some(item) = items.next() else { return left };
        let right = Self::build(items, n - before - 1);
        Self::rooted(left, item, right)
    }

    pub(crate) fn rooted(left: Self, item: T, right: Self) -> Self {
        Self { root: Some(node(item, left.root, right.root)) }
    }

    pub(crate) fn summary(&self) -> T::Summary {
        self.root.as_ref().map_or_else(T::Summary::default, |n| n.summary.clone())
    }

    /// The longest path from the root, in nodes.
    #[cfg(test)]
    pub(crate) fn depth(&self) -> usize {
        fn depth<T: Summarized>(link: Option<&Arc<Node<T>>>) -> usize {
            link.map_or(0, |n| {
                1 + depth(n.left.as_ref()).max(depth(n.right.as_ref()))
            })
        }
        depth(self.root.as_ref())
    }

    /// Append ITEM.
    pub(crate) fn push(&mut self, item: T) {
        self.root = merge(self.root.take(), Some(single(item)));
    }

    /// Prepend ITEM.
    pub(crate) fn push_front(&mut self, item: T) {
        self.root = merge(Some(single(item)), self.root.take());
    }

    /// Replace `now.item_len()` bytes at AT strictly inside one existing item with NOW.
    pub(crate) fn insert_interior(
        &mut self,
        at: usize,
        now: T,
        shrink: impl Fn(&mut T),
        update: impl Fn(&mut T::Summary),
    ) {
        insert_interior(&mut self.root, at, now, &shrink, &update);
    }

    /// The tree cut at AT: this keeps what is before AT, the result the rest.
    pub(crate) fn split_off(&mut self, at: usize) -> Self {
        let (left, right, cut) = split_apart(self.root.take(), at);
        self.root = left;
        Self { root: merge(cut.map(single), right) }
    }

    /// Append OTHER after this tree.
    pub(crate) fn append(&mut self, other: Self) {
        self.root = merge(self.root.take(), other.root);
    }

    pub(crate) fn update_at(&mut self, at: usize, f: impl FnOnce(&mut T)) {
        update_node(&mut self.root, at, &Node::fix, |t, _| { f(t); true });
    }

    /// Change one length without joining unchanged values into new summaries.
    pub(crate) fn update_len(&mut self, at: usize, delta: isize, f: impl FnOnce(&mut T)) {
        update_node(&mut self.root, at, &|n| n.summary.add_len(delta), |t, _| { f(t); true });
    }
}

impl<T: Item> Tree<T>
where
    T::Summary: CumulativeSummary,
{
    /// Grow one item by ADDED, which every summary on its path gains.
    /// A refused insertion leaves every summary unchanged.
    pub(crate) fn grow_at(&mut self, at: usize, added: &T::Summary, insert: impl FnOnce(&mut T, usize) -> bool) -> bool {
        update_node(&mut self.root, at, &|n| n.summary = n.summary.add(added), insert)
    }

    /// The first item whose cumulative summary satisfies `reached` (or the
    /// last item if none), with the summary of everything before it and the
    /// number of tree nodes visited.
    pub(crate) fn seek_by_counted(
        &self,
        mut reached: impl FnMut(&T::Summary) -> bool,
    ) -> Option<(&T, T::Summary, usize)> {
        let mut link = &self.root;
        let mut base = T::Summary::default();
        let mut steps = 0usize;
        while let Some(n) = link {
            steps += 1;
            let before = match &n.left {
                Some(l) => base.add(&l.summary),
                None => base.clone(),
            };
            if reached(&before) {
                link = &n.left;
            } else {
                let after = before.add(&n.item.summary());
                if reached(&after) || n.right.is_none() {
                    return Some((&n.item, before, steps));
                }
                base = after;
                link = &n.right;
            }
        }
        None
    }

    /// The first item whose cumulative summary satisfies `reached` (or the
    /// last item if none), with the summary of everything before it.
    pub(crate) fn seek_by(
        &self,
        reached: impl FnMut(&T::Summary) -> bool,
    ) -> Option<(&T, T::Summary)> {
        self.seek_by_counted(reached)
            .map(|(item, before, _)| (item, before))
    }
}

const ITER_INLINE: usize = 48;

/// An in-order walk from an offset, stack-allocated up to depth 48.
pub(crate) struct Iter<'a, T: Summarized> {
    inline: [Option<(&'a Node<T>, usize)>; ITER_INLINE],
    inline_len: usize,
    overflow: Vec<(&'a Node<T>, usize)>,
}

impl<'a, T: Summarized> Iter<'a, T> {
    #[inline]
    fn new() -> Self {
        Self { inline: [None; ITER_INLINE], inline_len: 0, overflow: Vec::new() }
    }

    #[inline]
    fn push(&mut self, entry: (&'a Node<T>, usize)) {
        if self.overflow.is_empty() && self.inline_len < ITER_INLINE {
            self.inline[self.inline_len] = Some(entry);
            self.inline_len += 1;
        } else {
            self.overflow.push(entry);
        }
    }

    #[inline]
    fn pop(&mut self) -> Option<(&'a Node<T>, usize)> {
        if let Some(entry) = self.overflow.pop() {
            return Some(entry);
        }
        if self.inline_len > 0 {
            self.inline_len -= 1;
            return self.inline[self.inline_len].take();
        }
        None
    }

    /// Return the next item, omitting right subtrees whose summaries
    /// prove they contain no candidates. The initial seek path stays.
    pub(crate) fn next_descending(&mut self, descend: impl Fn(&T::Summary) -> bool) -> Option<(&'a T, usize)> {
        let (node, start) = self.pop()?;
        let mut link = &node.right;
        let base = start + item_len(node);
        while let Some(n) = link {
            if !descend(&n.summary) { break; }
            self.push((n, base + total(n.left.as_ref())));
            link = &n.left;
        }
        Some((&node.item, start))
    }
}

impl<'a, T: Summarized> Iterator for Iter<'a, T> {
    type Item = (&'a T, usize);

    fn next(&mut self) -> Option<Self::Item> {
        self.next_descending(|_| true)
    }
}
