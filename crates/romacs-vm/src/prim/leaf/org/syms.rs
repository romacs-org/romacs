//! Interned Org AST symbol table and `SliceView`.
#![forbid(unsafe_code)]

use std::ops::Range;

use crate::org::elements::{Element, ElementKind, Mode, is_blank_line, line_bounds};
use crate::prim::Leaf;
use crate::{Known, Value};

pub(super) use super::super::org_tree::{
    SLOT_BEGIN, SLOT_BUFFER, SLOT_CONTENTS_BEGIN, SLOT_CONTENTS_END, SLOT_DEFERRED, SLOT_END,
    SLOT_GRANULARITY, SLOT_MODE, SLOT_PARENT,
    SLOT_POST_AFFILIATED, SLOT_POST_BLANK, SLOT_ROBUST_BEGIN, SLOT_ROBUST_END, SLOT_SECONDARY, SLOT_STRUCTURE, SLOT_TRUE_LEVEL,
    STD_PROP_LEN as STD_LEN,
};

/// Borrowed byte slice anchored at buffer byte offset `base`.
#[derive(Clone, Copy)]
pub(super) struct SliceView<'a> {
    pub(super) bytes: &'a [u8],
    pub(super) base: usize,
}

impl<'a> SliceView<'a> {
    #[inline]
    pub(super) const fn new(bytes: &'a [u8], base: usize) -> Self {
        Self { bytes, base }
    }

    #[inline]
    pub(super) fn sub(self, range: &Range<usize>) -> &'a [u8] {
        sub_slice(self.bytes, self.base, range)
    }
}

/// The names in list and item nodes.
#[derive(Clone, Copy)]
pub(super) struct ListSyms {
    pub(super) plain_list: Value,
    pub(super) item: Value,
    pub(super) bullet: Value,
    pub(super) checkbox: Value,
    pub(super) counter: Value,
    pub(super) tag: Value,
}

impl ListSyms {
    fn new(cx: &mut Leaf<'_>) -> Self {
        Self {
            plain_list: cx.intern("plain-list"),
            item: cx.intern("item"),
            bullet: cx.intern(":bullet"),
            checkbox: cx.intern(":checkbox"),
            counter: cx.intern(":counter"),
            tag: cx.intern(":tag"),
        }
    }
}

/// Interned Org AST symbol table resolved once per primitive call, and what
/// every node that call builds shares.
#[derive(Clone, Copy)]
pub(super) struct OrgSyms {
    /// The buffer the nodes come from, their `:buffer`.
    pub(super) buffer: Value,
    /// The `:granularity` elements are read at.
    pub(super) granularity: Value,
    /// Whether values that Lisp reads from the buffer on demand stay so.
    pub(super) keep_deferred: bool,
    pub(super) standard_properties: Value,
    pub(super) ast_nil: Value,
    pub(super) org_data: Value,
    pub(super) headline: Value,
    pub(super) section: Value,
    pub(super) paragraph: Value,
    pub(super) property_drawer: Value,
    pub(super) node_property: Value,
    pub(super) drawer: Value,
    pub(super) src_block: Value,
    pub(super) example_block: Value,
    pub(super) export_block: Value,
    pub(super) comment_block: Value,
    pub(super) quote_block: Value,
    pub(super) center_block: Value,
    pub(super) verse_block: Value,
    pub(super) special_block: Value,
    pub(super) dynamic_block: Value,
    pub(super) keyword: Value,
    pub(super) comment: Value,
    pub(super) fixed_width: Value,
    pub(super) horizontal_rule: Value,
    pub(super) table: Value,
    pub(super) table_row: Value,
    pub(super) table_cell: Value,
    pub(super) list: ListSyms,
    pub(super) bold: Value,
    pub(super) italic: Value,
    pub(super) underline: Value,
    pub(super) code: Value,
    pub(super) verbatim: Value,
    pub(super) strike_through: Value,
    pub(super) link: Value,
    pub(super) target: Value,
    pub(super) radio_target: Value,
    pub(super) statistics_cookie: Value,
    pub(super) line_break: Value,
    pub(super) k_raw_value: Value,
    pub(super) k_title: Value,
    pub(super) k_level: Value,
    pub(super) k_priority: Value,
    pub(super) k_tags: Value,
    pub(super) k_todo_keyword: Value,
    pub(super) k_todo_type: Value,
    pub(super) k_pre_blank: Value,
    pub(super) k_footnote_section_p: Value,
    pub(super) k_archivedp: Value,
    pub(super) k_commentedp: Value,
    pub(super) k_path: Value,
    pub(super) k_key: Value,
    pub(super) k_value: Value,
    pub(super) k_language: Value,
    pub(super) k_parameters: Value,
    pub(super) k_switches: Value,
    pub(super) k_preserve_indent: Value,
    pub(super) k_retain_labels: Value,
    pub(super) k_use_labels: Value,
    pub(super) k_drawer_name: Value,
    pub(super) k_block_name: Value,
    pub(super) k_arguments: Value,
    pub(super) k_type: Value,
    pub(super) k_type_explicit_p: Value,
    pub(super) k_raw_link: Value,
    pub(super) k_format: Value,
    pub(super) k_parent: Value,
    pub(super) sym_todo: Value,
    pub(super) sym_done: Value,
    pub(super) sym_org: Value,
    pub(super) sym_standard: Value,
    pub(super) sym_rule: Value,
    pub(super) sym_bracket: Value,
    pub(super) sym_angle: Value,
    pub(super) sym_plain: Value,
    pub(super) sym_planning: Value,
    pub(super) sym_deferred: Value,
    pub(super) sym_substring: Value,
    pub(super) sym_unescape_substring: Value,
    pub(super) sym_top_comment: Value,
    pub(super) sym_first_section: Value,
    pub(super) fallback: Value,
}

impl OrgSyms {
    pub(super) fn resolve(cx: &mut Leaf<'_>, buffer: Value, granularity: Value) -> Self {
        Self {
            buffer, granularity, keep_deferred: false,
            sym_deferred: cx.intern("org-element-deferred"), sym_substring: cx.intern("org-element--substring"),
            sym_unescape_substring: cx.intern("org-element--unescape-substring"),
            standard_properties: cx.known_symbol(Known::StandardProperties), ast_nil: cx.known_symbol(Known::OrgElementAstNil),
            org_data: cx.known_symbol(Known::OrgData), headline: cx.intern("headline"),
            section: cx.known_symbol(Known::OrgSection), paragraph: cx.intern("paragraph"),
            property_drawer: cx.intern("property-drawer"), node_property: cx.intern("node-property"),
            drawer: cx.intern("drawer"), src_block: cx.intern("src-block"),
            example_block: cx.intern("example-block"), export_block: cx.intern("export-block"),
            comment_block: cx.intern("comment-block"), quote_block: cx.intern("quote-block"),
            center_block: cx.intern("center-block"), verse_block: cx.intern("verse-block"),
            special_block: cx.intern("special-block"), dynamic_block: cx.intern("dynamic-block"),
            keyword: cx.intern("keyword"), comment: cx.intern("comment"),
            fixed_width: cx.intern("fixed-width"), horizontal_rule: cx.intern("horizontal-rule"),
            table: cx.intern("table"), table_row: cx.known_symbol(Known::OrgTableRow),
            table_cell: cx.intern("table-cell"), list: ListSyms::new(cx),
            bold: cx.intern("bold"),
            italic: cx.intern("italic"), underline: cx.intern("underline"),
            code: cx.intern("code"), verbatim: cx.intern("verbatim"),
            strike_through: cx.intern("strike-through"), link: cx.intern("link"),
            target: cx.intern("target"), radio_target: cx.intern("radio-target"),
            statistics_cookie: cx.intern("statistics-cookie"), line_break: cx.intern("line-break"),
            k_raw_value: cx.intern(":raw-value"), k_title: cx.intern(":title"),
            k_level: cx.intern(":level"), k_priority: cx.intern(":priority"),
            k_tags: cx.intern(":tags"), k_todo_keyword: cx.intern(":todo-keyword"),
            k_todo_type: cx.intern(":todo-type"), k_pre_blank: cx.intern(":pre-blank"),
            k_footnote_section_p: cx.intern(":footnote-section-p"), k_archivedp: cx.intern(":archivedp"),
            k_commentedp: cx.intern(":commentedp"), k_path: cx.intern(":path"),
            k_key: cx.intern(":key"), k_value: cx.intern(":value"),
            k_language: cx.intern(":language"), k_parameters: cx.intern(":parameters"),
            k_switches: cx.intern(":switches"), k_preserve_indent: cx.intern(":preserve-indent"),
            k_retain_labels: cx.intern(":retain-labels"), k_use_labels: cx.intern(":use-labels"),
            k_drawer_name: cx.intern(":drawer-name"), k_block_name: cx.intern(":block-name"),
            k_arguments: cx.intern(":arguments"), k_type: cx.intern(":type"),
            k_type_explicit_p: cx.intern(":type-explicit-p"),
            k_raw_link: cx.intern(":raw-link"), k_format: cx.intern(":format"),
            k_parent: cx.intern(":parent"), sym_todo: cx.intern("todo"),
            sym_done: cx.intern("done"), sym_org: cx.intern("org"),
            sym_standard: cx.intern("standard"), sym_rule: cx.intern("rule"),
            sym_bracket: cx.intern("bracket"), sym_angle: cx.intern("angle"),
            sym_plain: cx.intern("plain"), sym_planning: cx.intern("planning"),
            sym_top_comment: cx.intern("top-comment"), sym_first_section: cx.intern("first-section"),
            fallback: cx.intern("fallback"),
        }
    }

    /// The headline properties Lisp reads together from the headline's line.
    pub(super) const fn title_keys(&self) -> [Value; 10] {
        [
            self.k_raw_value, self.k_title, self.k_level, self.k_priority, self.k_tags, self.k_todo_keyword,
            self.k_todo_type, self.k_footnote_section_p, self.k_archivedp, self.k_commentedp,
        ]
    }

    /// The `:mode` Lisp notes on `elem`.
    pub(super) fn mode(&self, elem: &Element) -> Value {
        match (&elem.kind, elem.mode) {
            (ElementKind::TableRow { .. }, _) => self.table_row,
            (ElementKind::NodeProperty { .. }, _) => self.node_property,
            (_, Mode::Body) => Value::NIL,
            (_, Mode::Planning | Mode::PlanningApart) => self.sym_planning,
            (_, Mode::PropertyDrawer) => self.property_drawer,
            (_, Mode::TopComment) => self.sym_top_comment,
            (_, Mode::FirstSection) => self.sym_first_section,
            (_, Mode::Section) => self.section,
        }
    }
}

pub(super) fn sub_slice<'a>(slice: &'a [u8], base: usize, range: &Range<usize>) -> &'a [u8] {
    if range.start < base || range.end < range.start || range.end > base + slice.len() {
        return &[];
    }
    &slice[(range.start - base)..(range.end - base)]
}

pub(super) fn first_non_blank_in(bytes: &[u8], base: usize, limit: usize) -> (Option<usize>, usize) {
    let (mut cur, mut blanks) = (0usize, 0usize);
    let max_rel = limit.saturating_sub(base).min(bytes.len());
    while cur < max_rel {
        let (lend, lnext) = line_bounds(&bytes[..max_rel], cur);
        if is_blank_line(&bytes[cur..lend]) {
            blanks += 1;
            cur = lnext;
        } else {
            return (Some(base + cur), blanks);
        }
    }
    (None, blanks)
}
