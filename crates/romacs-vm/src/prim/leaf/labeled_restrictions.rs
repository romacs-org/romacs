//! editfns.c's labeled restrictions, the `:label` of `with-restriction`. A buffer
//! in one holds a stack of (LABEL BEGV ZV), innermost first, BEGV and ZV
//! markers at its bounds, over (nil BEGV ZV), the stack's last entry: the bounds
//! it had when the first was entered. While it holds one, `narrow-to-region`
//! narrows within the innermost and `widen` widens to it; `save-restriction`
//! saves and restores the stack with the bounds.
//!
//! GNU keeps an alist keyed by buffer (editfns.c `labeled_restrictions`). Here
//! each buffer keeps its own list (`PerBuffer`), so it is traced with the
//! buffer, goes with it, and an indirect buffer starts without one. A list
//! is never changed in place: a push conses onto it, a pop takes its tail.
use super::{Fault, Leaf, Result, Value, Vm};
use crate::{annotations::Marker, coordinates::ByteOffset, data::Object, prim::Out};
use romacs_store::Bias;
use std::ops::Range;

impl Vm {
    /// Buffer INDEX's labeled restrictions, nil when it has none.
    pub(crate) fn labeled_restrictions(&self, index: usize) -> Value {
        self.objects.per_buffer(index).map_or(Value::NIL, crate::forwarded::PerBuffer::labeled_restrictions)
    }

    pub(crate) fn set_labeled_restrictions(&mut self, index: usize, list: Value) {
        if self.labeled_restrictions(index) != list
            && let Some(p) = self.objects.per_buffer_mut(index) {
            p.set_labeled_restrictions(list);
        }
    }

    /// The innermost labeled restriction of buffer INDEX: its label (None
    /// for the outermost bounds, which GNU labels with an uninterned symbol
    /// no caller can name) and its bounds as character positions
    /// (`labeled_restrictions_peek_label` and `labeled_restrictions_get_bound`).
    pub(crate) fn innermost_labeled(&self, index: usize) -> Result<Option<(Option<Value>, i64, i64)>> {
        let list = self.labeled_restrictions(index);
        if list == Value::NIL { return Ok(None); }
        let (entry, under) = self.cons_pair(list)?;
        let (label, bounds) = self.cons_pair(entry)?;
        let (begv, rest) = self.cons_pair(bounds)?;
        let zv = self.cons_pair(rest)?.0;
        let label = (under != Value::NIL).then_some(label);
        Ok(Some((label, self.marker_position_value(begv)?.as_integer()?, self.marker_position_value(zv)?.as_integer()?)))
    }

    /// `labeled_restrictions_pop`: drop the innermost, or the whole stack when
    /// only the outermost bounds are left.
    pub(crate) fn pop_labeled(&mut self, index: usize) -> Result<()> {
        let list = self.labeled_restrictions(index);
        if list == Value::NIL { return Ok(()); }
        let rest = self.cons_pair(list)?.1;
        self.set_labeled_restrictions(index, rest);
        Ok(())
    }

    /// Return the widened bounds and whether to pop the outer label after claiming.
    pub(crate) fn widen_bounds(&self, index: usize) -> Result<(Range<ByteOffset>, bool)> {
        let text = self.text_at(index)?;
        match self.innermost_labeled(index)? {
            Some((label, start, end)) => Ok((text.byte_of_position(start)?..text.byte_of_position(end)?, label.is_none())),
            None => Ok((ByteOffset(0)..ByteOffset(text.len_bytes()), false)),
        }
    }

    /// GNU rejects positions outside the buffer before clipping to a label.
    pub(crate) fn narrow_bounds(&self, index: usize, a: i64, b: i64) -> Result<Option<Range<ByteOffset>>> {
        let text = self.text_at(index)?;
        let (mut start, mut end) = (a.min(b), a.max(b));
        if start < 1 || end > text.z()? { return Ok(None); }
        if let Some((_, begv, zv)) = self.innermost_labeled(index)? {
            start = start.clamp(begv, zv);
            end = end.clamp(begv, zv);
        }
        Ok(Some(text.byte_of_position(start)?..text.byte_of_position(end)?))
    }

    pub(crate) fn apply_restriction(&mut self, index: usize, bounds: Range<ByteOffset>, pop: bool) -> Result<Value> {
        self.text_at_mut(index)?.narrow(bounds)?;
        if pop { self.pop_labeled(index)?; }
        Ok(Value::NIL)
    }

    /// (LABEL BEGV ZV) at buffer INDEX's bounds now, its markers of
    /// insertion type nil, as `point-min-marker` and `point-max-marker` make them.
    fn labeled_entry(&mut self, index: usize, label: Value) -> Result<Value> {
        let bounds = self.text_at(index)?.accessible();
        let buffer = self.buffer_cell();
        let begv = self.create_buffer_marker(buffer, 0, bounds.start.0, Bias::Left)?;
        let zv = self.create_buffer_marker(buffer, 0, bounds.end.0, Bias::Left)?;
        let [begv, zv] = [begv, zv].map(|anchor| {
            self.allocate_object(Object::Marker(Box::new(Marker { buffer, anchor: Some(anchor), bias: Bias::Left, last_position: 0 })))
        });
        Ok(self.list_value(&[label, begv, zv]))
    }
}

impl Leaf<'_> {
    pub(crate) fn restrict_region(&mut self, requested: Option<(Value, Value)>) -> Out {
        let index = self.vm.buffer_index().map_err(Fault::Error)?;
        let (bounds, pop) = match requested {
            Some((start, end)) => {
                let bounds = self.vm.narrow_bounds(index, self.fix_position(start)?, self.fix_position(end)?)
                    .map_err(Fault::Error)?.ok_or_else(|| Fault::Range(start, end))?;
                (bounds, false)
            }
            None => self.vm.widen_bounds(index).map_err(Fault::Error)?,
        };
        let text = self.vm.text_at(index).map_err(Fault::Error)?;
        if !pop && text.accessible() == bounds && (bounds.start..=bounds.end).contains(&text.point()) {
            return Ok(Value::NIL);
        }
        self.vm.claim_write(index, "restriction")?;
        self.vm.apply_restriction(index, bounds, pop).map_err(Fault::Error)?;
        self.vm.display_state.version += 1;
        Ok(Value::NIL)
    }

    /// The outermost bounds a first labeled restriction would keep: buffer
    /// INDEX's now, or nil when it is in one already.
    pub(crate) fn labeled_outermost(&mut self) -> Out {
        let index = self.vm.buffer_index().map_err(Fault::Error)?;
        self.vm.claim_write(index, "restriction")?;
        if self.vm.labeled_restrictions(index) != Value::NIL { return Ok(Value::NIL); }
        self.vm.labeled_entry(index, Value::NIL).map_err(Fault::Error)
    }

    /// `labeled_restrictions_push`: LABEL over the current buffer's bounds,
    /// above OUTERMOST when that is the first.
    pub(crate) fn push_labeled(&mut self, label: Value, outermost: Value) -> std::result::Result<(), Fault> {
        let index = self.vm.buffer_index().map_err(Fault::Error)?;
        let mut list = self.vm.labeled_restrictions(index);
        if list == Value::NIL && outermost != Value::NIL { list = self.vm.list_value(&[outermost]); }
        let entry = self.vm.labeled_entry(index, label).map_err(Fault::Error)?;
        let list = self.vm.alloc_cons(entry, list);
        self.vm.set_labeled_restrictions(index, list);
        Ok(())
    }

    /// The first half of `Finternal__labeled_widen`: drop the innermost labeled
    /// restriction when it is LABEL's.
    pub(crate) fn pop_labeled_if(&mut self, label: Value) -> std::result::Result<(), Fault> {
        let index = self.vm.buffer_index().map_err(Fault::Error)?;
        match self.vm.innermost_labeled(index).map_err(Fault::Error)? {
            Some((Some(innermost), ..)) if innermost == label => {
                self.vm.claim_write(index, "restriction")?;
                self.vm.pop_labeled(index).map_err(Fault::Error)
            }
            _ => Ok(()),
        }
    }

    /// `labeled_restrictions_remove_in_current_buffer`.
    pub(crate) fn drop_labeled(&mut self) -> std::result::Result<(), Fault> {
        let index = self.vm.buffer_index().map_err(Fault::Error)?;
        self.vm.set_labeled_restrictions(index, Value::NIL);
        Ok(())
    }
}
