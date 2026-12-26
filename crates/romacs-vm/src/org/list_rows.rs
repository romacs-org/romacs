//! The rows of a plain list and all its sublists, read in one pass as
//! `org-element--list-struct` reads them, and what they say of each list and item.
#![forbid(unsafe_code)]

use std::ops::{Deref, Range};
use std::sync::Arc;

use super::elements::{
    Element, ElementKind, ListKind, indent_column, is_blank_line, is_drawer_end, line_bounds, parse_list_item_start,
    skip_indent, starts_with_ignore_ascii_case,
};
use super::scanner::{LineCtx, RangeStart, consume_blank_lines, paragraph_end, parse_elements_in_range, plain_elem};
use super::scanner_cache::{ScanCache, skip_block_or_drawer};
use super::{Config, OrgInterrupted, OrgPoll};

/// One item.  Positions are absolute.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ListRow {
    pub(crate) begin: usize,
    pub(crate) end: usize,
    pub(crate) column: usize,
    /// The bullet and the blanks after it.
    pub(crate) bullet: Range<usize>,
    /// The number or letter in `[@...]`.
    pub(crate) counter: Option<Range<usize>>,
    pub(crate) checkbox: Option<Range<usize>>,
    /// The tag of an unordered item.
    pub(crate) tag: Option<Range<usize>>,
    /// Where the text after bullet, counter, checkbox and tag starts.
    body: usize,
}

/// Every item of a list, its sublists and the lists right below it, by position.
/// Lists that follow each other are read once: each has the rows from its own on.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ListRows {
    all: Arc<Vec<ListRow>>,
    start: usize,
}

impl ListRows {
    fn new(rows: Vec<ListRow>) -> Self {
        Self { all: Arc::new(rows), start: 0 }
    }

    /// The rows from `self[index]` on.
    fn from(&self, index: usize) -> Self {
        Self { all: self.all.clone(), start: self.start + index }
    }

    pub(crate) fn is_same(&self, other: &Self) -> bool {
        self.start == other.start && Arc::ptr_eq(&self.all, &other.all)
    }
}

impl Deref for ListRows {
    type Target = [ListRow];

    fn deref(&self) -> &[ListRow] {
        &self.all[self.start..]
    }
}

/// The rows below a list that ends where they start, with nothing open there:
/// what a scan from there to `limit` reads.
pub(super) struct RowsBelow {
    rows: ListRows,
    limit: usize,
}

/// The `:checkbox` that `mark` shows.  A lower-case `[x]` shows none, as in Lisp.
pub(crate) fn checkbox_state(mark: &[u8]) -> Option<&'static str> {
    match mark {
        b"[ ]" => Some("off"),
        b"[X]" => Some("on"),
        b"[-]" => Some("trans"),
        _ => None,
    }
}

/// The items of the list whose first item is `rows[first]`, sublists left out.
pub(crate) fn siblings(rows: &[ListRow], first: usize) -> impl Iterator<Item = usize> + '_ {
    std::iter::successors(Some(first), move |&i| {
        let end = rows[i].end;
        // Without sublists the next row is the next item.
        let next = if rows.get(i + 1)?.begin == end { i + 1 } else { row_at(rows, end)? };
        (rows[next].column == rows[first].column).then_some(next)
    })
}

fn row_at(rows: &[ListRow], begin: usize) -> Option<usize> {
    rows.binary_search_by_key(&begin, |row| row.begin).ok()
}

pub(super) fn parse_plain_list(
    ctx: &LineCtx<'_>,
    cache: &mut ScanCache,
    poll: &mut OrgPoll<'_>,
) -> Result<Element, OrgInterrupted> {
    let (begin, limit) = (ctx.base + ctx.pos, ctx.bytes.len());
    let around = cache.item_rows.as_ref().and_then(|rows| Some((rows.clone(), row_at(rows, begin)?)));
    let is_nested = around.is_some();
    let (rows, first) = match around {
        Some(around) => around,
        None => match cache.rows_below.take().filter(|below| below.limit == limit && below.rows[0].begin == begin) {
            Some(below) => (below.rows, 0),
            None => (ListRows::new(scan_rows(ctx, cache, poll)?), 0),
        },
    };
    let mut end = begin;
    for i in siblings(&rows, first) {
        poll.tick()?;
        end = rows[i].end;
    }
    if !is_nested && let Some(next) = row_at(&rows, end) {
        cache.rows_below = Some(RowsBelow { rows: rows.from(next), limit });
    }
    let last = (end - ctx.base).min(limit);
    let contents_end = text_end(ctx.root_bytes, ctx.pos..last);
    let (end, post_blank) = consume_blank_lines(ctx.bytes, contents_end, poll)?;
    let kind = match rows.get(first) {
        Some(row) if ctx.root_bytes[row.bullet.start - ctx.base].is_ascii_digit() => ListKind::Ordered,
        Some(row) if row.tag.is_some() => ListKind::Descriptive,
        _ => ListKind::Unordered,
    };
    Ok(ctx.elem(ElementKind::PlainList { kind, rows, first }, end, Some((ctx.pos, contents_end)), post_blank))
}

/// Read the rows of the list at `ctx.pos`, down to the end of `ctx.bytes`.
fn scan_rows(ctx: &LineCtx<'_>, cache: &mut ScanCache, poll: &mut OrgPoll<'_>) -> Result<Vec<ListRow>, OrgInterrupted> {
    let (bytes, limit) = (ctx.root_bytes, ctx.bytes.len());
    let mut rows: Vec<ListRow> = Vec::new();
    let mut open: Vec<usize> = Vec::new();
    let (mut cur, mut text_end) = (ctx.pos, ctx.pos);
    while cur < limit {
        poll.tick()?;
        let (lend, lnext) = line_bounds(bytes, cur);
        let line = &bytes[cur..lend];
        if is_blank_line(line) {
            if blank_line_follows(bytes, lend) {
                text_end = cur;
                break;
            }
            cur = lnext;
            continue;
        }
        if let Some(row) = parse_row(line, ctx.base + cur) {
            close_rows(&mut rows, &mut open, row.column, ctx.base + cur);
            open.push(rows.len());
            rows.push(row);
            cur = lnext;
        } else {
            close_rows(&mut rows, &mut open, indent_column(line), ctx.base + text_end);
            if open.is_empty() {
                break;
            }
            // Lisp looks for a drawer's end from its first line on, so a stray `:end:` is all of one.
            let opens = matches!(line.get(skip_indent(line)), Some(b'#' | b':')) && !is_drawer_end(line);
            let closed = if opens { skip_block_or_drawer(bytes, lnext, limit, line, cache, poll)? } else { None };
            cur = closed.unwrap_or(lnext);
        }
        text_end = cur;
    }
    close_rows(&mut rows, &mut open, 0, ctx.base + text_end);
    Ok(rows)
}

/// End at `end` every open row that text at `column` closes.
fn close_rows(rows: &mut [ListRow], open: &mut Vec<usize>, column: usize, end: usize) {
    while let Some(&top) = open.last()
        && column <= rows[top].column
    {
        rows[top].end = end;
        open.pop();
    }
}

/// Whether the blank line ending at `lend` and the next, both with their
/// newlines, end a list.
fn blank_line_follows(bytes: &[u8], lend: usize) -> bool {
    if lend >= bytes.len() {
        return false;
    }
    let (next_end, _) = line_bounds(bytes, lend + 1);
    next_end < bytes.len() && is_blank_line(&bytes[lend + 1..next_end])
}

/// Read `line`, at `begin`, as `org-list-full-item-re` does.
fn parse_row(line: &[u8], begin: usize) -> Option<ListRow> {
    let (column, kind, mark) = parse_list_item_start(line)?;
    let at = |range: Range<usize>| (begin + range.start)..(begin + range.end);
    let mut cur = mark.end + skip_indent(&line[mark.end..]);
    let bullet = at(mark.start..cur);
    let counter = parse_counter(line, cur);
    if let Some(counter) = &counter {
        cur = counter.end + 1 + skip_indent(&line[counter.end + 1..]);
    }
    let checkbox = parse_checkbox(line, cur);
    if let Some(checkbox) = &checkbox {
        cur = checkbox.end + skip_indent(&line[checkbox.end..]);
    }
    let mut tag = None;
    // In an ordered item the would-be tag is text.
    if kind != ListKind::Ordered
        && let Some(end) = tag_end(line, cur)
    {
        tag = Some(at(cur..end));
        let after = end + 3;
        cur = after + skip_indent(&line[after..]);
    }
    Some(ListRow {
        begin, end: begin, column, bullet, tag,
        counter: counter.map(at), checkbox: checkbox.map(at), body: begin + cur,
    })
}

/// The value in `[@N]`, `[@start:N]` or `[@a]` at `cur`.
fn parse_counter(line: &[u8], cur: usize) -> Option<Range<usize>> {
    let inner = line[cur..].strip_prefix(b"[@")?;
    let skip = if starts_with_ignore_ascii_case(inner, b"start:") { 6 } else { 0 };
    let value = &inner[skip..];
    let digits = value.iter().take_while(|b| b.is_ascii_digit()).count();
    let len = if digits == 0 && value.first().is_some_and(u8::is_ascii_alphabetic) { 1 } else { digits };
    let start = cur + 2 + skip;
    (len > 0 && value.get(len) == Some(&b']')).then_some(start..start + len)
}

fn parse_checkbox(line: &[u8], cur: usize) -> Option<Range<usize>> {
    let ends = matches!(line.get(cur + 3), None | Some(b' ' | b'\t'));
    (ends && matches!(line.get(cur..cur + 3)?, [b'[', b' ' | b'X' | b'x' | b'-', b']'])).then_some(cur..cur + 3)
}

/// The end of the tag that starts at `cur`: one blank before the last `::`
/// that stands between blanks.
fn tag_end(line: &[u8], cur: usize) -> Option<usize> {
    let text = &line[cur..];
    let blank = |b: &u8| matches!(b, b' ' | b'\t');
    let at = text
        .windows(3)
        .enumerate()
        .rposition(|(i, w)| blank(&w[0]) && &w[1..] == b"::" && text.get(i + 3).is_none_or(blank))?;
    Some(cur + at)
}

const fn is_blank(byte: u8) -> bool {
    matches!(byte, b' ' | b'\t' | b'\r' | b'\n')
}

/// The start of the line after the last text in `range`.
fn text_end(bytes: &[u8], range: Range<usize>) -> usize {
    let len = bytes[range.clone()].iter().rposition(|&b| !is_blank(b)).map_or(0, |at| at + 1);
    line_bounds(bytes, range.start + len).1
}

fn count_lines(bytes: &[u8]) -> usize {
    memchr::memchr_iter(b'\n', bytes).count() + usize::from(bytes.last().is_some_and(|&b| b != b'\n'))
}

/// The contents of the item at `row` in a list whose contents end at `limit`.
pub(crate) fn item_contents(bytes: &[u8], base: usize, row: &ListRow, limit: usize) -> Option<Range<usize>> {
    let (begin, end) = (row.begin - base, row.end.min(limit) - base);
    let body = (row.body - base).min(end);
    let text = body + bytes[body..end].iter().position(|&b| !is_blank(b))?;
    // Text below the bullet's line is taken with its indentation.
    let start = memchr::memrchr(b'\n', &bytes[begin..text]).map_or(text, |newline| begin + newline + 1);
    Some((base + start)..(base + text_end(bytes, start..end)))
}

/// The item of `rows[index]` in a list whose contents end at `limit`, which leaves
/// the blanks below the last item to the list.
fn item_element(bytes: &[u8], base: usize, rows: &ListRows, index: usize, limit: usize) -> Element {
    let row = &rows[index];
    let end = row.end.min(limit);
    let contents = item_contents(bytes, base, row, limit);
    let lines = |from: usize, to: usize| count_lines(&bytes[(from - base)..(to - base)]);
    let pre_blank = match &contents {
        Some(text) if bytes[text.start - base - 1] == b'\n' => lines(row.begin, text.start),
        _ => 0,
    };
    let post_blank = lines(contents.as_ref().map_or(row.begin, |text| text.end), end);
    let mut elem = plain_elem(ElementKind::Item { rows: rows.clone(), index, pre_blank }, row.begin, end, post_blank);
    elem.contents_begin = contents.as_ref().map(|text| text.start);
    elem.contents_end = contents.map(|text| text.end);
    elem
}

/// Put the list `elem`, and the item that holds `target`, on `chain`.  Return
/// what holds it in that item.  At the list's first line start that is nothing.
#[expect(clippy::too_many_arguments, reason = "Iterative descent threads root slice, config, cache, poll, and output chain")]
pub(super) fn descend_list(
    elem: Element,
    target: usize,
    bytes: &[u8],
    base: usize,
    cfg: &Config,
    cache: &mut ScanCache,
    poll: &mut OrgPoll<'_>,
    chain: &mut Vec<Element>,
) -> Result<Option<Element>, OrgInterrupted> {
    poll.check()?;
    let at_eob = target == base + bytes.len();
    let holds = |elem: &Element| {
        elem.contents_begin
            .zip(elem.contents_end)
            .is_some_and(|(begin, end)| target >= begin && (target < end || (at_eob && target == end)))
    };
    let item = match &elem.kind {
        ElementKind::PlainList { rows, first, .. } if holds(&elem) && elem.contents_begin != Some(target) => {
            let limit = elem.contents_end.unwrap_or(elem.end);
            let mut index = *first;
            for i in siblings(rows, *first).take_while(|&i| rows[i].begin <= target) {
                poll.tick()?;
                index = i;
            }
            Some((item_element(bytes, base, rows, index, limit), rows.clone()))
        }
        _ => None,
    };
    chain.push(elem);
    let Some((item, rows)) = item else { return Ok(None) };
    let body = item.contents_begin.zip(item.contents_end).filter(|_| holds(&item));
    chain.push(item);
    let Some((begin, end)) = body else { return Ok(None) };
    let children = parse_item_body(bytes, base, (begin - base)..(end - base), rows, cfg, cache, poll)?;
    Ok(children.into_iter().find(|e| target >= e.begin && (target < e.end || (at_eob && target == e.end))))
}

/// The elements right in `elem`: a list's items, or what an item, drawer or block holds.
pub(crate) fn child_elements(
    elem: &Element,
    bytes: &[u8],
    base: usize,
    cfg: &Config,
    cache: &mut ScanCache,
    poll: &mut OrgPoll<'_>,
) -> Result<Vec<Element>, OrgInterrupted> {
    let Some((begin, limit)) = elem.contents_begin.zip(elem.contents_end).filter(|(begin, end)| begin < end) else {
        return Ok(Vec::new());
    };
    let range = (begin - base)..(limit - base);
    match &elem.kind {
        ElementKind::PlainList { rows, first, .. } => {
            let mut items = Vec::new();
            for index in siblings(rows, *first) {
                poll.tick()?;
                items.push(item_element(bytes, base, rows, index, limit));
            }
            Ok(items)
        }
        ElementKind::Item { rows, .. } => parse_item_body(bytes, base, range, rows.clone(), cfg, cache, poll),
        _ => parse_elements_in_range(bytes, base, range, RangeStart::Body, cfg, cache, poll),
    }
}

/// Where the text of the paragraph at `range.start` ends, if one must start there:
/// contents that start after a bullet do so with a paragraph, whatever they say.
pub(super) fn leading_paragraph_end(
    bytes: &[u8],
    range: &Range<usize>,
    cache: &mut ScanCache,
    poll: &mut OrgPoll<'_>,
) -> Result<Option<usize>, OrgInterrupted> {
    if range.start == 0 || bytes[range.start - 1] == b'\n' {
        return Ok(None);
    }
    let second_line = line_bounds(&bytes[..range.end], range.start).1;
    paragraph_end(bytes, second_line..range.end, cache, poll).map(Some)
}

/// Parse the contents of an item on `rows`.
fn parse_item_body(
    bytes: &[u8],
    base: usize,
    range: Range<usize>,
    rows: ListRows,
    cfg: &Config,
    cache: &mut ScanCache,
    poll: &mut OrgPoll<'_>,
) -> Result<Vec<Element>, OrgInterrupted> {
    let mut out = Vec::new();
    let mut start = range.start;
    if let Some(text_end) = leading_paragraph_end(bytes, &range, cache, poll)? {
        let (end, post_blank) = consume_blank_lines(&bytes[..range.end], text_end, poll)?;
        let mut paragraph = plain_elem(ElementKind::Paragraph, base + start, base + end, post_blank);
        (paragraph.contents_begin, paragraph.contents_end) = (Some(base + start), Some(base + text_end));
        out.push(paragraph);
        start = end;
    }
    out.append(&mut parse_item_elements(bytes, base, start..range.end, Some(rows), cfg, cache, poll)?);
    Ok(out)
}

/// Parse the elements in `range` of an item.  A list right among them is on the
/// `rows` of the list around it.
pub(super) fn parse_item_elements(
    bytes: &[u8],
    base: usize,
    range: Range<usize>,
    rows: Option<ListRows>,
    cfg: &Config,
    cache: &mut ScanCache,
    poll: &mut OrgPoll<'_>,
) -> Result<Vec<Element>, OrgInterrupted> {
    cache.item_rows = rows;
    let elements = parse_elements_in_range(bytes, base, range, RangeStart::Body, cfg, cache, poll);
    cache.item_rows = None;
    elements
}
