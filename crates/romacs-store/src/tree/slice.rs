//! A range of a tree as a tree of its own.

use super::{Item, Link, MonoidSummary, Node, Tree, item_len, node, total};
use std::ops::Range;
use std::sync::Arc;

impl<T: Item> Tree<T>
where
    T::Summary: MonoidSummary,
{
    /// The items meeting RANGE, which is not empty, clipped to it. Whole
    /// subtrees are shared. Only the O(log n) nodes above a cut are new, and
    /// nothing outside RANGE is copied or summed: comparing two large property
    /// sets there could cost more than the slice.
    pub(crate) fn slice(&self, range: Range<usize>) -> Self {
        debug_assert!(!range.is_empty());
        Self { root: slice(self.root.as_ref(), range.start, range.end) }
    }
}

/// An item left in place keeps the tree as random as the one it came from.
fn slice<T: Item>(link: Option<&Arc<Node<T>>>, start: usize, end: usize) -> Link<T>
where
    T::Summary: MonoidSummary,
{
    if start == 0 && end >= total(link) {
        return link.cloned();
    }
    let n = link?;
    let before = total(n.left.as_ref());
    let after = before + item_len(n);
    if end <= before {
        return slice(n.left.as_ref(), start, end);
    }
    if start >= after {
        return slice(n.right.as_ref(), start - after, end - after);
    }
    let left = if start < before { slice(n.left.as_ref(), start, before) } else { None };
    let right = if end > after { slice(n.right.as_ref(), 0, end - after) } else { None };
    Some(node(clip(&n.item, start.saturating_sub(before), end.min(after) - before), left, right))
}

/// ITEM from START to END, inside its length.
fn clip<T: Item>(item: &T, start: usize, end: usize) -> T
where
    T::Summary: MonoidSummary,
{
    let head = if end < item.item_len() { item.split(end).0 } else { item.clone() };
    if start > 0 { head.split(start).1 } else { head }
}
