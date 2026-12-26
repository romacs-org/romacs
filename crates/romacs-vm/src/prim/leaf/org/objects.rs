//! Org inline object AST builders and `romacs-org--context-at`.
#![forbid(unsafe_code)]

use std::ops::Range;

use super::syms::{
    OrgSyms, SLOT_BEGIN, SLOT_CONTENTS_BEGIN, SLOT_CONTENTS_END, SLOT_END, SLOT_PARENT,
    SLOT_POST_BLANK, STD_LEN, SliceView,
};
use super::window::find_line_end_after_nl;
use super::{OrgPrimConfig, POLL_STRIDE, R, align_byte_floor, read_byte_slice};
use crate::buffer::PropertyEdit;
use crate::buffer::bulk_runs::ByteCharMapper;
use crate::org::elements::line_bounds;
use crate::org::headline::parse_headline;
use crate::org::objects::{EmphasisKind, LinkKind, Object, ObjectKind, parse_objects_in_polled};
use crate::org::{self, OrgInterrupted, OrgPoll};
use crate::prim::{Fault, Leaf};
use crate::{Value, data};

/// Maximum inline object nesting depth before falling back to Elisp.
const MAX_OBJECT_DEPTH: u8 = 16;

enum ContainerRange {
    Objects(Range<usize>),
    NoObjects,
    Fallback,
}

impl Leaf<'_> {
    /// `(romacs-org--context-at POS &optional ELEMENT CONFIG)`: scan ONLY the
    /// enclosing container slice for inline objects with GNU's `last`-at-end rule.
    pub(crate) fn org_context_at(&mut self, pos: Value, element: Value, config: Value) -> R<Value> {
        let buffer = self.org_multibyte_buffer()?;
        let byte_pos = self.org_pos_to_byte(buffer, pos)?;
        let cfg = self.org_decode_config(config, false)?;
        let syms = OrgSyms::resolve(self, buffer, Value::NIL);
        let elem = if element == Value::NIL {
            let e = self.org_element_at(pos, config)?;
            if e == Value::NIL || e == syms.fallback {
                return Ok(e);
            }
            e
        } else {
            element
        };
        let store_text = match self.vm.object_if(buffer) {
            Some(data::Object::Buffer(b)) => b.store_text().clone(),
            _ => return Err(Fault::Error("romacs-org: multibyte buffer required".into())),
        };
        let stop = self.vm.native_stop();
        let mut mapper = ByteCharMapper::new(&store_text);
        let range = match self.org_context_container(&store_text, &mut mapper, &syms, &cfg, elem, byte_pos, Some(&stop)) {
            Ok(ContainerRange::Objects(r)) => r,
            Ok(ContainerRange::NoObjects) => return Ok(elem),
            Ok(ContainerRange::Fallback) => return Ok(syms.fallback),
            Err(e) => {
                self.vm.native_poll()?;
                return Err(e);
            }
        };
        let slice = match read_byte_slice(&store_text, range.clone(), Some(&stop)) {
            Ok(s) => s,
            Err(e) => {
                self.vm.native_poll()?;
                return Err(e);
            }
        };
        if memchr::memchr(b':', &slice).is_some()
            && self.org_plain_link_syntax_custom(buffer, &store_text, &slice, range.clone(), &cfg.org)?
        {
            return Ok(syms.fallback);
        }
        let view = SliceView::new(&slice, range.start);
        self.org_find_object_at(view, byte_pos, &mut mapper, &syms, &cfg, elem)
    }

    /// Check live syntax classes in `buffer`'s active syntax table (walking
    /// mutable parent descriptors) and `'syntax-table` text properties around
    /// candidate plain-link colons.
    pub(super) fn org_plain_link_syntax_custom(
        &mut self,
        buffer: Value,
        text: &romacs_store::Text,
        slice: &[u8],
        range: Range<usize>,
        org_cfg: &org::Config,
    ) -> R<bool> {
        let buf_st = self.vm.current_syntax_table()?;
        if !self.vm.is_syntax_table(buf_st) {
            return Ok(true);
        }
        let lookup_sym = self.intern("parse-sexp-lookup-properties");
        if self.variable_value(lookup_sym)?.is_some_and(|v| v != Value::NIL)
            && let Some(st_key) = self.vm.property_key("syntax-table")
            && let Some(runs) = self.vm.object_prop_runs(buffer)
        {
            let pool = &self.vm.store_pool;
            let probe = align_byte_floor(text, range.start.saturating_sub(1))..range.end;
            let has_prop = runs
                .prop_unlike_by(
                    romacs_store::Dir::Forward,
                    probe,
                    crate::store_val::store_key(st_key),
                    |p| p.is_none_or(|p| pool.resolve(&p.value) == Value::NIL),
                )
                .is_some();
            if has_prop {
                return Ok(true);
            }
        }
        self.check_plain_link_boundaries(buf_st, slice, org_cfg)
    }

    fn check_plain_link_boundaries(
        &mut self,
        buf_st: Value,
        slice: &[u8],
        org_cfg: &org::Config,
    ) -> R<bool> {
        let (mut seen, mut paths) = (0usize, PlainPaths::default());
        for colon in memchr::memchr_iter(b':', slice) {
            seen += 1;
            if seen.is_multiple_of(POLL_STRIDE) {
                self.vm.native_poll()?;
            }
            let prefix = &slice[..colon];
            for lt in &org_cfg.link_types {
                let ltb = lt.as_bytes();
                if ltb.is_empty() || !ends_with_ignore_ascii_case(prefix, ltb) {
                    continue;
                }
                let lt_start = colon - ltb.len();
                if !prefix.ends_with(ltb) {
                    // Lisp takes a type in any case, for a link if a path follows.
                    let blank = slice.get(colon + 1).is_none_or(u8::is_ascii_whitespace);
                    if blank && !slice[..lt_start].ends_with(b"<") {
                        continue;
                    }
                    return Ok(true);
                }
                if !paths.is_plain(slice, lt_start, colon + 1) {
                    return Ok(true);
                }
                if self.live_syntax_class(buf_st, usize::from(ltb[0]))? != 2 {
                    return Ok(true);
                }
                if lt_start > 0 {
                    let prev_b = slice[lt_start - 1];
                    if !prev_b.is_ascii() {
                        return Ok(true);
                    }
                    let cls = self.live_syntax_class(buf_st, usize::from(prev_b))?;
                    if (cls == 2) != prev_b.is_ascii_alphanumeric() {
                        return Ok(true);
                    }
                }
            }
        }
        Ok(false)
    }

    #[inline]
    fn live_syntax_class(&self, table: Value, ch: usize) -> R<i64> {
        let entry = self.vm.char_table_get(table, ch).map_err(Fault::Error)?;
        Ok(self.pair(entry).and_then(|(c, _)| c.integer_value()).map_or(0, |n| n & 0xff))
    }

    #[expect(clippy::too_many_arguments, reason = "Internal context-container locator threads text, mapper, symbols, config, elem, pos, stop")]
    fn org_context_container(
        &self,
        text: &romacs_store::Text,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        cfg: &OrgPrimConfig,
        elem: Value,
        byte_pos: usize,
        stop: Option<&crate::quit::NativeStop>,
    ) -> R<ContainerRange> {
        let Some((el_type, _)) = self.pair(elem) else {
            return Ok(ContainerRange::Fallback);
        };
        if el_type == syms.paragraph {
            let Some(cb) = self.org_parray_int(elem, SLOT_CONTENTS_BEGIN) else {
                return Ok(ContainerRange::NoObjects);
            };
            let Some(ce) = self.org_parray_int(elem, SLOT_CONTENTS_END) else {
                return Ok(ContainerRange::NoObjects);
            };
            let (cb, ce) = (mapper.byte_of_char(cb), mapper.byte_of_char(ce));
            let after = byte_pos > ce || (byte_pos == ce && ce < text.len_bytes());
            return Ok(if after { ContainerRange::NoObjects } else { ContainerRange::Objects(cb..ce) });
        }
        if el_type == syms.headline {
            let Some(hb) = self.org_parray_int(elem, SLOT_BEGIN) else {
                return Ok(ContainerRange::Fallback);
            };
            let hb_byte = mapper.byte_of_char(hb);
            let line_end = find_line_end_after_nl(text, hb_byte, text.len_bytes(), stop)?;
            let line_slice = read_byte_slice(text, hb_byte..line_end, stop)?;
            let (le, _) = line_bounds(&line_slice, 0);
            let Some(hl) = parse_headline(&line_slice[..le], hb_byte, &cfg.org) else {
                return Ok(ContainerRange::NoObjects);
            };
            if byte_pos < hl.title.start || byte_pos > hl.title.end {
                return Ok(ContainerRange::NoObjects);
            }
            return Ok(ContainerRange::Objects(hl.title));
        }
        if is_objectless_element(el_type, syms) {
            return Ok(ContainerRange::NoObjects);
        }
        Ok(ContainerRange::Fallback)
    }

    /// The objects of `view` that `parent` may hold, or nothing where only Lisp
    /// can tell: dollars around what may be LaTeX, escapes in a link's path.
    fn org_scan_objects(
        &mut self,
        view: SliceView<'_>,
        syms: &OrgSyms,
        org_cfg: &org::Config,
        parent: Value,
        in_link: bool,
        poll: &mut OrgPoll<'_>,
    ) -> R<Option<Vec<Object>>> {
        let scanned = match is_for_lisp(view.bytes, poll) {
            Ok(true) => return Ok(None),
            Ok(false) => parse_objects_in_polled(view.bytes, view.base, org_cfg, in_link, poll),
            Err(interrupted) => Err(interrupted),
        };
        let Ok(mut objs) = scanned else {
            return Err(self.org_handle_interrupted());
        };
        if let Some((holder, _)) = self.pair(parent) {
            objs.retain(|obj| may_hold(syms, holder, &obj.kind));
        }
        Ok(Some(objs))
    }

    fn org_find_object_at(
        &mut self,
        mut view: SliceView<'_>,
        target: usize,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        cfg: &OrgPrimConfig,
        mut parent: Value,
    ) -> R<Value> {
        let stop = self.vm.native_stop();
        let mut poll = OrgPoll::new(Some(&stop));
        let (mut in_link, mut depth) = (false, 0u8);
        loop {
            if depth >= MAX_OBJECT_DEPTH {
                return Ok(syms.fallback);
            }
            let Some(objs) = self.org_scan_objects(view, syms, &cfg.org, parent, in_link, &mut poll)? else {
                return Ok(syms.fallback);
            };
            let mut chosen: Option<(Object, usize)> = None;
            // Where a LaTeX macro ends, whose arguments hold no objects.
            let mut macro_end = 0;
            for obj in objs {
                if matches!(obj.kind, ObjectKind::Entity { .. }) {
                    macro_end = latex_macro_end(view.sub(&(obj.end..view.base + view.bytes.len()))) + obj.end;
                    if target >= obj.begin && target <= macro_end {
                        return Ok(syms.fallback);
                    }
                } else if obj.begin < macro_end {
                    return Ok(syms.fallback);
                }
                let pb = object_post_blank(view, &obj);
                if target >= obj.begin && target < obj.end + pb {
                    chosen = Some((obj, pb));
                    break;
                }
                if target == obj.end && pb == 0 {
                    chosen = Some((obj, 0));
                }
            }
            let Some((obj, post_blank)) = chosen else {
                return Ok(parent);
            };
            let Some(node) = self.org_build_object_node(view, mapper, syms, &cfg.org, &obj, post_blank, parent)? else {
                return Ok(syms.fallback);
            };
            if let Some(inner) = object_inner_range(&obj) && target >= inner.start && target <= inner.end {
                in_link = matches!(obj.kind, ObjectKind::Link { .. });
                depth += 1;
                view = SliceView::new(view.sub(&inner), inner.start);
                parent = node;
                continue;
            }
            return Ok(node);
        }
    }

    /// Build a GNU Org inline object AST node, returning `Ok(None)` when the
    /// object requires the full Elisp parser (`fallback`).
    #[expect(clippy::too_many_arguments, reason = "Internal object node builder threads view, mapper, symbols, cfg, obj, post_blank, parent")]
    pub(super) fn org_build_object_node(
        &mut self,
        view: SliceView<'_>,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        org_cfg: &org::Config,
        obj: &Object,
        post_blank: usize,
        parent: Value,
    ) -> R<Option<Value>> {
        let mut p = Self::org_empty_parray(syms);
        p[SLOT_BEGIN] = Value::integer(mapper.char_of_byte(obj.begin)).map_err(Fault::Error)?;
        p[SLOT_END] = Value::integer(mapper.char_of_byte(obj.end + post_blank)).map_err(Fault::Error)?;
        p[SLOT_POST_BLANK] = Value::integer(i64::try_from(post_blank).unwrap_or(0)).map_err(Fault::Error)?;
        p[SLOT_PARENT] = parent;
        let node = match &obj.kind {
            ObjectKind::Emphasis { kind, contents } => {
                self.org_build_emphasis_node(view, mapper, syms, *kind, contents, p)?
            }
            ObjectKind::Link { kind, path, description } => {
                return self.org_build_link_node(view, mapper, syms, org_cfg, *kind, path, description.as_ref(), p);
            }
            ObjectKind::Target { value } => {
                let v = self.make_string(view.sub(value).to_vec(), true);
                self.org_make_node(syms, syms.target, p, &[(syms.k_value, v)], Value::NIL)
            }
            ObjectKind::RadioTarget { value } => {
                p[SLOT_CONTENTS_BEGIN] = Value::integer(mapper.char_of_byte(value.start)).map_err(Fault::Error)?;
                p[SLOT_CONTENTS_END] = Value::integer(mapper.char_of_byte(value.end)).map_err(Fault::Error)?;
                let v = self.make_string(view.sub(value).to_vec(), true);
                self.org_make_node(syms, syms.radio_target, p, &[(syms.k_value, v)], Value::NIL)
            }
            ObjectKind::StatisticsCookie { .. } => {
                let v = self.make_string(view.sub(&(obj.begin..obj.end)).to_vec(), true);
                self.org_make_node(syms, syms.statistics_cookie, p, &[(syms.k_value, v)], Value::NIL)
            }
            ObjectKind::LineBreak => self.org_make_node(syms, syms.line_break, p, &[], Value::NIL),
            _ => return Ok(None),
        };
        Ok(Some(node))
    }

    fn org_build_emphasis_node(
        &mut self,
        view: SliceView<'_>,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        kind: EmphasisKind,
        contents: &Range<usize>,
        mut p: [Value; STD_LEN],
    ) -> R<Value> {
        if matches!(kind, EmphasisKind::Code | EmphasisKind::Verbatim) {
            let sym = if kind == EmphasisKind::Code { syms.code } else { syms.verbatim };
            // The marker is one byte.
            let val = self.org_buffer_value(view, mapper, syms, contents.start - 1, contents, syms.sym_substring)?;
            return Ok(self.org_make_node(syms, sym, p, &[(syms.k_value, val)], Value::NIL));
        }
        let sym = match kind {
            EmphasisKind::Bold => syms.bold,
            EmphasisKind::Italic => syms.italic,
            EmphasisKind::Underline => syms.underline,
            EmphasisKind::StrikeThrough => syms.strike_through,
            EmphasisKind::Code | EmphasisKind::Verbatim => unreachable!(),
        };
        p[SLOT_CONTENTS_BEGIN] = Value::integer(mapper.char_of_byte(contents.start)).map_err(Fault::Error)?;
        p[SLOT_CONTENTS_END] = Value::integer(mapper.char_of_byte(contents.end)).map_err(Fault::Error)?;
        Ok(self.org_make_node(syms, sym, p, &[], Value::NIL))
    }

    #[expect(clippy::too_many_arguments, reason = "Internal link builder threads view, mapper, symbols, cfg, and parray")]
    fn org_build_link_node(
        &mut self,
        view: SliceView<'_>,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        org_cfg: &org::Config,
        kind: LinkKind,
        path: &Range<usize>,
        description: Option<&Range<usize>>,
        mut p: [Value; STD_LEN],
    ) -> R<Option<Value>> {
        let raw_bytes = view.sub(path);
        if raw_bytes.contains(&b'\\') || raw_bytes.contains(&b'\n') {
            return Ok(None);
        }
        let Some((ltype, lpath, explicit)) = split_simple_link(raw_bytes, org_cfg) else {
            return Ok(None);
        };
        if let Some(desc) = description {
            p[SLOT_CONTENTS_BEGIN] = Value::integer(mapper.char_of_byte(desc.start)).map_err(Fault::Error)?;
            p[SLOT_CONTENTS_END] = Value::integer(mapper.char_of_byte(desc.end)).map_err(Fault::Error)?;
        } else {
            p[SLOT_CONTENTS_BEGIN] = Value::NIL;
            p[SLOT_CONTENTS_END] = Value::NIL;
        }
        let fmt = match kind {
            LinkKind::Bracket => syms.sym_bracket,
            LinkKind::Angle => syms.sym_angle,
            LinkKind::Plain => syms.sym_plain,
        };
        let t_v = self.make_string(ltype.to_vec(), true);
        let p_v = self.make_string(lpath.to_vec(), true);
        let r_v = self.make_string(raw_bytes.to_vec(), true);
        let exp_v = if explicit { Value::TRUE } else { Value::NIL };
        let extra = [
            (syms.k_type, t_v),
            (syms.k_type_explicit_p, exp_v),
            (syms.k_path, p_v),
            (syms.k_format, fmt),
            (syms.k_raw_link, r_v),
        ];
        Ok(Some(self.org_make_node(syms, syms.link, p, &extra, Value::NIL)))
    }

    /// Parse `view` into a list of Org objects and `:parent`-propertized
    /// `plain-text` strings, returning `Ok(None)` if any object needs Elisp fallback.
    #[expect(clippy::too_many_arguments, reason = "Internal object-list entry threads buffer, text, view, mapper, symbols, cfg, and parent")]
    pub(super) fn org_parse_objects_list(
        &mut self,
        buffer: Value,
        text: &romacs_store::Text,
        view: SliceView<'_>,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        cfg: &OrgPrimConfig,
        parent: Value,
    ) -> R<Option<Value>> {
        self.org_parse_objects_list_in(buffer, text, view, mapper, syms, cfg, parent, false, 0)
    }

    #[expect(clippy::too_many_arguments, reason = "Internal bounded object-list parser threads buffer, text, view, mapper, symbols, cfg, parent, in_link, and depth")]
    fn org_parse_objects_list_in(
        &mut self,
        buffer: Value,
        text: &romacs_store::Text,
        view: SliceView<'_>,
        mapper: &mut ByteCharMapper<'_>,
        syms: &OrgSyms,
        cfg: &OrgPrimConfig,
        parent: Value,
        in_link: bool,
        depth: u8,
    ) -> R<Option<Value>> {
        if depth >= MAX_OBJECT_DEPTH {
            return Ok(None);
        }
        if !in_link
            && memchr::memchr(b':', view.bytes).is_some()
            && self.org_plain_link_syntax_custom(buffer, text, view.bytes, view.base..(view.base + view.bytes.len()), &cfg.org)?
        {
            return Ok(None);
        }
        let stop = self.vm.native_stop();
        let mut poll = OrgPoll::new(Some(&stop));
        let Some(objs) = self.org_scan_objects(view, syms, &cfg.org, parent, in_link, &mut poll)? else {
            return Ok(None);
        };
        let mut items: Vec<Value> = Vec::with_capacity(objs.len() * 2 + 1);
        let (mut cursor, end_abs) = (view.base, view.base + view.bytes.len());
        for (idx, obj) in objs.iter().enumerate() {
            if idx != 0 && idx.is_multiple_of(POLL_STRIDE) { self.vm.native_poll()?; }
            if obj.begin > cursor {
                items.push(self.org_plain_text(view.sub(&(cursor..obj.begin)), syms.k_parent, parent)?);
            }
            let pb = object_post_blank(view, obj);
            let Some(node) = self.org_build_object_node(view, mapper, syms, &cfg.org, obj, pb, parent)? else {
                return Ok(None);
            };
            if let Some(inner) = object_inner_range(obj) {
                let sub = SliceView::new(view.sub(&inner), inner.start);
                let child_in_link = matches!(obj.kind, ObjectKind::Link { .. });
                let Some(kids) = self.org_parse_objects_list_in(buffer, text, sub, mapper, syms, cfg, node, child_in_link, depth + 1)? else {
                    return Ok(None);
                };
                self.org_set_node_children(node, kids)?;
            }
            items.push(node);
            cursor = obj.end + pb;
        }
        if cursor < end_abs {
            items.push(self.org_plain_text(view.sub(&(cursor..end_abs)), syms.k_parent, parent)?);
        }
        Ok(Some(self.org_node_list(items)?))
    }

    pub(super) fn org_plain_text(&mut self, bytes: &[u8], k_parent: Value, parent: Value) -> R<Value> {
        let s = self.make_string(bytes.to_vec(), true);
        if parent != Value::NIL && !bytes.is_empty() {
            let (chars, _) = self.string_shape(s)?;
            let start = Value::integer(0).map_err(Fault::Error)?;
            let end = Value::integer(i64::try_from(chars).unwrap_or(0)).map_err(Fault::Error)?;
            self.vm.property_edit_now(&PropertyEdit::Put(k_parent, parent), start, end, s)?;
        }
        Ok(s)
    }
}

fn is_objectless_element(el_type: Value, syms: &OrgSyms) -> bool {
    el_type == syms.src_block
        || el_type == syms.example_block
        || el_type == syms.export_block
        || el_type == syms.comment_block
        || el_type == syms.comment
        || el_type == syms.fixed_width
        || el_type == syms.horizontal_rule
        || el_type == syms.property_drawer
        || el_type == syms.node_property
}

fn object_inner_range(obj: &Object) -> Option<Range<usize>> {
    match &obj.kind {
        ObjectKind::Emphasis { kind, contents } if !matches!(kind, EmphasisKind::Code | EmphasisKind::Verbatim) => {
            Some(contents.clone())
        }
        ObjectKind::Link { description: Some(desc), .. } => Some(desc.clone()),
        ObjectKind::RadioTarget { value } => Some(value.clone()),
        _ => None,
    }
}

/// Whether a `holder` node may hold an object of `kind` itself, per
/// `org-element-object-restrictions`.  Otherwise it is plain text.
fn may_hold(syms: &OrgSyms, holder: Value, kind: &ObjectKind) -> bool {
    match kind {
        ObjectKind::LineBreak => ![syms.headline, syms.list.item, syms.table_cell, syms.radio_target].contains(&holder),
        ObjectKind::StatisticsCookie { .. } => ![syms.table_cell, syms.radio_target].contains(&holder),
        ObjectKind::Link { .. } | ObjectKind::Target { .. } | ObjectKind::RadioTarget { .. } => holder != syms.radio_target,
        _ => true,
    }
}

fn ends_with_ignore_ascii_case(text: &[u8], end: &[u8]) -> bool {
    text.len().checked_sub(end.len()).is_some_and(|at| text[at..].eq_ignore_ascii_case(end))
}

/// Whether `text` holds a form feed or a wide or thin blank.  Lisp takes these
/// for blanks around markup, the native scanner for letters.
fn has_rare_blank(text: &[u8], poll: &mut OrgPoll<'_>) -> Result<bool, OrgInterrupted> {
    for at in memchr::memchr3_iter(0xC2, 0xE2, 0xE3, text) {
        poll.tick()?;
        if matches!(
            &text[at..],
            [0xC2, 0xA0, ..] | [0xE2, 0x80, 0x80..=0x8B | 0xAF, ..] | [0xE2, 0x81, 0x9F, ..] | [0xE3, 0x80, 0x80, ..]
        ) {
            return Ok(true);
        }
    }
    Ok(memchr::memchr(b'\x0c', text).is_some())
}

/// Whether `text` holds a rare blank, two dollars, a diary timestamp, or a link
/// and an escaped bracket.
fn is_for_lisp(text: &[u8], poll: &mut OrgPoll<'_>) -> Result<bool, OrgInterrupted> {
    let (mut dollars, mut escape) = (0, false);
    for at in memchr::memchr3_iter(b'$', b'\\', b'<', text) {
        poll.tick()?;
        dollars += usize::from(text[at] == b'$');
        escape |= text[at..].starts_with(b"\\]");
        if dollars > 1 || text[at..].starts_with(b"<%%(") {
            return Ok(true);
        }
    }
    Ok(escape && memchr::memmem::find(text, b"[[").is_some() || has_rare_blank(text, poll)?)
}

/// Tells whether the native scanner surely ends a link where Lisp does.
#[derive(Default)]
struct PlainPaths {
    /// The last plain path read: a type within it needs no second look.
    known: Range<usize>,
    /// Where the first `]]` from the last place asked about lies, or the end.
    close: usize,
}

impl PlainPaths {
    /// Whether the link in `text` with its type from `start` and its path from
    /// `path` on is plain.  Colons come in order, so each byte is read once.
    fn is_plain(&mut self, text: &[u8], start: usize, path: usize) -> bool {
        if self.known.contains(&path) {
            return self.known.end - path > 1;
        }
        let (before, rest) = (&text[..start], &text[path..]);
        if before.ends_with(b"[[") && self.is_bracket_link(text, path) {
            return true;
        }
        let angle = before.ends_with(b"<");
        let close = match before {
            _ if angle => Some(b'>'),
            // A description ends with its link.
            _ if before.ends_with(b"][") => Some(b']'),
            _ => None,
        };
        let len = rest.iter().position(|b| b.is_ascii_whitespace() || Some(*b) == close).unwrap_or(rest.len());
        if angle && rest.get(len) != Some(&b'>') {
            // Lisp lets an angle link run over lines.
            return false;
        }
        let is_end = |b: &u8| matches!(b, b'.' | b',' | b';' | b':' | b'!' | b'?' | b')');
        let len = if angle { len } else { rest[..len].iter().rposition(|b| !is_end(b)).map_or(0, |last| last + 1) };
        let plain = len > 1
            && (rest[len - 1].is_ascii_alphanumeric() || rest[len - 1] == b'/')
            && rest[..len].iter().all(|b| b.is_ascii_alphanumeric() || b"/.-_~?=&%#+@:,;!".contains(b));
        if plain && !angle {
            self.known = path..path + len;
        }
        plain
    }

    /// Whether the path from `path` on ends as `[[path]]` or `[[path][..]]`.
    fn is_bracket_link(&mut self, text: &[u8], path: usize) -> bool {
        let rest = &text[path..];
        let len = rest.iter().position(|b| b.is_ascii_whitespace() || matches!(b, b'[' | b']')).unwrap_or(rest.len());
        if rest[len..].starts_with(b"]]") {
            return true;
        }
        if !rest[len..].starts_with(b"][") {
            return false;
        }
        // A description has a character at least.
        let from = path + len + 3;
        if self.close < from {
            self.close = text.get(from..).and_then(|after| memchr::memmem::find(after, b"]]")).map_or(text.len(), |at| from + at);
        }
        self.close < text.len()
    }
}

/// How much of `rest`, after a macro's name, its arguments take: `*[..]{..}`.
fn latex_macro_end(rest: &[u8]) -> usize {
    let mut at = usize::from(rest.first() == Some(&b'*'));
    while let Some(close) = match rest.get(at) {
        Some(b'[') => Some(b']'),
        Some(b'{') => Some(b'}'),
        _ => None,
    } {
        let inner = rest[at + 1..].iter().position(|&b| match close {
            b']' => matches!(b, b'[' | b']' | b'{' | b'}' | b'\n'),
            _ => matches!(b, b'{' | b'}' | b'\n'),
        });
        match inner {
            Some(len) if rest[at + 1 + len] == close => at += len + 2,
            _ => break,
        }
    }
    at
}

/// Blanks after `obj`.  A line break ends its line, so it has none.
fn object_post_blank(view: SliceView<'_>, obj: &Object) -> usize {
    if matches!(obj.kind, ObjectKind::LineBreak) { 0 } else { trailing_hspaces(view, obj.end) }
}

fn trailing_hspaces(view: SliceView<'_>, abs_pos: usize) -> usize {
    if abs_pos < view.base || abs_pos >= view.base + view.bytes.len() {
        return 0;
    }
    view.bytes[(abs_pos - view.base)..].iter().take_while(|&&b| matches!(b, b' ' | b'\t')).count()
}

/// Split simple link target into `(type, path, type_explicit_p)` matching GNU
/// `org-element-link-parser`, returning `None` when Elisp fallback is required.
fn split_simple_link<'a>(raw: &'a [u8], org_cfg: &org::Config) -> Option<(&'a [u8], &'a [u8], bool)> {
    if [&b"/"[..], b"~", b"./", b"../"].iter().any(|dir| raw.starts_with(dir)) {
        return None;
    }
    if let Some(colon) = memchr::memchr(b':', raw) {
        let scheme = &raw[..colon];
        if !org_cfg.has_link_type(scheme)
            || scheme.eq_ignore_ascii_case(b"file")
            || (scheme.len() > 5 && scheme[..5].eq_ignore_ascii_case(b"file+"))
        {
            return None;
        }
        return Some((scheme, &raw[colon + 1..], true));
    }
    if raw.len() > 1 && raw[0] == b'(' && raw[raw.len() - 1] == b')' {
        return Some((b"coderef", &raw[1..raw.len() - 1], false));
    }
    if let Some(rest) = raw.strip_prefix(b"#") {
        return Some((b"custom-id", rest, false));
    }
    Some((b"fuzzy", raw, false))
}
