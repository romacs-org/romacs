//! Live overlay ranges, index membership, precedence and property lookup.
use super::{OVERLAY_ORIGIN, overlay_mask::overlay_prop_mask};
use crate::{
    Result, Value, Vm, annotations,
    annotations::{AnnotatedBuffer, Overlay},
    coordinates::{ByteOffset, CharOffset},
    data::Object,
    overlay_order::SortItem,
};
use romacs_store::{Bias, Dir, overlays::OverlayId};
use std::ops::Range;

pub(super) enum Query {
    At(usize),
    In(Range<usize>),
    IncludingEnd(Range<usize>),
}

impl AnnotatedBuffer {
    /// Resolve the tree's ids in this buffer's overlay table. Callers
    /// that already have checked byte offsets need no character conversion.
    pub(super) fn visit_owned(
        &self, query: Query, visit: impl FnMut(Value, Range<usize>) -> Result<()>,
    ) -> Result<()> {
        self.visit_owned_masked(query, u64::MAX, visit)
    }

    pub(super) fn visit_owned_masked(
        &self, query: Query, mask: u64, mut visit: impl FnMut(Value, Range<usize>) -> Result<()>,
    ) -> Result<()> {
        let (beg, end, point, include_end) = match query {
            Query::At(at) => (at, at, true, false),
            Query::In(r) => (r.start, r.end, false, r.end == self.len_bytes()),
            Query::IncludingEnd(r) => (r.start, r.end, false, true),
        };
        let mut result = Ok(());
        self.store().overlays().visit_in_masked(
            self.overlay_owner, beg, end, point, include_end, mask,
            &mut |id, start, end| {
                if result.is_ok() && let Some(&v) = self.overlay_values.get(&id) {
                    result = visit(v, start..end);
                }
            },
        );
        result
    }

    pub(super) fn matching_overlays_masked(&self, query: Query, mask: u64) -> Result<Vec<Value>> {
        let mut found = Vec::new();
        self.visit_owned_masked(query, mask, |v, _| { found.push(v); Ok(()) })?;
        Ok(found)
    }

    /// Visit the overlays MASK admits that meet RANGE, or with POINT cover
    /// its start, in this text's own bytes.
    pub(crate) fn visit_overlay_bytes_masked(
        &self, range: Range<ByteOffset>, point: bool, mask: u64, mut visitor: impl FnMut(Value, Range<ByteOffset>) -> Result<()>,
    ) -> Result<()> {
        if range.start > range.end { return Err("invalid range".into()); }
        self.char_of_byte(range.start)?;
        self.char_of_byte(range.end)?;
        let query = if point { Query::At(range.start.0) } else { Query::In(range.start.0..range.end.0) };
        self.visit_owned_masked(query, mask, |value, span| {
            visitor(value, ByteOffset(span.start)..ByteOffset(span.end))
        })
    }

    fn add_overlay(
        &mut self, id: romacs_store::AnchorId, overlay: Value, range: Range<usize>, bias: (Bias, Bias), mask: u64,
    ) -> Result<()> {
        let owner = self.overlay_owner;
        self.store_mut().make_overlay_masked(id, range, bias.0 == Bias::Right, bias.1 == Bias::Right, owner, mask)
            .map_err(|_| "position out of range".to_owned())?;
        self.overlay_values.insert(id, overlay);
        Ok(())
    }

    /// Empty this buffer's overlay index; the overlays it held, in no order.
    pub(crate) fn take_overlays(&mut self) -> Vec<Value> {
        let owner = self.overlay_owner;
        let _ = crate::text::apply_store_overlay(
            self.store_mut(),
            romacs_store::AnchorId { origin: OVERLAY_ORIGIN, serial: 0 },
            romacs_store::OverlayEdit::ClearOwner(owner),
        );
        std::mem::take(&mut self.overlay_values).into_values().collect()
    }
}

impl Overlay {
    pub(super) fn own(&self, key: Value) -> Value {
        self.properties.iter().find(|(k, _)| *k == key).map_or(Value::NIL, |&(_, value)| value)
    }

    pub(super) fn put(&mut self, key: Value, value: Value) {
        if let Some((_, v)) = self.properties.iter_mut().find(|(k, _)| *k == key) {
            *v = value;
        } else {
            self.properties.push((key, value));
        }
    }

    pub(super) fn covers_insertion(&self, span: &Range<usize>, at: usize) -> bool {
        span.start <= at && at <= span.end
            && !(span.start == at && self.front == Bias::Right)
            && !(span.end == at && self.rear != Bias::Right)
    }
}

impl Vm {
    /// Use the bounds already supplied by an overlay-tree visit.
    pub(crate) fn overlay_item_in(&self, overlay: Value, start: usize, end: usize) -> Result<SortItem> {
        let priority = match self.names.get("priority") {
            Some(&slot) => self.overlay_get(overlay, Value::reference(slot + 1, 7))?,
            None => Value::NIL,
        };
        let (priority, secondary) = self.sort_priority(priority);
        Ok(SortItem { overlay, start, end, priority, secondary, inserted: self.overlay(overlay)?.inserted })
    }

    /// An overlay's `priority` PRIORITY as it sorts: (PRIMARY . SECONDARY),
    /// or a number with no secondary.
    pub(crate) fn sort_priority(&self, priority: Value) -> (i64, i64) {
        let fixnum = |v: Value| v.integer_value().unwrap_or(0);
        match self.cons_pair(priority) {
            Ok((primary, secondary)) => (fixnum(primary), fixnum(secondary)),
            Err(_) => (fixnum(priority), 0),
        }
    }

    /// Visit covering overlays without allocating a result list or Lisp conses.
    /// Positions and emitted ranges are zero-based byte boundaries of the
    /// text display reads (`Projection`).
    /// Identities must be rooted/re-written across collection like other Values.
    pub(crate) fn visit_overlays_at(
        &self,
        buffer: Value,
        position: ByteOffset,
        visitor: impl FnMut(Value, std::ops::Range<ByteOffset>),
    ) -> Result<()> {
        self.visit_shown_overlays(buffer, position..position, true, u64::MAX, visitor)
    }

    /// Visit intersecting overlays, including empty overlays in the half-open range.
    /// Empty overlays at buffer end are included when the query ends there.
    /// An empty query excludes non-empty overlays starting at that boundary.
    /// Traversal order is unspecified; the visitor cannot mutate or collect this VM.
    pub(crate) fn visit_overlays_in(
        &self,
        buffer: Value,
        range: std::ops::Range<ByteOffset>,
        visitor: impl FnMut(Value, std::ops::Range<ByteOffset>),
    ) -> Result<()> {
        self.visit_overlays_in_masked(buffer, range, u64::MAX, visitor)
    }

    /// Masked [`visit_overlays_in`]: skips overlay subtrees whose conservative
    /// `subtree_prop_mask & mask == 0` (`u64::MAX` = unmasked).
    pub(crate) fn visit_overlays_in_masked(
        &self,
        buffer: Value,
        range: std::ops::Range<ByteOffset>,
        mask: u64,
        visitor: impl FnMut(Value, std::ops::Range<ByteOffset>),
    ) -> Result<()> {
        self.visit_shown_overlays(buffer, range, false, mask, visitor)
    }

    fn visit_shown_overlays(
        &self, buffer: Value, range: Range<ByteOffset>, point: bool, mask: u64, mut visitor: impl FnMut(Value, Range<ByteOffset>),
    ) -> Result<()> {
        let (text, projection) = (self.annotated(buffer)?, self.projection(buffer));
        let range = projection.own(range.start)?..projection.own(range.end)?;
        text.visit_overlay_bytes_masked(range, point, mask, |value, span| {
            visitor(value, projection.shown(span.start)?..projection.shown(span.end)?);
            Ok(())
        })
    }

    /// Next overlay endpoint strictly after a checked byte boundary of the
    /// text display reads, or buffer end.
    /// This uses start- and end-ordered indexes, not an overlapping-identity scan.
    pub(crate) fn next_overlay_change_byte(
        &self,
        buffer: Value,
        position: ByteOffset,
    ) -> Result<ByteOffset> {
        let (b, projection) = (self.annotated(buffer)?, self.projection(buffer));
        let position = projection.own(position)?;
        b.char_of_byte(position)?;
        projection.shown(b.overlay_boundary(Dir::Forward, position, ByteOffset(b.len_bytes())))
    }

    pub(super) fn annotated(&self, buffer: Value) -> Result<&annotations::AnnotatedBuffer> {
        self.overlay_store(buffer).ok_or_else(|| "text buffer required".into())
    }

    /// What holds BUFFER's overlays, in its own bytes: every buffer has one,
    /// so it says nothing of the buffer's kind or of what a window shows.
    pub(crate) fn overlay_store(&self, buffer: Value) -> Option<&annotations::AnnotatedBuffer> {
        match self.object_if(buffer)? {
            Object::Buffer(b) => Some(b),
            Object::ByteBuffer(b) => Some(b),
            _ => None,
        }
    }

    pub(crate) fn overlay_store_mut(&mut self, buffer: Value) -> Result<&mut annotations::AnnotatedBuffer> {
        let i = buffer.index(0)?.checked_sub(1).ok_or("buffer required")?;
        match self.objects.get_entry_mut(i) {
            Some(Object::Buffer(b)) => Ok(b),
            Some(Object::ByteBuffer(b)) => Ok(b),
            _ => Err("text buffer required".into()),
        }
    }

    /// Where overlay ID of BUFFER lies: its store, or the text held aside
    /// while insert-file-contents decides a coding (`ByteBuffer::held`).
    fn overlay_holder(&self, buffer: Value, id: OverlayId) -> Result<&AnnotatedBuffer> {
        self.held_text(buffer)
            .filter(|held| held.overlay_values.contains_key(&id))
            .map_or_else(|| self.annotated(buffer), Ok)
    }

    fn held_text(&self, buffer: Value) -> Option<&AnnotatedBuffer> {
        match self.object_if(buffer)? {
            Object::ByteBuffer(b) => b.held.as_deref(),
            _ => None,
        }
    }

    pub(super) fn overlay_holder_mut(&mut self, buffer: Value, id: OverlayId) -> Result<&mut AnnotatedBuffer> {
        match self.object_mut(buffer)? {
            Object::Buffer(b) => Ok(b),
            Object::ByteBuffer(b) => {
                let in_held = b.held.as_ref().is_some_and(|held| held.overlay_values.contains_key(&id));
                if in_held {
                    b.held.as_deref_mut().ok_or_else(|| "text buffer required".into())
                } else {
                    Ok(b)
                }
            }
            _ => Err("text buffer required".into()),
        }
    }

    /// `buffer_position`, with every bignum clipped to an end under CLIP.
    pub(super) fn overlay_position(&self, buffer: Value, v: Value, clip: bool) -> Result<usize> {
        if clip && let Some(Object::Bignum(n)) = self.object_if(v) {
            return if n.sign() == num_bigint::Sign::Minus {
                Ok(0)
            } else {
                Ok(self.annotated(buffer)?.len_bytes())
            };
        }
        self.buffer_position(buffer, v, clip)
    }

    /// Every overlay of BUFFER with its ends in BUFFER's own bytes, in no order.
    pub(crate) fn overlay_ends(&self, buffer: Value) -> Result<Vec<(Value, usize, usize)>> {
        let Some(t) = self.overlay_store(buffer) else { return Ok(vec![]) };
        let mut out = Vec::with_capacity(t.overlay_values.len());
        for (&id, &v) in &t.overlay_values {
            let r = t.store().overlays().range(id).ok_or("overlay without a buffer")?;
            out.push((v, r.start, r.end));
        }
        Ok(out)
    }

    /// OVERLAYS, as `overlay_ends` gave them, into BUFFER's store: the text
    /// that held them was replaced. They enter in their insertion order, as
    /// the store meets equal starts by it, and later ones come after them all.
    pub(crate) fn adopt_overlays(&mut self, buffer: Value, mut overlays: Vec<(Value, usize, usize)>) -> Result<()> {
        if overlays.is_empty() { return Ok(()); }
        overlays.sort_by_key(|&(v, ..)| self.overlay(v).map_or(0, |o| o.inserted));
        for (v, start, end) in overlays {
            let o = self.overlay(v)?;
            let (bias, inserted) = ((o.front, o.rear), o.inserted);
            let mask = overlay_prop_mask(&o.properties);
            let id = self.anchor_ids.allocate(OVERLAY_ORIGIN);
            let target = self.overlay_store_mut(buffer)?;
            target.add_overlay(id, v, start..end, bias, mask)?;
            target.overlay_insertions = target.overlay_insertions.max(inserted);
            let Object::Overlay(o) = self.object_mut(v)? else { unreachable!() };
            o.id = Some(id);
        }
        self.overlay_buffer_changed(buffer);
        Ok(())
    }

    /// The coding decision left BUFFER unibyte for good: the overlays HELD
    /// aside, all at BEG, and those made since are one buffer's again. The
    /// older must enter first, so all are made anew.
    pub(crate) fn rejoin_held_overlays(&mut self, buffer: Value, held: Vec<Value>) -> Result<()> {
        if held.is_empty() { return Ok(()); }
        let mut overlays = self.overlay_ends(buffer)?;
        overlays.extend(held.into_iter().map(|v| (v, 0, 0)));
        self.overlay_store_mut(buffer)?.take_overlays();
        self.adopt_overlays(buffer, overlays)
    }

    pub(crate) fn overlay(&self, v: Value) -> Result<&Overlay> {
        match self.object(v)? {
            Object::Overlay(o) => Ok(o),
            _ => Err("overlay required".into()),
        }
    }

    pub(super) fn current_annotation_buffer(&mut self) -> Result<Value> {
        self.buffer_index()?;
        let v = self.buffer_cell();
        self.annotated(v)?;
        Ok(v)
    }

    /// buffer.c `Foverlays_in` asks its overlay tree with BEG and END as
    /// given, so positions outside BUFFER find what the walk from BEG finds:
    /// nothing from past Z or up to before BEG, everything to Z from past Z,
    /// and from before BEG what BEG finds but an empty overlay there when END
    /// is at it. The positions to ask within the buffer, or None for nothing.
    pub(super) fn overlays_in_bounds(&self, buffer: Value, beg: Value, end: Value) -> Result<Option<(Value, Value)>> {
        let (s, e) = (self.scalar_position(beg)?, self.scalar_position(end)?);
        let z = CharOffset(self.annotated(buffer)?.len_chars()).position();
        if s > e || (s >= 1 && e <= z) { return Ok(Some((beg, end))); }
        if s > z || e < 1 || (e == 1 && z > 1) { return Ok(None); }
        Ok(Some((Value::integer(s.max(1))?, Value::integer(e.min(z))?)))
    }

    /// OVERLAY changed what the windows on its buffer may show (GNU's
    /// `modify_overlay`, buffer.c): that buffer's overlay revision takes a
    /// value no buffer's has had. An overlay in no buffer shows nothing,
    /// and one with no property decides nothing (`OverlayCursor::new`).
    pub(crate) fn overlay_changed(&mut self, overlay: Value) -> Result<()> {
        let o = self.overlay(overlay)?;
        if o.buffer != Value::NIL && !o.properties.is_empty() { self.overlay_buffer_changed(o.buffer); }
        Ok(())
    }

    pub(crate) fn overlay_buffer_changed(&mut self, buffer: Value) {
        self.display_state.overlays += 1;
        let revision = self.display_state.overlays;
        if let Ok(store) = self.overlay_store_mut(buffer) { store.overlay_revision = revision; }
    }

    pub(crate) fn overlay_range(&self, v: Value) -> Result<Option<(usize, usize)>> {
        let o = self.overlay(v)?;
        let Some(id) = o.id else {
            return Ok(None);
        };
        let r = self
            .overlay_holder(o.buffer, id)?
            .store()
            .overlays()
            .range(id)
            .ok_or("invalid overlay anchor")?;
        Ok(Some((r.start, r.end)))
    }

    pub(crate) fn delete_overlay_object(&mut self, v: Value) -> Result<()> {
        self.overlay_changed(v)?;
        let o = self.overlay(v)?;
        let (buffer, id) = (o.buffer, o.id);
        if buffer != Value::NIL && let Some(id) = id {
            let b = self.overlay_holder_mut(buffer, id)?;
            b.overlay_values.remove(&id);
            let _ = crate::text::apply_store_overlay(
                b.store_mut(),
                id,
                romacs_store::OverlayEdit::Delete,
            );
        }
        self.detach_overlay_handle(v)
    }

    fn detach_overlay_handle(&mut self, v: Value) -> Result<()> {
        let Object::Overlay(o) = self.object_mut(v)? else {
            unreachable!()
        };
        o.buffer = Value::NIL;
        o.id = None;
        Ok(())
    }

    /// Detach every overlay of BUFFER, those held aside (`overlay_holder`) too.
    pub(crate) fn clear_overlay_index(&mut self, buffer: Value) -> Result<()> {
        let mut texts = self.overlay_store(buffer).into_iter().chain(self.held_text(buffer));
        if texts.all(|text| text.overlay_values.is_empty()) { return Ok(()); }
        let mut values = self.overlay_store_mut(buffer)?.take_overlays();
        if let Object::ByteBuffer(b) = self.object_mut(buffer)? && let Some(held) = &mut b.held {
            values.extend(held.take_overlays());
        }
        self.overlay_buffer_changed(buffer);
        // The detached overlay objects keep their Lisp properties.
        for v in values {
            self.detach_overlay_handle(v)?;
        }
        Ok(())
    }

    pub(super) fn move_overlay_object(
        &mut self,
        v: Value,
        a: Value,
        b: Value,
        buffer: Value,
    ) -> Result<Value> {
        let source = self.overlay(v)?;
        let decorated = !source.properties.is_empty();
        // One held aside (`overlay_holder`) enters the active text anew.
        let here = source.id.is_some_and(|id| self.overlay_store(buffer).is_some_and(|b| b.overlay_values.contains_key(&id)));
        self.require_live_buffer(buffer)?;
        for bound in [a, b] {
            if matches!(self.object_if(bound), Some(Object::Marker(m)) if m.buffer != buffer) {
                return Err("Marker points into wrong buffer".into());
            }
        }
        let mut start = self.overlay_position(buffer, a, true)?;
        let mut end = self.overlay_position(buffer, b, true)?;
        if start > end {
            std::mem::swap(&mut start, &mut end);
        }
        let old = if here { self.overlay_range(v)? } else { None };
        if old != Some((start, end)) {
            if here {
                self.relocate_overlay(v, buffer, start, end)?;
            } else {
                self.attach_overlay(v, buffer, start, end)?;
            }
            // GNU reinserts a node when its start moves.
            if old.is_none_or(|(old_start, _)| old_start != start) {
                self.note_overlay_insertion(buffer, v)?;
            }
        }
        self.overlay_changed(v)?;
        if decorated && start == end {
            let evaporate = self.intern("evaporate");
            if self.overlay_get(v, evaporate)? != Value::NIL {
                self.delete_overlay_object(v)?;
            }
        }
        Ok(v)
    }

    fn relocate_overlay(&mut self, v: Value, buffer: Value, start: usize, end: usize) -> Result<()> {
        let id = self.overlay(v)?.id.ok_or("invalid overlay anchor")?;
        let target = self.overlay_store_mut(buffer)?;
        crate::text::apply_store_overlay(
            target.store_mut(),
            id,
            romacs_store::OverlayEdit::Move { range: start..end },
        )?;
        Ok(())
    }

    pub(crate) fn attach_overlay(&mut self, v: Value, buffer: Value, start: usize, end: usize) -> Result<()> {
        let o = self.overlay(v)?;
        let bias = (o.front, o.rear);
        let mask = overlay_prop_mask(&o.properties);
        self.delete_overlay_object(v)?;
        let id = self.anchor_ids.allocate(OVERLAY_ORIGIN);
        self.overlay_store_mut(buffer)?.add_overlay(id, v, start..end, bias, mask)?;
        let Object::Overlay(o) = self.object_mut(v)? else {
            unreachable!()
        };
        o.buffer = buffer;
        o.id = Some(id);
        self.note_referrer(buffer, v.index(0)? - 1);
        Ok(())
    }

    /// Count OVERLAY as BUFFER's latest insertion into its overlay tree.
    pub(crate) fn note_overlay_insertion(&mut self, buffer: Value, overlay: Value) -> Result<()> {
        let target = self.overlay_store_mut(buffer)?;
        target.overlay_insertions += 1;
        let count = target.overlay_insertions;
        let Object::Overlay(o) = self.object_mut(overlay)? else { return Err("overlay required".into()) };
        o.inserted = count;
        Ok(())
    }

    /// Check overlays left zero-sized by a deletion on BUFFER's text (including
    /// indirect buffers sharing it) and delete those whose effective `evaporate`
    /// property (direct or via `category`) is non-nil, matching GNU buffer.c
    /// `adjust_overlays_for_delete_in_buffer`.
    pub(crate) fn evaporate_overlays(
        &mut self,
        buffer: Value,
        ids: &[OverlayId],
    ) -> Result<()> {
        if ids.is_empty() { return Ok(()); }
        let one = [buffer.object_index()?];
        let shared = self.text_family(one[0]);
        let family: &[usize] = if shared.is_empty() { &one } else { &shared };
        let mut candidates = Vec::with_capacity(ids.len());
        for &member in family {
            let member_val = Value::reference(member + 1, 0);
            let Some(b) = self.overlay_store(member_val) else { continue };
            for &id in ids {
                if let Some(&v) = b.overlay_values.get(&id) {
                    candidates.push(v);
                }
            }
        }
        if candidates.is_empty() { return Ok(()); }
        let evaporate = self.intern("evaporate");
        for v in candidates {
            if self.overlay_get(v, evaporate)? != Value::NIL {
                self.delete_overlay_object(v)?;
            }
        }
        Ok(())
    }

    /// buffer.c `Foverlay_get`: intervals.c `lookup_char_property` on OVERLAY's
    /// plist with TEXTPROP false. PROP's own entry, else the last `category`
    /// symbol's PROP, else the first non-nil `char-property-alias-alist`
    /// alternative; never `default-text-properties`.
    pub(crate) fn overlay_get(&self, overlay: Value, prop: Value) -> Result<Value> {
        let o = self.overlay(overlay)?;
        if o.properties.is_empty() { return Ok(Value::NIL); }
        let category = crate::properties::Key::CATEGORY.symbol();
        let mut fallback = Value::NIL;
        for &(key, value) in &o.properties {
            if key == prop { return Ok(value); }
            if key == category && (value == Value::NIL || value == Value::TRUE || value.index(7).is_ok()) {
                fallback = self.symbol_property(value, prop)?;
            }
        }
        if fallback != Value::NIL { return Ok(fallback); }
        let aliases = self.alias_tail_for_prop(prop)?;
        Ok(self.visit_alias_list(aliases, |alias| {
            let value = o.own(alias);
            (value != Value::NIL).then_some(value)
        })?.unwrap_or(Value::NIL))
    }

    pub(crate) fn overlay_property(&self, v: Value, key: Value) -> Result<Value> {
        Ok(self.overlay(v)?.own(key))
    }

    /// The display ignores an overlay whose `window` property names
    /// another window (xdisp.c `load_overlay_strings`).
    pub(crate) fn overlay_applies_to(&self, overlay: Value, window: Value) -> bool {
        let named = self.names.get("window")
            .map_or(Ok(Value::NIL), |&slot| self.overlay_get(overlay, Value::reference(slot + 1, 7)))
            .unwrap_or(Value::NIL);
        !matches!(self.object_if(named), Some(Object::Window(_))) || named == window
    }

    /// An overlay's start and end as character positions, if it is live.
    pub(crate) fn overlay_positions(&self, overlay: Value) -> Result<Option<(i64, i64)>> {
        let Some((start, end)) = self.overlay_range(overlay)? else { return Ok(None) };
        let text = self.annotated(self.overlay(overlay)?.buffer)?;
        let position = |byte| text.char_of_byte(ByteOffset(byte)).map(CharOffset::position);
        Ok(Some((position(start)?, position(end)?)))
    }
}
