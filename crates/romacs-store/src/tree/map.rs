//! Pruned persistent range mapping over [`Tree`] with adjacent-item coalescing.

use super::{Item, Link, MonoidSummary, Node, Summary, Tree, item_len, merge, node, single, total};
use std::ops::Range;
use std::sync::Arc;

enum ItemEdit<T> {
    Keep,
    Replace(T),
    SplitRight(T, T),
    SplitLeft(T, T),
    SplitBoth(T, T, T),
}

struct MapOps<'a, S, F, M, A> {
    can_skip: &'a S,
    map_item: &'a mut F,
    can_merge: &'a M,
    absorb: &'a A,
    visits: usize,
}

fn first_item<T: Item>(link: Option<&Arc<Node<T>>>) -> Option<&T>
where
    T::Summary: MonoidSummary,
{
    let mut cur = link?.as_ref();
    while let Some(left) = cur.left.as_deref() {
        cur = left;
    }
    Some(&cur.item)
}

fn last_item<T: Item>(link: Option<&Arc<Node<T>>>) -> Option<&T>
where
    T::Summary: MonoidSummary,
{
    let mut cur = link?.as_ref();
    while let Some(right) = cur.right.as_deref() {
        cur = right;
    }
    Some(&cur.item)
}

fn pop_first_len<T: Item>(link: &mut Link<T>) -> usize
where
    T::Summary: MonoidSummary,
{
    let Some(arc) = link.as_mut() else { return 0 };
    if arc.left.is_none() {
        let len = item_len(arc);
        let right = match Arc::get_mut(arc) {
            Some(n) => n.right.take(),
            None => arc.right.clone(),
        };
        *link = right;
        return len;
    }
    let n = Arc::make_mut(arc);
    let len = pop_first_len(&mut n.left);
    n.fix();
    len
}

fn pop_last_len<T: Item>(link: &mut Link<T>) -> usize
where
    T::Summary: MonoidSummary,
{
    let Some(arc) = link.as_mut() else { return 0 };
    if arc.right.is_none() {
        let len = item_len(arc);
        let left = match Arc::get_mut(arc) {
            Some(n) => n.left.take(),
            None => arc.left.clone(),
        };
        *link = left;
        return len;
    }
    let n = Arc::make_mut(arc);
    let len = pop_last_len(&mut n.right);
    n.fix();
    len
}

fn map_single_item<T: Item>(
    item: &T,
    item_start: usize,
    item_end: usize,
    range: &Range<usize>,
    map_item: &mut impl FnMut(Range<usize>, &T) -> Option<T>,
) -> ItemEdit<T>
where
    T::Summary: MonoidSummary,
{
    if item_end <= range.start || item_start >= range.end {
        return ItemEdit::Keep;
    }
    let clipped = item_start.max(range.start)..item_end.min(range.end);
    let Some(now) = map_item(clipped.clone(), item) else {
        return ItemEdit::Keep;
    };
    match (clipped.start > item_start, clipped.end < item_end) {
        (false, false) => ItemEdit::Replace(now),
        (true, false) => ItemEdit::SplitRight(item.split(clipped.start - item_start).0, now),
        (false, true) => ItemEdit::SplitLeft(now, item.split(clipped.end - item_start).1),
        (true, true) => ItemEdit::SplitBoth(
            item.split(clipped.start - item_start).0,
            now,
            item.split(clipped.end - item_start).1,
        ),
    }
}

fn coalesce_edges<T, S, F, M, A>(
    left: &mut Link<T>,
    item: &mut T,
    right: &mut Link<T>,
    check_left: bool,
    check_right: bool,
    ops: &MapOps<'_, S, F, M, A>,
) where
    T: Item,
    T::Summary: MonoidSummary,
    M: Fn(&T, &T) -> bool,
    A: Fn(&mut T, usize),
{
    if check_left && last_item(left.as_ref()).is_some_and(|l| (ops.can_merge)(l, item)) {
        (ops.absorb)(item, pop_last_len(left));
    }
    if check_right && first_item(right.as_ref()).is_some_and(|r| (ops.can_merge)(item, r)) {
        (ops.absorb)(item, pop_first_len(right));
    }
}

fn reassemble_split<T, S, F, M, A>(
    mut left: Link<T>,
    edit: ItemEdit<T>,
    mut right: Link<T>,
    ops: &MapOps<'_, S, F, M, A>,
) -> Link<T>
where
    T: Item,
    T::Summary: MonoidSummary,
    M: Fn(&T, &T) -> bool,
    A: Fn(&mut T, usize),
{
    match edit {
        ItemEdit::SplitRight(prefix, mut now) => {
            if first_item(right.as_ref()).is_some_and(|r| (ops.can_merge)(&now, r)) {
                (ops.absorb)(&mut now, pop_first_len(&mut right));
            }
            merge(merge(left, Some(single(prefix))), merge(Some(single(now)), right))
        }
        ItemEdit::SplitLeft(mut now, suffix) => {
            if last_item(left.as_ref()).is_some_and(|l| (ops.can_merge)(l, &now)) {
                (ops.absorb)(&mut now, pop_last_len(&mut left));
            }
            merge(merge(left, Some(single(now))), merge(Some(single(suffix)), right))
        }
        ItemEdit::SplitBoth(prefix, now, suffix) => {
            let mid = merge(Some(single(now)), Some(single(suffix)));
            merge(merge(left, Some(single(prefix))), merge(mid, right))
        }
        ItemEdit::Keep | ItemEdit::Replace(_) => unreachable!("only split edits"),
    }
}

fn map_node_shared<T, S, F, M, A>(
    link: &mut Link<T>,
    base: usize,
    item_start: usize,
    item_end: usize,
    range: &Range<usize>,
    ops: &mut MapOps<'_, S, F, M, A>,
) -> bool
where
    T: Item,
    T::Summary: MonoidSummary,
    S: Fn(&T::Summary, &T) -> bool,
    F: FnMut(Range<usize>, &T) -> Option<T>,
    M: Fn(&T, &T) -> bool,
    A: Fn(&mut T, usize),
{
    let Some(arc) = link.as_ref() else { return false };
    let mut left = arc.left.clone();
    let left_ch = range.start < item_start && map_node(&mut left, base, range, ops);
    let edit = map_single_item(&arc.item, item_start, item_end, range, ops.map_item);
    let mut right = arc.right.clone();
    let right_ch = range.end > item_end && map_node(&mut right, item_end, range, ops);
    match edit {
        ItemEdit::Keep if !left_ch && !right_ch => return false,
        ItemEdit::Keep => {
            let mut item = arc.item.clone();
            coalesce_edges(&mut left, &mut item, &mut right, left_ch, right_ch, ops);
            *link = Some(node(item, left, right));
        }
        ItemEdit::Replace(mut now) => {
            coalesce_edges(&mut left, &mut now, &mut right, true, true, ops);
            *link = Some(node(now, left, right));
        }
        split => *link = reassemble_split(left, split, right, ops),
    }
    true
}

fn map_node<T, S, F, M, A>(
    link: &mut Link<T>,
    base: usize,
    range: &Range<usize>,
    ops: &mut MapOps<'_, S, F, M, A>,
) -> bool
where
    T: Item,
    T::Summary: MonoidSummary,
    S: Fn(&T::Summary, &T) -> bool,
    F: FnMut(Range<usize>, &T) -> Option<T>,
    M: Fn(&T, &T) -> bool,
    A: Fn(&mut T, usize),
{
    let Some(arc) = link.as_ref() else { return false };
    if base + arc.summary.len() <= range.start || base >= range.end {
        return false;
    }
    ops.visits += 1;
    if (ops.can_skip)(&arc.summary, &arc.item) {
        return false;
    }
    let item_start = base + total(arc.left.as_ref());
    let item_end = item_start + item_len(arc);
    let Some(n) = link.as_mut().and_then(Arc::get_mut) else {
        return map_node_shared(link, base, item_start, item_end, range, ops);
    };
    let left_ch = range.start < item_start && map_node(&mut n.left, base, range, ops);
    let edit = map_single_item(&n.item, item_start, item_end, range, ops.map_item);
    let right_ch = range.end > item_end && map_node(&mut n.right, item_end, range, ops);
    match edit {
        ItemEdit::Keep if !left_ch && !right_ch => return false,
        ItemEdit::Keep => {
            coalesce_edges(&mut n.left, &mut n.item, &mut n.right, left_ch, right_ch, ops);
            n.fix();
        }
        ItemEdit::Replace(mut now) => {
            coalesce_edges(&mut n.left, &mut now, &mut n.right, true, true, ops);
            n.item = now;
            n.fix();
        }
        split => {
            let (left, right) = (n.left.take(), n.right.take());
            *link = reassemble_split(left, split, right, ops);
        }
    }
    true
}

impl<T: Item> Tree<T>
where
    T::Summary: MonoidSummary,
{
    /// Map items overlapping `range` in place (COW when shared), skipping entire
    /// subtrees where `can_skip` holds and coalescing newly mergeable neighbours.
    /// Returns `(tree_modified, node_visits)`.
    pub(crate) fn map_range_pruned(
        &mut self,
        range: &Range<usize>,
        can_skip: impl Fn(&T::Summary, &T) -> bool,
        mut map_item: impl FnMut(Range<usize>, &T) -> Option<T>,
        can_merge: impl Fn(&T, &T) -> bool,
        absorb: impl Fn(&mut T, usize),
    ) -> (bool, usize) {
        if range.is_empty() {
            return (false, 0);
        }
        let mut ops = MapOps {
            can_skip: &can_skip,
            map_item: &mut map_item,
            can_merge: &can_merge,
            absorb: &absorb,
            visits: 0,
        };
        let modified = map_node(&mut self.root, 0, range, &mut ops);
        (modified, ops.visits)
    }
}
