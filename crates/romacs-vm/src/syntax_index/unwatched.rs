//! Where a text may hold `syntax-table` values no scan has watched yet
//! (`watch_syntax_properties`): one span of character offsets, widened by
//! each property change and moved by each edit. A scan that stops for Lisp
//! every few lines then reads the values that stop made, not every one in
//! the text again.

/// The offsets from START to END. A new text's span is all of it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub(crate) struct Unwatched {
    start: usize,
    end: usize,
}

impl Default for Unwatched {
    fn default() -> Self {
        Self { start: 0, end: usize::MAX }
    }
}

impl Unwatched {
    const NONE: Self = Self { start: 0, end: 0 };

    /// The span in a text of CHARS characters.
    pub(crate) fn within(self, chars: usize) -> std::ops::Range<usize> {
        self.start.min(chars)..self.end.min(chars)
    }

    /// Every value in the text is watched.
    pub(crate) fn clear(&mut self) {
        *self = Self::NONE;
    }

    /// The property of START..END changed.
    pub(super) fn add(&mut self, start: usize, end: usize) {
        *self = if self.start >= self.end {
            Self { start, end }
        } else {
            Self { start: self.start.min(start), end: self.end.max(end) }
        };
    }

    /// START..END became INSERTED characters: what lay in it is at most
    /// what replaced it.
    pub(super) fn edit(&mut self, start: usize, end: usize, inserted: usize) {
        let moved = |at: usize, inside: usize| match at {
            usize::MAX => at,
            _ if at >= end => at - (end - start) + inserted,
            _ => at.min(inside),
        };
        *self = Self { start: moved(self.start, start), end: moved(self.end, start + inserted) };
    }
}

#[cfg(test)]
mod tests {
    use super::Unwatched;

    #[test]
    fn an_edit_moves_the_span_with_its_text() {
        let after = |edit: (usize, usize, usize)| {
            let mut span = Unwatched::NONE;
            span.add(10, 20);
            span.edit(edit.0, edit.1, edit.2);
            span.within(100)
        };
        assert_eq!(after((0, 5, 0)), 5..15);
        assert_eq!(after((3, 3, 4)), 14..24);
        assert_eq!(after((30, 40, 1)), 10..20);
        assert_eq!(after((12, 15, 0)), 10..17);
        assert_eq!(after((5, 12, 1)), 5..14);
        assert_eq!(after((15, 30, 2)), 10..17);
        assert_eq!(after((0, 50, 0)).len(), 0);
        let mut whole = Unwatched::default();
        whole.edit(0, 9, 0);
        assert_eq!(whole.within(7), 0..7);
    }
}
