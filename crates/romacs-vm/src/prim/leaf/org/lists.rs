//! Plain-list and item nodes, with the `:structure` they share.
#![forbid(unsafe_code)]

use std::ops::Range;
use std::rc::Rc;

use super::ast::elem_parray;
use super::syms::{OrgSyms, SLOT_MODE, SLOT_SECONDARY, SLOT_STRUCTURE, SliceView};
use super::{POLL_STRIDE, R};
use crate::Value;
use crate::buffer::bulk_runs::ByteCharMapper;
use crate::org::elements::{Element, ElementKind, ListKind};
use crate::org::list_rows::{ListRow, ListRows, checkbox_state};
use crate::prim::{Fault, Leaf};

/// The Lisp `:structure` of the list on `rows`, and the tag in each row of it.
pub(super) struct ListStructure {
    rows: ListRows,
    value: Value,
    tags: Vec<Value>,
}

/// The structure around an element: what a list or item right there shares.
pub(super) type SharedStructure = Option<Rc<ListStructure>>;

impl Leaf<'_> {
    /// Build the node of a list or item.  It takes the `:structure` in `shared`
    /// if that is on its rows, else it leaves its own there.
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
        let structure = match shared {
            Some(structure) if structure.rows.is_same(rows) => structure.clone(),
            _ => shared.insert(Rc::new(self.org_list_structure(view, mapper, rows)?)).clone(),
        };
        let mut p = elem_parray(mapper, syms, elem, parent)?;
        p[SLOT_STRUCTURE] = structure.value;
        if let ElementKind::Item { index, pre_blank, .. } = elem.kind {
            (p[SLOT_MODE], p[SLOT_SECONDARY]) = (syms.list.item, self.cons(syms.list.tag, Value::NIL));
            let Some([bullet, checkbox, counter]) = self.org_item_properties(view, syms, &rows[index])? else {
                return Ok(None);
            };
            let (tag, pre_blank) = ((syms.list.tag, structure.tags[index]), (syms.k_pre_blank, integer(pre_blank)?));
            let extra = [bullet, checkbox, counter, tag, pre_blank];
            return Ok(Some(self.org_make_node(syms, syms.list.item, p, &extra, Value::NIL)));
        }
        let kind = match elem.kind {
            ElementKind::PlainList { kind: ListKind::Ordered, .. } => "ordered",
            ElementKind::PlainList { kind: ListKind::Descriptive, .. } => "descriptive",
            _ => "unordered",
        };
        let kind = self.intern(kind);
        Ok(Some(self.org_make_node(syms, syms.list.plain_list, p, &[(syms.k_type, kind)], Value::NIL)))
    }

    fn org_item_properties(
        &mut self,
        view: SliceView<'_>,
        syms: &OrgSyms,
        row: &ListRow,
    ) -> R<Option<[(Value, Value); 3]>> {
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
        Ok(Some([(syms.list.bullet, bullet), (syms.list.checkbox, checkbox), (syms.list.counter, counter)]))
    }

    /// Build `((BEGIN INDENTATION BULLET COUNTER CHECKBOX TAG END) ...)`.
    fn org_list_structure(&mut self, view: SliceView<'_>, mapper: &mut ByteCharMapper<'_>, rows: &ListRows) -> R<ListStructure> {
        let mut places = Vec::with_capacity(rows.len());
        for (at, row) in rows.iter().enumerate() {
            if at % POLL_STRIDE == 0 {
                self.vm.native_poll()?;
            }
            let (begin, end) = (mapper.char_of_byte(row.begin), mapper.char_of_byte(row.end));
            places.push((Value::integer(begin).map_err(Fault::Error)?, Value::integer(end).map_err(Fault::Error)?));
        }
        let (mut value, mut tags) = (Value::NIL, vec![Value::NIL; rows.len()]);
        for (at, (row, (begin, end))) in rows.iter().zip(places).enumerate().rev() {
            if at % POLL_STRIDE == 0 {
                self.vm.native_poll()?;
            }
            tags[at] = self.org_row_string(view, row.tag.as_ref());
            let fields = [
                begin,
                integer(row.column)?,
                self.org_row_string(view, Some(&row.bullet)),
                self.org_row_string(view, row.counter.as_ref()),
                self.org_row_string(view, row.checkbox.as_ref()),
                tags[at],
                end,
            ];
            let entry = fields.into_iter().rev().fold(Value::NIL, |tail, field| self.cons(field, tail));
            value = self.cons(entry, value);
        }
        Ok(ListStructure { rows: rows.clone(), value, tags })
    }

    fn org_row_string(&mut self, view: SliceView<'_>, range: Option<&Range<usize>>) -> Value {
        range.map_or(Value::NIL, |range| self.make_string(view.sub(range).to_vec(), true))
    }
}

fn integer(n: usize) -> R<Value> {
    Value::integer(i64::try_from(n).unwrap_or(i64::MAX)).map_err(Fault::Error)
}
