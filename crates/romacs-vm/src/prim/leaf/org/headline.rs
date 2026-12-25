//! The Org `headline` node: its place, robust bounds and what its line says,
//! or the deferred objects that have Lisp read the line.
#![forbid(unsafe_code)]

use super::syms::{
    OrgSyms, SLOT_BEGIN, SLOT_CONTENTS_BEGIN, SLOT_CONTENTS_END, SLOT_DEFERRED, SLOT_END, SLOT_GRANULARITY,
    SLOT_MODE, SLOT_PARENT, SLOT_POST_AFFILIATED, SLOT_POST_BLANK, SLOT_ROBUST_BEGIN, SLOT_ROBUST_END,
    SLOT_SECONDARY, SLOT_TRUE_LEVEL, STD_LEN, first_non_blank_in, sub_slice,
};
use super::{OrgPrimConfig, R, read_byte_slice};
use crate::buffer::bulk_runs::ByteCharMapper;
use crate::org::elements::{find_subslice, is_planning_line, line_bounds, parse_drawer_open};
use crate::org::headline::HeadlineData;
use crate::prim::{Fault, Leaf};
use crate::Value;

/// Inputs required to materialize a GNU Org `headline` AST node.
pub(super) struct HeadlineSpec<'a> {
    pub(super) hl: &'a HeadlineData,
    pub(super) line: &'a [u8],
    pub(super) peek: &'a [u8],
    pub(super) after_line: usize,
    pub(super) subtree_end: usize,
    pub(super) next_heading_beg: usize,
    pub(super) parent: Value,
    /// Its `:mode` and `:granularity`, both nil unless a whole parse read it.
    pub(super) mode: Value,
    pub(super) granularity: Value,
}

impl Leaf<'_> {
    /// Materialize a GNU Org `headline` node matching `org-element-headline-parser`.
    pub(super) fn org_build_headline_node(
        &mut self,
        text: &romacs_store::Text,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        cfg: &OrgPrimConfig,
        spec: &HeadlineSpec<'_>,
    ) -> R<Value> {
        let (parray, pre_blank) = self.org_headline_parray(text, mapper, syms, cfg, spec)?;
        let extra = self.org_headline_extra(syms, cfg, spec, pre_blank)?;
        Ok(self.org_make_node(syms, syms.headline, parray, &extra, Value::NIL))
    }

    fn org_headline_parray(
        &mut self,
        text: &romacs_store::Text,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        cfg: &OrgPrimConfig,
        spec: &HeadlineSpec<'_>,
    ) -> R<([Value; STD_LEN], usize)> {
        let (cb_byte, blanks) = headline_first_content(text, spec)?;
        let (pre_blank, post_blank) = if cb_byte.is_some() { (blanks, 0) } else { (0, blanks) };
        let beg_char = mapper.char_of_byte(spec.hl.stars.start);
        let end_char = mapper.char_of_byte(spec.subtree_end);
        let needs_deferred = cfg.keep_deferred || may_have_meta(spec, cb_byte);
        let cbc = cb_byte.map(|cb| mapper.char_of_byte(cb));
        let robust = cbc.and_then(|cbc| headline_robust(cbc, end_char, needs_deferred));
        let int = |at: Option<i64>| at.map_or(Ok(Value::NIL), Value::integer).map_err(Fault::Error);
        let beg_v = Value::integer(beg_char).map_err(Fault::Error)?;
        let mut p = Self::org_empty_parray(syms);
        p[SLOT_BEGIN] = beg_v;
        p[SLOT_POST_AFFILIATED] = beg_v;
        p[SLOT_CONTENTS_BEGIN] = int(cbc)?;
        p[SLOT_CONTENTS_END] = int(cbc.map(|_| end_char))?;
        p[SLOT_END] = Value::integer(end_char).map_err(Fault::Error)?;
        p[SLOT_POST_BLANK] = Value::integer(i64::try_from(post_blank).unwrap_or(0)).map_err(Fault::Error)?;
        p[SLOT_SECONDARY] = self.cons(syms.k_title, Value::NIL);
        p[SLOT_ROBUST_BEGIN] = int(robust.map(|r| r.0))?;
        p[SLOT_ROBUST_END] = int(robust.map(|r| r.1))?;
        p[SLOT_TRUE_LEVEL] = Value::integer(i64::from(spec.hl.level)).map_err(Fault::Error)?;
        p[SLOT_MODE] = spec.mode;
        p[SLOT_GRANULARITY] = spec.granularity;
        p[SLOT_DEFERRED] = if needs_deferred { cfg.headline_deferred } else { Value::NIL };
        p[SLOT_PARENT] = spec.parent;
        Ok((p, pre_blank))
    }

    /// The properties of a headline beyond the standard ones.
    fn org_headline_extra(
        &mut self,
        syms: &OrgSyms,
        cfg: &OrgPrimConfig,
        spec: &HeadlineSpec<'_>,
        pre_blank: usize,
    ) -> R<[(Value, Value); 11]> {
        let values = if defers_title(cfg, spec) {
            [cfg.title_deferred; 10]
        } else {
            self.org_title_values(syms, cfg, spec)?
        };
        let keys = syms.title_keys();
        let pre_v = Value::integer(i64::try_from(pre_blank).unwrap_or(0)).map_err(Fault::Error)?;
        Ok(std::array::from_fn(|i| if i < keys.len() { (keys[i], values[i]) } else { (syms.k_pre_blank, pre_v) }))
    }

    /// Leave what the line of the headline `node` says to Lisp.
    pub(super) fn org_defer_title(&mut self, syms: &OrgSyms, cfg: &OrgPrimConfig, node: Value) -> R<()> {
        if cfg.title_deferred != Value::NIL {
            for key in syms.title_keys() {
                self.org_set_plist_prop(node, key, cfg.title_deferred)?;
            }
        }
        Ok(())
    }

    /// The values of [`OrgSyms::title_keys`], with the title as plain text.
    fn org_title_values(&mut self, syms: &OrgSyms, cfg: &OrgPrimConfig, spec: &HeadlineSpec<'_>) -> R<[Value; 10]> {
        let hl = spec.hl;
        let base = hl.stars.start;
        let title_bytes = sub_slice(spec.line, base, &hl.title);
        let raw_val = self.make_string(title_bytes.to_vec(), true);
        let (todo_kw, todo_type) = match hl.todo {
            Some((ref r, is_done)) => (
                self.make_string(sub_slice(spec.line, base, r).to_vec(), true),
                if is_done { syms.sym_done } else { syms.sym_todo },
            ),
            None => (Value::NIL, Value::NIL),
        };
        let prio_val = match hl.priority {
            Some((_, ch)) => Value::integer(i64::from(ch)).map_err(Fault::Error)?,
            None => Value::NIL,
        };
        let mut archived = false;
        let mut tags_list = Value::NIL;
        for r in hl.tag_ranges.iter().rev() {
            let tb = sub_slice(spec.line, base, r);
            if tb == cfg.archive_tag.as_bytes() {
                archived = true;
            }
            let ts = self.make_string(tb.to_vec(), true);
            tags_list = self.cons(ts, tags_list);
        }
        let fn_sec = cfg.footnote_section.as_deref().is_some_and(|s| s.as_bytes() == title_bytes);
        let lvl_v = Value::integer(i64::from(hl.level)).map_err(Fault::Error)?;
        let as_bool = |yes: bool| if yes { Value::TRUE } else { Value::NIL };
        Ok([
            raw_val, raw_val, lvl_v, prio_val, tags_list, todo_kw, todo_type,
            as_bool(fn_sec), as_bool(archived), as_bool(hl.commented.is_some()),
        ])
    }
}

fn headline_first_content(text: &romacs_store::Text, spec: &HeadlineSpec<'_>) -> R<(Option<usize>, usize)> {
    let (cb, blanks) = first_non_blank_in(spec.peek, spec.after_line, spec.subtree_end);
    if cb.is_none() && spec.after_line + spec.peek.len() < spec.subtree_end {
        let next = spec.next_heading_beg.min(spec.subtree_end);
        let full = read_byte_slice(text, spec.after_line..next, None)?;
        let (cb, blanks) = first_non_blank_in(&full, spec.after_line, spec.subtree_end);
        // With nothing else before it, the first heading below opens the contents.
        return Ok((cb.or((next < spec.subtree_end).then_some(next)), blanks));
    }
    Ok((cb, blanks))
}

/// The robust bounds of a headline whose contents run from `begin` to `end`.
/// Lisp narrows them when it reads what is `deferred`, so a headline with
/// nothing deferred has them narrow from the start.
const fn headline_robust(begin: i64, end: i64, deferred: bool) -> Option<(i64, i64)> {
    let end = if deferred { end } else { end - 2 };
    if begin + 2 < end { Some((begin + 2, end)) } else { None }
}

/// Whether planning or a property drawer may stand right below the headline,
/// where Lisp sees them even past a narrowing, or open its contents at `cb`.
fn may_have_meta(spec: &HeadlineSpec<'_>, cb: Option<usize>) -> bool {
    peek_has_meta(spec.peek)
        || cb.is_some_and(|cb| {
            let first = spec.peek.get(cb - spec.after_line..).unwrap_or_default();
            let cut = spec.after_line + spec.peek.len() < spec.subtree_end && !first.contains(&b'\n');
            cut || peek_has_meta(first)
        })
}

/// Whether Lisp reads the headline's line: when asked to, and where the first
/// priority stands apart from its usual place.
pub(super) fn defers_title(cfg: &OrgPrimConfig, spec: &HeadlineSpec<'_>) -> bool {
    cfg.title_deferred != Value::NIL
        && (cfg.keep_deferred || (spec.hl.priority.is_none() && find_subslice(spec.line, b"[#").is_some()))
}

fn peek_has_meta(peek: &[u8]) -> bool {
    if peek.is_empty() {
        return false;
    }
    let (lend, _) = line_bounds(peek, 0);
    let line = &peek[..lend];
    is_planning_line(line) || parse_drawer_open(line).is_some_and(|(_, is_prop)| is_prop)
}
