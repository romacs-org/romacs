//! Fast `Table<Object>` allocation path: avoids out-of-line
//! `drop_in_place::<Object>` calls and 32-byte stack spills when reusing
//! a `FREE` slot (which sweep always leaves as `Object::Free`).
use super::{CARD, FREE, FRESH, IN_USE, Table};
use crate::data::Object;

#[cold]
#[inline(never)]
fn replace_non_free(slot: &mut Object, value: Object, index: usize) -> usize {
    *slot = value;
    index
}

impl Table<Object> {
    /// Allocate a new `Object` entry, keeping the hot in-card reuse path
    /// call-free and bypassing `drop_in_place::<Object>` for `Object::Free`.
    #[expect(
        clippy::inline_always,
        reason = "inlining the call-free in-card fast path into allocate_float/float_kernel avoids callee-saved spills and drop_in_place"
    )]
    #[inline(always)]
    pub(crate) fn alloc_object(&mut self, value: Object) -> usize {
        let at = self.cursor;
        if self.free != 0
            && !at.is_multiple_of(CARD)
            && let Some(color) = self.colors.get_mut(at)
            && *color == FREE
        {
            #[cfg(test)]
            {
                self.reused += 1;
            }
            self.free -= 1;
            self.cursor = at + 1;
            self.cards.set(at / CARD, FRESH);
            self.watch.clear(at);
            *color = IN_USE;
            let slot = &mut self.entries[at];
            if matches!(slot, Object::Free) {
                std::mem::forget(std::mem::replace(slot, value));
                return at;
            }
            return replace_non_free(slot, value, at);
        }
        self.alloc_object_slow(value)
    }

    /// Allocate a `Float` directly into a `FREE` slot without constructing a
    /// 32-byte `Object` temporary on the stack before branching.
    #[expect(
        clippy::inline_always,
        reason = "keeps float_kernel's hot path free of 32-byte stack spills and store-forwarding stalls"
    )]
    #[inline(always)]
    pub(crate) fn alloc_float(&mut self, value: f64) -> usize {
        let at = self.cursor;
        if self.free != 0
            && !at.is_multiple_of(CARD)
            && let Some(color) = self.colors.get_mut(at)
            && *color == FREE
        {
            #[cfg(test)]
            {
                self.reused += 1;
            }
            self.free -= 1;
            self.cursor = at + 1;
            self.cards.set(at / CARD, FRESH);
            self.watch.clear(at);
            *color = IN_USE;
            let slot = &mut self.entries[at];
            if matches!(slot, Object::Free) {
                std::mem::forget(std::mem::replace(slot, Object::Float(value)));
                return at;
            }
            return replace_non_free(slot, Object::Float(value), at);
        }
        self.alloc_object_slow(Object::Float(value))
    }

    #[cold]
    #[inline(never)]
    fn alloc_object_slow(&mut self, value: Object) -> usize {
        if self.free == 0 {
            return self.push(value);
        }
        let Some(i) = self.next_free() else {
            return self.push(value);
        };
        #[cfg(test)]
        {
            self.reused += 1;
        }
        self.free -= 1;
        self.cursor = i + 1;
        self.cards.set(i / CARD, FRESH);
        self.watch.clear(i);
        self.colors[i] = IN_USE;
        let slot = &mut self.entries[i];
        if matches!(slot, Object::Free) {
            std::mem::forget(std::mem::replace(slot, value));
        } else {
            *slot = value;
        }
        i
    }
}

#[cfg(test)]
mod tests {
    use super::{Object, Table};
    use crate::list_index::Kind;

    #[test]
    fn object_reuse_clears_watches() {
        let kinds = [Kind::TimerPass as usize, Kind::IdleTimerPass as usize, Kind::WhereIs as usize];
        let mut t = Table::default();
        for i in 0..5 {
            t.push(Object::Vector(Vec::new()));
            for kind in kinds { t.watch.watch(i, kind); }
        }
        assert!(t.mark(0));
        assert!(t.mark(4));
        assert_eq!(t.sweep(false, |entry| *entry = Object::Free), 3);

        // The sweep starts the cursor at a card boundary, then both inline paths hit.
        assert_eq!(t.alloc_object(Object::Vector(Vec::new())), 1);
        assert_eq!(t.alloc_object(Object::Vector(Vec::new())), 2);
        assert_eq!(t.alloc_float(1.0), 3);
        for i in 1..=3 {
            *t.entry_mut(i) = Object::Float(2.0);
            assert_eq!(kinds.map(|kind| t.watch.stores(kind)), [0; 3], "reused slot {i}");
        }
        *t.entry_mut(4) = Object::Float(3.0);
        assert_eq!(kinds.map(|kind| t.watch.stores(kind)), [1; 3]);
        for kind in kinds { t.watch.watch(1, kind); }
        *t.entry_mut(1) = Object::Float(4.0);
        assert_eq!(kinds.map(|kind| t.watch.stores(kind)), [2; 3]);
    }
}
