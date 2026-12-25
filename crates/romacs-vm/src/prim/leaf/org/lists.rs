//! Plain-list and item nodes at point, with the `:structure` they share.
#![forbid(unsafe_code)]

use std::ops::Range;

use super::ast::elem_parray;
use super::syms::{OrgSyms, SLOT_MODE, SLOT_SECONDARY, SLOT_STRUCTURE, SliceView};
use super::{POLL_STRIDE, R};
use crate::Value;
use crate::buffer::bulk_runs::ByteCharMapper;
use crate::org::elements::{Element, ElementKind, ListKind};
use crate::org::list_rows::{ListRow, ListRows, checkbox_state};
use crate::prim::{Fault, Leaf};

/// The last `:structure` built for an answer, with the rows it was built from.
pub(super) type SharedStructure = Option<(ListRows, Value)>;

impl Leaf<'_> {
    /// Build the node of a list or item.  Those on the same rows get the same
    /// `:structure`, which no other answer does.
    pub(super) fn org_build_list_node(
        &mut self,
        view: SliceView<'_>,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        elem: &Element,
        parent: Value,
        shared: &mut SharedStructure,
    ) -> R<Option<Value>> {
        let (ElementKind::PlainList { rows, .. } | ElementKind::Item { rows, .. }) = &elem.kind else {
            return Ok(None);
        };
        if !elem.affiliated.is_empty() {
            return Ok(None);
        }
        let structure = match shared {
            Some((of, structure)) if of.is_same(rows) => *structure,
            _ => {
                let structure = self.org_list_structure(view, mapper, rows)?;
                *shared = Some((rows.clone(), structure));
                structure
            }
        };
        let mut p = elem_parray(mapper, syms, elem, parent)?;
        p[SLOT_STRUCTURE] = structure;
        if let ElementKind::Item { index, pre_blank, .. } = elem.kind {
            let (item, k_tag) = (self.intern("item"), self.intern(":tag"));
            (p[SLOT_MODE], p[SLOT_SECONDARY]) = (item, self.cons(k_tag, Value::NIL));
            let Some(properties) = self.org_item_properties(view, &rows[index])? else {
                return Ok(None);
            };
            let [bullet, checkbox, counter, tag] = properties;
            let pre_blank = (syms.k_pre_blank, integer(pre_blank)?);
            let extra = [bullet, checkbox, counter, tag, pre_blank];
            return Ok(Some(self.org_make_node(syms, item, p, &extra, Value::NIL)));
        }
        let kind = match elem.kind {
            ElementKind::PlainList { kind: ListKind::Ordered, .. } => "ordered",
            ElementKind::PlainList { kind: ListKind::Descriptive, .. } => "descriptive",
            _ => "unordered",
        };
        let (kind, list) = (self.intern(kind), self.intern("plain-list"));
        Ok(Some(self.org_make_node(syms, list, p, &[(syms.k_type, kind)], Value::NIL)))
    }

    fn org_item_properties(&mut self, view: SliceView<'_>, row: &ListRow) -> R<Option<[(Value, Value); 4]>> {
        let state = row.checkbox.as_ref().and_then(|range| checkbox_state(view.sub(range)));
        let checkbox = state.map_or(Value::NIL, |state| self.intern(state));
        let counter = match row.counter.as_ref().map(|range| view.sub(range)) {
            Some([letter]) if letter.is_ascii_alphabetic() => integer(usize::from(letter.to_ascii_uppercase() - 64))?,
            // Lisp reads what only a bignum holds.
            Some(digits) if digits.len() > 18 => return Ok(None),
            Some(digits) => integer(digits.iter().fold(0, |n, digit| n * 10 + usize::from(digit - b'0')))?,
            None => Value::NIL,
        };
        let bullet = self.org_row_string(view, Some(&row.bullet));
        let tag = self.org_row_string(view, row.tag.as_ref());
        Ok(Some([
            (self.intern(":bullet"), bullet),
            (self.intern(":checkbox"), checkbox),
            (self.intern(":counter"), counter),
            (self.intern(":tag"), tag),
        ]))
    }

    /// Build `((BEGIN INDENTATION BULLET COUNTER CHECKBOX TAG END) ...)`.
    fn org_list_structure(&mut self, view: SliceView<'_>, mapper: &mut ByteCharMapper<'_>, rows: &[ListRow]) -> R<Value> {
        let mut places = Vec::with_capacity(rows.len());
        for (at, row) in rows.iter().enumerate() {
            if at % POLL_STRIDE == 0 {
                self.vm.native_poll()?;
            }
            let (begin, end) = (mapper.char_of_byte(row.begin), mapper.char_of_byte(row.end));
            places.push((Value::integer(begin).map_err(Fault::Error)?, Value::integer(end).map_err(Fault::Error)?));
        }
        let mut structure = Value::NIL;
        for (at, (row, (begin, end))) in rows.iter().zip(places).enumerate().rev() {
            if at % POLL_STRIDE == 0 {
                self.vm.native_poll()?;
            }
            let fields = [
                begin,
                integer(row.column)?,
                self.org_row_string(view, Some(&row.bullet)),
                self.org_row_string(view, row.counter.as_ref()),
                self.org_row_string(view, row.checkbox.as_ref()),
                self.org_row_string(view, row.tag.as_ref()),
                end,
            ];
            let entry = fields.into_iter().rev().fold(Value::NIL, |tail, field| self.cons(field, tail));
            structure = self.cons(entry, structure);
        }
        Ok(structure)
    }

    fn org_row_string(&mut self, view: SliceView<'_>, range: Option<&Range<usize>>) -> Value {
        range.map_or(Value::NIL, |range| self.make_string(view.sub(range).to_vec(), true))
    }
}

fn integer(n: usize) -> R<Value> {
    Value::integer(i64::try_from(n).unwrap_or(i64::MAX)).map_err(Fault::Error)
}
