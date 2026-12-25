//! Exact GNU Org AST node builders (`:standard-properties` 18-slot `parray`,
//! `headline`, `org-data`, elements) and `romacs-org--element-at`.
#![forbid(unsafe_code)]

use std::ops::Range;

use super::syms::{
    OrgSyms, SLOT_BEGIN, SLOT_BUFFER, SLOT_CONTENTS_BEGIN, SLOT_CONTENTS_END, SLOT_DEFERRED,
    SLOT_END, SLOT_GRANULARITY, SLOT_MODE, SLOT_PARENT, SLOT_POST_AFFILIATED, SLOT_POST_BLANK, SLOT_ROBUST_BEGIN,
    SLOT_ROBUST_END, SLOT_SECONDARY, SLOT_TRUE_LEVEL, STD_LEN, SliceView, first_non_blank_in,
    sub_slice,
};
use super::window::{
    bounded_section_window, has_comma_escape, read_section_window_and_first_nb, strip_line_prefix,
};
use super::{OrgPrimConfig, R, align_byte_ceil, read_byte_slice};
use crate::buffer::bulk_runs::ByteCharMapper;
use crate::org::elements::{
    Element, ElementKind, GreaterBlockKind, Mode, find_subslice, is_blank_line, is_comment_line, is_drawer_end,
    is_planning_line, line_bounds, parse_drawer_open, parse_property_line, skip_indent,
};
use crate::org::headline::{HeadlineData, parse_headline};
use crate::org::scanner::{RangeStart, element_chain_at_in_polled};
use crate::org::{HeadingInfo, OrgPoll};
use crate::prim::{Fault, Leaf};
use crate::{Value, data};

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

/// Indexed metadata for one enclosing ancestor headline.
pub(super) struct AncestorHeading {
    pub(super) info: HeadingInfo,
    pub(super) sub_end: usize,
    pub(super) next_h: usize,
}

impl Leaf<'_> {
    /// Allocate a standard Org AST node `(TYPE (:standard-properties PARRAY . EXTRA) . CHILDREN)`.
    pub(super) fn org_make_node(
        &mut self,
        syms: &OrgSyms,
        kind: Value,
        parray_slots: [Value; STD_LEN],
        extra_plist: &[(Value, Value)],
        children: Value,
    ) -> Value {
        let parray = self.vector(&parray_slots);
        let mut plist = Value::NIL;
        for &(k, v) in extra_plist.iter().rev() {
            plist = self.cons(v, plist);
            plist = self.cons(k, plist);
        }
        plist = self.cons(parray, plist);
        plist = self.cons(syms.standard_properties, plist);
        let tail = self.cons(plist, children);
        self.cons(kind, tail)
    }

    #[inline]
    pub(super) fn org_empty_parray(syms: &OrgSyms) -> [Value; STD_LEN] {
        let mut p = [syms.ast_nil; STD_LEN];
        p[SLOT_BUFFER] = syms.buffer;
        p
    }

    /// Materialize the buffer's childless `org-data` root node.  It covers all
    /// of `text`, as GNU's `org-element-org-data-parser` widens to read it.  A
    /// leading `:PROPERTIES:` drawer's properties resolve on demand, through
    /// `SLOT_DEFERRED`, as any other zeroth section's do.
    pub(super) fn org_build_org_data_node(
        &mut self,
        text: &romacs_store::Text,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        cfg: &OrgPrimConfig,
        granularity: Value,
    ) -> R<Value> {
        let stop = self.vm.native_stop();
        let len = text.len_bytes();
        let peek = read_byte_slice(text, 0..align_byte_ceil(text, len.min(4096)), Some(&stop))?;
        let (cb_byte, pre_blank) = first_non_blank_in(&peek, 0, len);
        let beg_c = Value::integer(mapper.char_of_byte(0)).map_err(Fault::Error)?;
        let end_c = Value::integer(mapper.char_of_byte(len)).map_err(Fault::Error)?;
        let cb_c = Value::integer(mapper.char_of_byte(cb_byte.unwrap_or(len))).map_err(Fault::Error)?;
        let mut p = Self::org_empty_parray(syms);
        p[SLOT_BEGIN] = beg_c;
        p[SLOT_POST_AFFILIATED] = beg_c;
        p[SLOT_CONTENTS_BEGIN] = cb_c;
        p[SLOT_CONTENTS_END] = end_c;
        p[SLOT_END] = end_c;
        p[SLOT_POST_BLANK] = Value::integer(0).map_err(Fault::Error)?;
        p[SLOT_MODE] = syms.org_data;
        p[SLOT_GRANULARITY] = granularity;
        let contents = cb_byte.unwrap_or(len);
        let inside = mapper.char_of_byte(contents) + 2;
        if inside < mapper.char_of_byte(len) {
            let robust = org_data_robust_begin(text, contents, &peek)?.map_or(inside, |at| mapper.char_of_byte(at));
            p[SLOT_ROBUST_BEGIN] = Value::integer(robust).map_err(Fault::Error)?;
        }
        p[SLOT_ROBUST_END] = end_c;
        p[SLOT_DEFERRED] = cfg.data_deferred;
        p[SLOT_PARENT] = Value::NIL;
        let pre_v = Value::integer(i64::try_from(pre_blank).unwrap_or(0)).map_err(Fault::Error)?;
        let file_sym = self.intern("buffer-file-name");
        let path_val = self.variable_value(file_sym)?.unwrap_or(Value::NIL);
        Ok(self.org_make_node(
            syms, syms.org_data, p, &[(syms.k_pre_blank, pre_v), (syms.k_path, path_val)], Value::NIL,
        ))
    }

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

    /// Materialize an element AST node, returning `Ok(None)` when the construct
    /// needs the full Elisp parser (`fallback`).
    pub(super) fn org_build_element_node(
        &mut self,
        view: SliceView<'_>,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        elem: &Element,
        parent: Value,
        children: Value,
    ) -> R<Option<Value>> {
        if !elem.affiliated.is_empty() {
            return Ok(None);
        }
        let mut p = elem_parray(mapper, syms, elem, parent)?;
        let is_verse = matches!(elem.kind, ElementKind::GreaterBlock { kind: GreaterBlockKind::Verse, .. });
        if elem.contents_begin == elem.contents_end && !is_verse {
            (p[SLOT_CONTENTS_BEGIN], p[SLOT_CONTENTS_END]) = (Value::NIL, Value::NIL);
        }
        if is_robust(&elem.kind) {
            (p[SLOT_ROBUST_BEGIN], p[SLOT_ROBUST_END]) = (p[SLOT_CONTENTS_BEGIN], p[SLOT_CONTENTS_END]);
        }
        let node = match &elem.kind {
            ElementKind::Section => self.org_make_node(syms, syms.section, p, &[], children),
            ElementKind::Paragraph => self.org_make_node(syms, syms.paragraph, p, &[], children),
            ElementKind::HorizontalRule => self.org_make_node(syms, syms.horizontal_rule, p, &[], Value::NIL),
            ElementKind::PropertyDrawer { .. } => {
                self.org_make_node(syms, syms.property_drawer, p, &[], children)
            }
            ElementKind::NodeProperty { key, value } => {
                let k = self.make_string(view.sub(key).to_vec(), true);
                let v = self.make_string(view.sub(value).to_vec(), true);
                self.org_make_node(syms, syms.node_property, p, &[(syms.k_key, k), (syms.k_value, v)], Value::NIL)
            }
            ElementKind::Drawer { name } => {
                self.org_build_drawer(view, mapper, syms, elem, name, p, children)?
            }
            ElementKind::Keyword { key, value } => {
                let k_up: Vec<u8> = view.sub(key).iter().map(u8::to_ascii_uppercase).collect();
                let k = self.make_string(k_up, true);
                let v = self.make_string(view.sub(value).to_vec(), true);
                self.org_make_node(syms, syms.keyword, p, &[(syms.k_key, k), (syms.k_value, v)], Value::NIL)
            }
            ElementKind::Comment { value } => {
                let v = self.make_string(strip_line_prefix(view.sub(value), b'#'), true);
                self.org_make_node(syms, syms.comment, p, &[(syms.k_value, v)], Value::NIL)
            }
            ElementKind::FixedWidth { value } => {
                let v = self.make_string(strip_line_prefix(view.sub(value), b':'), true);
                self.org_make_node(syms, syms.fixed_width, p, &[(syms.k_value, v)], Value::NIL)
            }
            ElementKind::Table { tblfm, .. } if tblfm.is_empty() => {
                self.org_make_node(syms, syms.table, p, &[(syms.k_type, syms.sym_org)], children)
            }
            ElementKind::TableRow { is_rule } => {
                self.org_build_table_row(view, mapper, syms, elem, *is_rule, p, children)?
            }
            _ => return self.org_build_block_element(view, mapper, syms, elem, p, children),
        };
        Ok(Some(node))
    }

    #[expect(clippy::too_many_arguments, reason = "Internal table-row builder threads view, mapper, symbols, and parray")]
    fn org_build_table_row(
        &mut self,
        view: SliceView<'_>,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        elem: &Element,
        is_rule: bool,
        mut p: [Value; STD_LEN],
        children: Value,
    ) -> R<Value> {
        if !is_rule {
            let line = view.sub(&(elem.begin..elem.end));
            let (lend, _) = line_bounds(line, 0);
            let trimmed = crate::org::elements::trim_end_ws(&line[..lend]);
            if let Some(pipe) = memchr::memchr(b'|', trimmed) {
                p[SLOT_CONTENTS_BEGIN] = Value::integer(mapper.char_of_byte(elem.begin + pipe + 1)).map_err(Fault::Error)?;
                p[SLOT_CONTENTS_END] = Value::integer(mapper.char_of_byte(elem.begin + trimmed.len())).map_err(Fault::Error)?;
            }
        }
        let t = if is_rule { syms.sym_rule } else { syms.sym_standard };
        Ok(self.org_make_node(syms, syms.table_row, p, &[(syms.k_type, t)], children))
    }

    #[expect(clippy::too_many_arguments, reason = "Internal drawer builder threads view, mapper, symbols, and parray")]
    fn org_build_drawer(
        &mut self,
        view: SliceView<'_>,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        elem: &Element,
        name: &Range<usize>,
        mut p: [Value; STD_LEN],
        children: Value,
    ) -> R<Value> {
        let mut pre_blank = 0usize;
        if let Some((cb, ce)) = elem.contents_begin.zip(elem.contents_end) {
            let (first_nb, blanks) = first_non_blank_in(view.sub(&(cb..ce)), cb, ce);
            pre_blank = blanks;
            if let Some(actual_cb) = first_nb {
                let (first, last) = (mapper.char_of_byte(actual_cb), mapper.char_of_byte(ce));
                p[SLOT_CONTENTS_BEGIN] = Value::integer(first).map_err(Fault::Error)?;
                p[SLOT_CONTENTS_END] = Value::integer(last).map_err(Fault::Error)?;
                p[SLOT_ROBUST_END] = p[SLOT_CONTENTS_END];
                // Any change in a broken property drawer counts.
                if !view.sub(name).eq_ignore_ascii_case(b"properties") {
                    p[SLOT_ROBUST_BEGIN] = Value::integer((first + 1).min(last)).map_err(Fault::Error)?;
                }
            } else {
                p[SLOT_CONTENTS_BEGIN] = Value::NIL;
                p[SLOT_CONTENTS_END] = Value::NIL;
            }
        }
        let n = self.make_string(view.sub(name).to_vec(), true);
        let pb = Value::integer(i64::try_from(pre_blank).unwrap_or(0)).map_err(Fault::Error)?;
        Ok(self.org_make_node(syms, syms.drawer, p, &[(syms.k_drawer_name, n), (syms.k_pre_blank, pb)], children))
    }

    /// Materialize a source or example block without switches.  Lisp reads the
    /// switches, also those written against what follows, as in `-n10`, and
    /// takes a language after a tab for a parameter.
    fn org_build_code_block(
        &mut self,
        view: SliceView<'_>,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        elem: &Element,
        p: [Value; STD_LEN],
    ) -> R<Option<Value>> {
        let (node_type, language, switches, parameters, value) = match &elem.kind {
            ElementKind::SrcBlock { language, switches, parameters, value, .. } => {
                (syms.src_block, language.as_ref(), switches, parameters.as_ref(), value)
            }
            ElementKind::ExampleBlock { switches, value } => (syms.example_block, None, switches, None, value),
            _ => return Ok(None),
        };
        let glued = parameters.is_some_and(|r| matches!(view.sub(r).first(), Some(b'-' | b'+')));
        let tabbed = language.is_some_and(|r| tab_before(view, r.start));
        if switches.is_some() || glued || tabbed || has_comma_escape(view.sub(value)) {
            return Ok(None);
        }
        let extra = [
            (syms.k_language, opt_str(self, view, language)),
            (syms.k_switches, Value::NIL),
            (syms.k_parameters, opt_str(self, view, parameters)),
            (syms.k_value, self.org_buffer_value(view, mapper, syms, elem.begin, value, syms.sym_unescape_substring)?),
            (syms.k_preserve_indent, Value::NIL),
            (syms.k_retain_labels, Value::TRUE),
            (syms.k_use_labels, Value::TRUE),
        ];
        Ok(Some(self.org_make_node(syms, node_type, p, &extra, Value::NIL)))
    }

    fn org_build_block_element(
        &mut self,
        view: SliceView<'_>,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        elem: &Element,
        p: [Value; STD_LEN],
        children: Value,
    ) -> R<Option<Value>> {
        Ok(match &elem.kind {
            ElementKind::SrcBlock { .. } | ElementKind::ExampleBlock { .. } => {
                self.org_build_code_block(view, mapper, syms, elem, p)?
            }
            ElementKind::ExportBlock { backend, value } => {
                let bk: Vec<u8> = view.sub(backend).iter().map(u8::to_ascii_uppercase).collect();
                let bk_v = self.make_string(bk, true);
                let val_v = self.org_buffer_value(view, mapper, syms, elem.begin, value, syms.sym_unescape_substring)?;
                Some(self.org_make_node(syms, syms.export_block, p, &[(syms.k_type, bk_v), (syms.k_value, val_v)], Value::NIL))
            }
            ElementKind::CommentBlock { value } => {
                let val_v = self.org_buffer_value(view, mapper, syms, elem.begin, value, syms.sym_substring)?;
                Some(self.org_make_node(syms, syms.comment_block, p, &[(syms.k_value, val_v)], Value::NIL))
            }
            ElementKind::GreaterBlock { kind, .. } if *kind != GreaterBlockKind::Verse && opens_blank(view, elem) => None,
            ElementKind::DynamicBlock { .. } if opens_blank(view, elem) => None,
            ElementKind::GreaterBlock { kind, name, parameters } => Some(match kind {
                GreaterBlockKind::Quote => self.org_make_node(syms, syms.quote_block, p, &[], children),
                GreaterBlockKind::Center => self.org_make_node(syms, syms.center_block, p, &[], children),
                GreaterBlockKind::Verse => self.org_make_node(syms, syms.verse_block, p, &[], children),
                GreaterBlockKind::Special => {
                    let t = self.make_string(view.sub(name).to_vec(), true);
                    let params = opt_str(self, view, parameters.as_ref());
                    self.org_make_node(syms, syms.special_block, p, &[(syms.k_type, t), (syms.k_parameters, params)], children)
                }
            }),
            ElementKind::DynamicBlock { name, arguments } => {
                let n = self.make_string(view.sub(name).to_vec(), true);
                let a = opt_str(self, view, arguments.as_ref());
                Some(self.org_make_node(syms, syms.dynamic_block, p, &[(syms.k_block_name, n), (syms.k_arguments, a)], children))
            }
            _ => None,
        })
    }

    /// The text in `range` of a node from `begin` on, or what has Lisp read it
    /// with `reader` when wanted.
    pub(super) fn org_buffer_value(
        &mut self,
        view: SliceView<'_>,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        begin: usize,
        range: &Range<usize>,
        reader: Value,
    ) -> R<Value> {
        if !syms.keep_deferred {
            return Ok(self.make_string(view.sub(range).to_vec(), true));
        }
        let [begin, from, to] = [begin, range.start, range.end].map(|at| mapper.char_of_byte(at));
        let offsets = [Value::integer(from - begin).map_err(Fault::Error)?, Value::integer(to - begin).map_err(Fault::Error)?];
        let args = self.list(&offsets);
        Ok(self.vector(&[syms.sym_deferred, reader, args, Value::TRUE]))
    }

    /// `(romacs-org--element-at POS &optional CONFIG)`: O(log N) section lookup +
    /// local section scan + O(depth) parent chain up to `org-data`.
    pub(crate) fn org_element_at(&mut self, pos: Value, config: Value) -> R<Value> {
        let buffer = self.org_multibyte_buffer()?;
        let byte_pos = self.org_pos_to_byte(buffer, pos)?;
        let cfg = self.org_decode_config(config, false)?;
        let granularity = self.intern("element");
        let syms = OrgSyms::resolve(self, buffer, granularity);
        let (store_text, doc_len) = match self.vm.object_if(buffer) {
            Some(data::Object::Buffer(b)) => (b.store_text().clone(), b.len_bytes()),
            _ => return Err(Fault::Error("romacs-org: multibyte buffer required".into())),
        };
        let (sec, ancestors, win) = self.org_section_and_ancestors(buffer, byte_pos)?;
        let mut mapper = ByteCharMapper::new(&store_text);
        let Some((parent, own_hl_node)) = self.org_build_ancestor_chain(&store_text, doc_len, &mut mapper, &syms, &cfg, &ancestors)? else {
            return Ok(syms.fallback);
        };
        if let Some(h) = sec.heading && byte_pos <= h.line_end.min(doc_len) {
            return Ok(own_hl_node);
        }
        let stop = self.vm.native_stop();
        let body_start = sec.heading.map_or(0, |h| (h.line_end + 1).min(doc_len));
        let (slice, first_nb) = match read_section_window_and_first_nb(&store_text, body_start, &win, Some(&stop)) {
            Ok(pair) => pair,
            Err(e) => {
                self.vm.native_poll()?;
                return Err(e);
            }
        };
        let Some(sec_begin) = first_nb else {
            return Ok(if sec.heading.is_some() { own_hl_node } else { Value::NIL });
        };
        if byte_pos < sec_begin {
            return Ok(if sec.heading.is_some() { own_hl_node } else { Value::NIL });
        }
        let view = SliceView::new(&slice, win.start);
        let start = match sec.heading {
            _ if win.start != body_start => RangeStart::Body,
            Some(_) => RangeStart::Headline,
            None => RangeStart::Document,
        };
        self.org_descend_section(view, sec_begin..sec.end, byte_pos, start, &mut mapper, &syms, &cfg, parent)
    }

    fn org_section_and_ancestors(
        &mut self,
        buffer: Value,
        byte_pos: usize,
    ) -> R<(crate::org::index::SectionRange, Vec<AncestorHeading>, Range<usize>)> {
        let stop = self.vm.native_stop();
        let res = self.org_synced(buffer, |index, body| {
            let len = body.len_bytes();
            let sec = index.section_range_at(byte_pos, len);
            let chain = collect_ancestors(index, sec.heading, len);
            let win = if sec.heading.is_some_and(|h| byte_pos <= h.line_end.min(len)) {
                0..0
            } else {
                let body_start = sec.heading.map_or(0, |h| (h.line_end + 1).min(len));
                bounded_section_window(index, body.store_text(), body_start, sec.end, byte_pos, len, Some(&stop))?
            };
            Ok(((sec, chain, win), 0..0))
        });
        if res.is_err() {
            self.vm.native_poll()?;
        }
        res
    }

    /// Materialize `org-data` and a chain of ancestor headlines, returning
    /// `(innermost_parent, own_headline)` or `Ok(None)` if fallback is needed.
    pub(super) fn org_build_ancestor_chain(
        &mut self,
        text: &romacs_store::Text,
        doc_len: usize,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        cfg: &OrgPrimConfig,
        ancestors: &[AncestorHeading],
    ) -> R<Option<(Value, Value)>> {
        let mut parent = self.org_build_org_data_node(text, mapper, syms, cfg, Value::NIL)?;
        let mut own_hl = Value::NIL;
        for (idx, a) in ancestors.iter().enumerate() {
            let Some(node) = self.org_materialize_ancestor(text, doc_len, mapper, syms, cfg, a, parent)? else {
                return Ok(None);
            };
            parent = node;
            if idx + 1 == ancestors.len() {
                own_hl = parent;
            }
        }
        Ok(Some((parent, own_hl)))
    }

    /// Materialize a single [`AncestorHeading`] with explicit `parent`.
    #[expect(clippy::too_many_arguments, reason = "Internal headline builder threads buffer, mapper, symbols, config, and parent")]
    pub(super) fn org_materialize_ancestor(
        &mut self,
        text: &romacs_store::Text,
        doc_len: usize,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        cfg: &OrgPrimConfig,
        a: &AncestorHeading,
        parent: Value,
    ) -> R<Option<Value>> {
        let h = a.info;
        let line = read_byte_slice(text, h.beg..h.line_end.min(doc_len), None)?;
        let Some(hl) = parse_headline(&line, h.beg, &cfg.org) else {
            return Ok(None);
        };
        let after = (h.line_end + 1).min(doc_len);
        let peek_end = align_byte_ceil(text, after.saturating_add(256).min(a.sub_end).min(doc_len));
        let peek = read_byte_slice(text, after..peek_end, None)?;
        let hl_spec = HeadlineSpec {
            hl: &hl, line: &line, peek: &peek, after_line: after,
            subtree_end: a.sub_end, next_heading_beg: a.next_h, parent, mode: Value::NIL, granularity: Value::NIL,
        };
        Ok(Some(self.org_build_headline_node(text, mapper, syms, cfg, &hl_spec)?))
    }

    #[expect(clippy::too_many_arguments, reason = "Internal section descent threads view, mapper, symbols, config, and parent")]
    fn org_descend_section(
        &mut self,
        view: SliceView<'_>,
        sec_range: Range<usize>,
        byte_pos: usize,
        start: RangeStart,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        cfg: &OrgPrimConfig,
        parent: Value,
    ) -> R<Value> {
        let mode = if start == RangeStart::Document { Mode::FirstSection } else { Mode::Section };
        let sec_elem = section_element(sec_range, mode);
        let Some(sec_node) = self.org_build_element_node(view, mapper, syms, &sec_elem, parent, Value::NIL)? else {
            return Ok(syms.fallback);
        };
        let stop = self.vm.native_stop();
        let mut poll = OrgPoll::new(Some(&stop));
        let Ok(mut chain) = element_chain_at_in_polled(view.bytes, view.base, byte_pos, start, &cfg.org, &mut poll) else {
            return Err(self.org_handle_interrupted());
        };
        if chain.is_empty() {
            return Ok(syms.fallback);
        }
        if chain.len() >= 2
            && matches!(chain[chain.len() - 2].kind, ElementKind::Table { .. })
            && matches!(chain[chain.len() - 1].kind, ElementKind::TableRow { .. })
            && byte_pos == chain[chain.len() - 2].begin
        {
            chain.pop();
        }
        let mut cur_parent = sec_node;
        for elem in &chain {
            let Some(node) = self.org_build_element_node(view, mapper, syms, elem, cur_parent, Value::NIL)? else {
                return Ok(syms.fallback);
            };
            cur_parent = node;
        }
        Ok(cur_parent)
    }

    pub(super) fn org_set_node_children(&mut self, node: Value, children: Value) -> R<()> {
        if let Some((_, tail)) = self.pair(node) {
            self.setcdr(tail, children)?;
        }
        Ok(())
    }

    pub(super) fn org_set_plist_prop(&mut self, node: Value, key: Value, value: Value) -> R<()> {
        let Some((_, tail)) = self.pair(node) else { return Ok(()); };
        let Some((mut plist, _)) = self.pair(tail) else { return Ok(()); };
        while let Some((k, rest)) = self.pair(plist) {
            let Some((_, next)) = self.pair(rest) else { break };
            if k == key {
                self.setcar(rest, value)?;
                return Ok(());
            }
            plist = next;
        }
        Ok(())
    }

    pub(super) fn org_parray_int(&self, node: Value, slot: usize) -> Option<i64> {
        let (_, tail) = self.pair(node)?;
        let (plist, _) = self.pair(tail)?;
        let (_, rest) = self.pair(plist)?;
        let (parray, _) = self.pair(rest)?;
        let slots = self.vector_slots(parray)?;
        slots.get(slot).and_then(|v| v.integer_value())
    }
}

/// Collect enclosing ancestor headlines from outermost to `start`.
pub(super) fn collect_ancestors(
    index: &crate::org::Index,
    mut cur: Option<HeadingInfo>,
    doc_len: usize,
) -> Vec<AncestorHeading> {
    let mut chain = Vec::new();
    while let Some(info) = cur {
        let sub_end = index.subtree_end(info.idx, doc_len);
        let next_h = index.section_range_at(info.beg, doc_len).end;
        chain.push(AncestorHeading { info, sub_end, next_h });
        cur = index.parent_heading(info.idx);
    }
    chain.reverse();
    chain
}

/// A section over `range`, its first line not blank.
pub(super) const fn section_element(range: Range<usize>, mode: Mode) -> Element {
    Element {
        kind: ElementKind::Section,
        begin: range.start,
        end: range.end,
        post_affiliated: range.start,
        contents_begin: Some(range.start),
        contents_end: Some(range.end),
        post_blank: 0,
        affiliated: Vec::new(),
        mode,
    }
}

/// Whether Lisp notes the contents of `kind` as `:robust-begin` and `:robust-end`.
const fn is_robust(kind: &ElementKind) -> bool {
    match kind {
        ElementKind::Section | ElementKind::DynamicBlock { .. } => true,
        ElementKind::GreaterBlock { kind, .. } => !matches!(kind, GreaterBlockKind::Verse),
        _ => false,
    }
}

/// Where the property drawer at the top of `text` ends, below any comments from
/// `start` on, or nothing without one (`org-property-drawer-re`).  `peek` is how
/// `text` begins, enough for all but a long drawer.
fn org_data_robust_begin(text: &romacs_store::Text, start: usize, peek: &[u8]) -> R<Option<usize>> {
    let mut end = peek.len();
    let mut found = peek.get(start..).map_or(TopDrawer::Cut, top_drawer);
    while matches!(found, TopDrawer::Cut) && end < text.len_bytes() {
        end = align_byte_ceil(text, end.max(start).saturating_mul(4).min(text.len_bytes()));
        found = top_drawer(&read_byte_slice(text, start..end, None)?);
    }
    Ok(match found {
        TopDrawer::EndsAt(at) => Some(start + at),
        TopDrawer::Missing | TopDrawer::Cut => None,
    })
}

/// What is known of the property drawer below the comments that open a text.
enum TopDrawer {
    EndsAt(usize),
    Missing,
    /// The text ends too soon to tell.
    Cut,
}

fn top_drawer(bytes: &[u8]) -> TopDrawer {
    let (mut pos, mut open) = (0, false);
    loop {
        let (line_end, next) = line_bounds(bytes, pos);
        let line = &bytes[pos..line_end];
        if !matches!(line.get(skip_indent(line)), Some(b'#' | b':')) {
            return TopDrawer::Missing;
        }
        if open && is_drawer_end(line) {
            return TopDrawer::EndsAt(line_end);
        }
        if line_end == bytes.len() {
            return TopDrawer::Cut;
        }
        if open {
            if parse_property_line(line).is_none() {
                return TopDrawer::Missing;
            }
        } else if !is_comment_line(line) {
            open = parse_drawer_open(line).is_some_and(|(_, is_prop)| is_prop);
            if !open {
                return TopDrawer::Missing;
            }
        }
        pos = next;
    }
}

fn elem_parray(mapper: &mut ByteCharMapper<'_>, syms: &OrgSyms, elem: &Element, parent: Value) -> R<[Value; STD_LEN]> {
    let mut p = Leaf::org_empty_parray(syms);
    p[SLOT_MODE] = syms.mode(elem);
    p[SLOT_GRANULARITY] = syms.granularity;
    p[SLOT_BEGIN] = Value::integer(mapper.char_of_byte(elem.begin)).map_err(Fault::Error)?;
    p[SLOT_POST_AFFILIATED] = Value::integer(mapper.char_of_byte(elem.post_affiliated)).map_err(Fault::Error)?;
    p[SLOT_CONTENTS_BEGIN] = match elem.contents_begin {
        Some(b) => Value::integer(mapper.char_of_byte(b)).map_err(Fault::Error)?,
        None => Value::NIL,
    };
    p[SLOT_CONTENTS_END] = match elem.contents_end {
        Some(e) => Value::integer(mapper.char_of_byte(e)).map_err(Fault::Error)?,
        None => Value::NIL,
    };
    p[SLOT_END] = Value::integer(mapper.char_of_byte(elem.end)).map_err(Fault::Error)?;
    p[SLOT_POST_BLANK] = Value::integer(i64::try_from(elem.post_blank).unwrap_or(0)).map_err(Fault::Error)?;
    p[SLOT_PARENT] = parent;
    Ok(p)
}

fn headline_first_content(text: &romacs_store::Text, spec: &HeadlineSpec<'_>) -> R<(Option<usize>, usize)> {
    let (cb, blanks) = first_non_blank_in(spec.peek, spec.after_line, spec.subtree_end);
    if cb.is_none() && spec.after_line + spec.peek.len() < spec.subtree_end {
        let full = read_byte_slice(text, spec.after_line..spec.next_heading_beg.min(spec.subtree_end), None)?;
        return Ok(first_non_blank_in(&full, spec.after_line, spec.subtree_end));
    }
    Ok((cb, blanks))
}

/// Whether the blanks before the word at `pos` hold a tab.
fn tab_before(view: SliceView<'_>, pos: usize) -> bool {
    let before = view.sub(&(view.base..pos));
    before[crate::org::elements::trim_end_ws(before).len()..].contains(&b'\t')
}

/// Whether `elem`'s contents open with a blank line, which Lisp makes a paragraph.
fn opens_blank(view: SliceView<'_>, elem: &Element) -> bool {
    elem.contents_begin.zip(elem.contents_end).is_some_and(|(begin, end)| {
        let contents = view.sub(&(begin..end));
        !contents.is_empty() && is_blank_line(&contents[..line_bounds(contents, 0).0])
    })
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

fn opt_str(cx: &mut Leaf<'_>, view: SliceView<'_>, r: Option<&Range<usize>>) -> Value {
    match r {
        Some(range) => cx.make_string(view.sub(range).to_vec(), true),
        None => Value::NIL,
    }
}
