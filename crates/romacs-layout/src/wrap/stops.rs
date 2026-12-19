//! A fitted row's editable positions, including offscreen cells. The
//! inverse permutation lets a logical point enter the row in O(log n).
use std::ops::Range;

#[derive(Debug)]
pub(crate) struct Stops {
    physical: Box<[usize]>,
    logical: Box<[usize]>,
}

impl Stops {
    /// CELLS yields (logical index, byte) in visual order, omitting
    /// zero-width cells. Only the last row owns the hard break.
    pub(crate) fn new(count: usize, cells: impl Iterator<Item = Option<(usize, usize)>>, end: Option<usize>, rtl: bool) -> Result<Self, String> {
        let len = count + usize::from(end.is_some());
        let mut physical = Vec::with_capacity(len);
        let mut logical = vec![usize::MAX; len];
        if rtl && let Some(byte) = end {
            logical[count] = 0;
            physical.push(byte);
        }
        for (i, cell) in cells.enumerate() {
            if i % 512 == 0 { romacs_layout_input::cancel::check()?; }
            let Some((index, byte)) = cell else { continue };
            logical[index] = physical.len();
            physical.push(byte);
        }
        if !rtl && let Some(byte) = end {
            logical[count] = physical.len();
            physical.push(byte);
        }
        let mut used = 0;
        for i in 0..logical.len() {
            if i % 512 == 0 { romacs_layout_input::cancel::check()?; }
            if logical[i] != usize::MAX {
                logical[used] = logical[i];
                used += 1;
            }
        }
        logical.truncate(used);
        Ok(Self { physical: physical.into_boxed_slice(), logical: logical.into_boxed_slice() })
    }

    pub(crate) fn last_logical(&self) -> Option<usize> {
        self.logical.last().map(|&i| self.physical[i])
    }

    pub(super) fn bytes(&self) -> usize {
        // Rc allocation includes the strong and weak reference counts.
        std::mem::size_of::<Self>() + 2 * std::mem::size_of::<usize>()
            + std::mem::size_of_val(&*self.physical) + std::mem::size_of_val(&*self.logical)
    }

    /// A logical command may leave point on a mark or formatting control.
    /// Find the preceding stop, preserving point itself even inside a
    /// shared display-string anchor.
    fn containing(&self, point: usize, skip: &Range<usize>) -> Option<usize> {
        let before = self.logical.partition_point(|&i| self.physical[i] <= point);
        let &i = self.logical[..before].last()?;
        if self.physical[i] == point || !skip.contains(&self.physical[i]) { return Some(i); }
        let prior = self.logical[..before].partition_point(|&i| self.physical[i] < skip.start);
        self.logical[..prior].last().copied()
    }

    pub(crate) fn adjacent(&self, point: Option<usize>, right: bool, forward: bool, skip: &Range<usize>) -> Option<usize> {
        let current = point.and_then(|at| self.containing(at, skip));
        if current.is_none() && point.is_some() && !forward { return None; }
        let visible = |byte: &usize| !skip.contains(byte);
        if right {
            self.physical[current.map_or(0, |i| i + 1)..].iter().copied().find(visible)
        } else {
            self.physical[..current.unwrap_or(self.physical.len())].iter().rev().copied().find(visible)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::Stops;

    #[test]
    fn a_mark_uses_its_cell_and_a_shared_anchor_does_not_change_the_index() {
        let stops = Stops::new(4, [(0, 0), (3, 8), (2, 4)].into_iter().map(Some), Some(10), false).unwrap();
        assert_eq!(stops.adjacent(Some(6), true, true, &(0..0)), Some(10));
        assert_eq!(stops.adjacent(Some(6), true, true, &(4..8)), Some(8));
        assert_eq!(stops.adjacent(Some(4), false, false, &(4..9)), Some(0));
        assert_eq!(stops.adjacent(Some(4), false, false, &(0..0)), Some(8));
        assert_eq!(stops.bytes(), std::mem::size_of::<Stops>() + 10 * std::mem::size_of::<usize>());
    }

    #[test]
    fn only_the_last_row_owns_the_newline() {
        for rtl in [true, false] {
            let empty = Stops::new(0, std::iter::empty(), Some(5), rtl).unwrap();
            assert_eq!(empty.adjacent(None, !rtl, true, &(0..0)), Some(5));
            let row = Stops::new(1, [(0, 3)].into_iter().map(Some), None, rtl).unwrap();
            assert_eq!(row.adjacent(Some(3), !rtl, true, &(0..0)), None);
        }
    }
}
