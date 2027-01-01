//! A pipe table drawn within a width: its header, a rule, its rows. The
//! columns share the width by what they hold, cells wrap at spaces, and a
//! table too wide for its narrowest columns is drawn as panels of columns,
//! each with its header. The cells read as they render: their own
//! Markdown's faces, without the marks around inline elements, a link as
//! its label.
use super::spans::spans_with;
use super::runs::{runs, Run};
use super::{Kind, Span};
use pulldown_cmark::{Alignment, Event, Parser, Tag, TagEnd};
use std::ops::Range;

/// A table as drawn. Its text ends in a newline if its source does.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Grid {
    pub text: String,
    pub runs: Vec<Run>,
    /// Its width with room for every column.
    pub natural_width: usize,
    /// Each line ruled below, a panel's whole width: its header's last, and
    /// every row's but the last when one takes more lines than one.
    pub rules: Vec<Range<usize>>,
    /// Each stretch of a link, and where in the source the link starts.
    pub links: Vec<(Range<usize>, usize)>,
    /// Each stretch of the source's own text, and where in the source it is.
    pub pieces: Vec<(Range<usize>, usize)>,
    /// Each run of blanks after text that may paint wider or narrower than
    /// its columns (an emoji, a fallback font's dash), and the column it
    /// ends at.
    pub stops: Vec<(Range<usize>, usize)>,
}

/// The table read: its columns' alignments, and its rows, header first.
struct Table {
    aligns: Vec<Alignment>,
    rows: Vec<Vec<Cell>>,
}

/// One cell: its text (tabs as spaces), its runs, its hideable link syntax
/// ranges, and its links and the stretches it has of the source, each where
/// it starts in the source and its range. Runs and ranges are relative to
/// the cell.
struct Cell {
    text: String,
    runs: Vec<Run>,
    link_hide: Vec<Range<usize>>,
    links: Vec<(usize, Range<usize>)>,
    pieces: Vec<(usize, Range<usize>)>,
}

/// Cells' own kinds above the row's.
const HEADER: u32 = 1;
const INLINE: u32 = 16;

/// The columns between two cells.
const GAP: usize = 3;

/// SOURCE, a pipe table, drawn at most WIDTH columns wide (at least
/// 6), each character as many columns as COLUMNS says. When
/// `DESCRIPTIVE_LINKS` is true, labelled links show their label alone; KNOWN
/// tells whether a reference label is defined outside SOURCE.
/// None when SOURCE holds no table.
pub(crate) fn grid(source: &str, width: usize, descriptive_links: bool, known: &dyn Fn(&str) -> bool, columns: &dyn Fn(char) -> usize) -> Option<Grid> {
    let body_start = super::FrontMatter::read(source).end();
    let mut table = read(&source[body_start..], known);
    if table.rows.is_empty() {
        return None;
    }
    table.rows = table.rows.into_iter().map(|row| row.into_iter().map(|cell| shown(cell, descriptive_links)).collect()).collect();
    let rows = &table.rows;
    let width = width.max(6);
    let count = rows.iter().map(Vec::len).max().unwrap_or(0).max(1);
    let minimum = rows.iter().flatten().flat_map(|c| c.text.chars().map(columns)).max().unwrap_or(0).max(2);
    let natural: Vec<usize> = (0..count).map(|i| rows.iter().filter_map(|r| r.get(i))
        .map(|cell| text_width(&cell.text, columns)).max().unwrap_or(0).max(minimum)).collect();
    let panel = ((width + GAP) / (minimum + GAP)).max(1);
    let mut out = Out::default();
    for (n, wants) in natural.chunks(panel).enumerate() {
        if n > 0 {
            out.grid.text.push('\n');
        }
        let widths = share(wants, width, minimum);
        draw(&mut out, &table, n * panel, &widths, columns);
    }
    let Out { mut grid, mut spans, .. } = out;
    if !source.ends_with('\n') {
        grid.text.pop();
    }
    spans.push(Span { start: 0, end: grid.text.len(), kind: Kind::Table, depth: 0 });
    grid.runs = runs(&spans);
    grid.natural_width = drawn_width(&natural);
    for (_, start) in grid.links.iter_mut().chain(&mut grid.pieces) {
        *start += body_start;
    }
    Some(grid)
}

fn text_width(text: &str, columns: &dyn Fn(char) -> usize) -> usize {
    text.chars().map(columns).sum()
}

/// The columns a panel with columns of WIDTHS takes.
fn drawn_width(widths: &[usize]) -> usize {
    widths.iter().sum::<usize>() + GAP * widths.len().saturating_sub(1)
}

/// A grid being drawn, and the spans its runs come from.
#[derive(Default)]
struct Out {
    grid: Grid,
    spans: Vec<Span>,
    // CELL(Plain)
    #[cfg(test)]
    visits: std::cell::Cell<usize>,
}

impl Out {
    /// COLUMNS blanks up to the column END, a stop when the line's text so
    /// far is UNEVEN: not ASCII, so maybe not as wide as its columns.
    fn blanks(&mut self, columns: usize, end: usize, uneven: bool) {
        let start = self.grid.text.len();
        self.grid.text.extend(std::iter::repeat_n(' ', columns));
        if uneven && columns > 0 {
            self.grid.stops.push((start..self.grid.text.len(), end));
        }
    }

    /// The line from START ruled below, its blanks up to its panel's edge
    /// written: no other line has blanks at its end.
    fn rule(&mut self, start: usize) {
        self.grid.rules.push(start..self.grid.text.len());
    }

    /// PIECE of CELL, a HEADER's or not, with its runs and links.
    fn piece(&mut self, cell: &Cell, piece: &Range<usize>, cursors: &mut [RangeCursor; 3], header: bool) {
        let at = self.grid.text.len();
        self.grid.text.push_str(&cell.text[piece.clone()]);
        let placed = |start: usize, end: usize| {
            #[cfg(test)]
            self.visits.set(self.visits.get() + 1);
            let (start, end) = (start.max(piece.start), end.min(piece.end));
            (start < end).then(|| start - piece.start + at..end - piece.start + at)
        };
        let [runs, links, pieces] = cursors;
        let bounds = |(_, range): &(usize, Range<usize>)| (range.start, range.end);
        for run in runs.over(&cell.runs, piece, |r| (r.start, r.end)) {
            let Some(Range { start, end }) = placed(run.start, run.end) else { continue };
            // Innermost first: the first kind deepest.
            self.spans.extend((INLINE..).zip(run.kinds.iter().rev()).map(|(depth, &kind)| Span { start, end, kind, depth }));
        }
        if header {
            self.spans.push(Span { start: at, end: self.grid.text.len(), kind: Kind::TableHeader, depth: HEADER });
        }
        self.grid.links.extend(links.over(&cell.links, piece, bounds).filter_map(|(source, r)| Some((placed(r.start, r.end)?, *source))));
        self.grid.pieces.extend(pieces.over(&cell.pieces, piece, bounds).filter_map(|(source, r)| {
            Some((placed(r.start, r.end)?, source + piece.start.saturating_sub(r.start)))
        }));
    }
}

/// The columns of TABLE from FIRST with WIDTHS, as one panel, a rule
/// between each two of its rows.
fn draw(out: &mut Out, table: &Table, first: usize, widths: &[usize], columns: &dyn Fn(char) -> usize) {
    let cells = |row: &[Cell]| -> Vec<Vec<Range<usize>>> {
        widths.iter().enumerate().map(|(k, &w)| row.get(first + k).map_or_else(Vec::new, |cell| wrap(&cell.text, w, columns))).collect()
    };
    let wrapped: Vec<_> = table.rows.iter().map(|row| cells(row)).collect();
    let height = |lines: &[Vec<Range<usize>>]| lines.iter().map(Vec::len).max().unwrap_or(0).max(1);
    let mut cursors = vec![<[RangeCursor; 3]>::default(); widths.len()];
    for (r, (row, lines)) in table.rows.iter().zip(&wrapped).enumerate() {
        for RangeCursor { next, active } in cursors.iter_mut().flatten() {
            *next = 0;
            active.clear();
        }
        let last = height(lines) - 1;
        for l in 0..=last {
            let start = out.grid.text.len();
            // Blanks wait for the text after them.
            let (mut blanks, mut left, mut uneven) = (0, 0, false);
            for (k, &w) in widths.iter().enumerate() {
                let (cell, piece) = (row.get(first + k), lines[k].get(l));
                let room = w.saturating_sub(cell.zip(piece).map_or(0, |(cell, piece)| text_width(&cell.text[piece.clone()], columns)));
                let before = match table.aligns.get(first + k) {
                    Some(Alignment::Right) => room,
                    Some(Alignment::Center) => room / 2,
                    _ => 0,
                };
                blanks += before;
                if let Some((cell, piece)) = cell.zip(piece).filter(|(_, piece)| !piece.is_empty()) {
                    out.blanks(std::mem::take(&mut blanks), left + before, uneven);
                    out.piece(cell, piece, &mut cursors[k], r == 0);
                    uneven |= !cell.text[piece.clone()].is_ascii();
                }
                blanks += room - before + GAP;
                left += w + GAP;
            }
            if l == last && (r == 0 || r + 1 < table.rows.len()) {
                out.blanks(blanks - GAP, left - GAP, uneven);
                out.rule(start);
            }
            out.grid.text.push('\n');
        }
    }
}

/// CELL as it reads rendered, its width what it shows: the marks around
/// its inline elements (emphasis, strike, code) left out, as
/// `romacs-markdown-hide-markup` hides them, and when `DESCRIPTIVE_LINKS`
/// is true, each labelled link's parser-owned syntax ranges left out.
fn shown(cell: Cell, descriptive_links: bool) -> Cell {
    let hidden = |r: &Run| {
        r.kinds.first() == Some(&Kind::Markup)
            && matches!(r.kinds.get(1), Some(Kind::Emphasis | Kind::Strong | Kind::Strike | Kind::Code))
    };
    let mut drops: Vec<Range<usize>> = cell.runs.iter().filter(|r| hidden(r)).map(|r| r.start..r.end).collect();
    if descriptive_links {
        drops.extend(cell.link_hide.iter().cloned());
    }
    if drops.is_empty() {
        return cell;
    }
    if !drops.is_sorted_by_key(|d| d.start) {
        drops.sort_unstable_by_key(|d| d.start);
    }
    // Where each byte of the cell lands in what it shows.
    let mut text = String::with_capacity(cell.text.len());
    let mut moved = vec![0; cell.text.len() + 1];
    let mut drop_idx = 0;
    let source = cell.pieces.first().map_or(0, |(source, _)| *source);
    let mut pieces: Vec<(usize, Range<usize>)> = Vec::new();
    for (at, c) in cell.text.char_indices() {
        moved[at] = text.len();
        while drop_idx < drops.len() && drops[drop_idx].end <= at {
            drop_idx += 1;
        }
        if drops.get(drop_idx).is_none_or(|d| d.start > at) {
            let start = text.len();
            text.push(c);
            match pieces.last_mut() {
                Some((from, piece)) if *from + piece.len() == source + at => piece.end = text.len(),
                _ => pieces.push((source + at, start..text.len())),
            }
        }
    }
    moved[cell.text.len()] = text.len();
    let runs = cell.runs.into_iter().filter(|r| !hidden(r))
        .filter_map(|r| (moved[r.start] < moved[r.end]).then(|| Run { start: moved[r.start], end: moved[r.end], kinds: r.kinds }))
        .collect();
    let links = cell.links.into_iter().filter_map(|(source, r)| {
        (moved[r.start] < moved[r.end]).then(|| (source, moved[r.start]..moved[r.end]))
    }).collect();
    Cell { text, runs, link_hide: Vec::new(), links, pieces }
}

/// Widths for columns wanting NATURAL within WIDTH: each MINIMUM, then a
/// column at a time one more while room is left and it wants more.
fn share(natural: &[usize], width: usize, minimum: usize) -> Vec<usize> {
    let mut widths = vec![minimum; natural.len()];
    let mut room = width.saturating_sub(drawn_width(&widths));
    while room > 0 && widths != natural {
        for (w, &n) in widths.iter_mut().zip(natural) {
            if room > 0 && *w < n {
                *w += 1;
                room -= 1;
            }
        }
    }
    widths
}

/// TEXT cut into lines of at most WIDTH columns, as byte ranges: a cut
/// goes after the last space that fits, else where the line is full; a
/// character wider than a line has one to itself. No line ends in the
/// spaces it is cut at, nor do they need room in it.
fn wrap(text: &str, width: usize, columns: &dyn Fn(char) -> usize) -> Vec<Range<usize>> {
    let mut lines = Vec::new();
    let (mut start, mut used, mut space) = (0usize, 0usize, None::<usize>);
    for (at, c) in text.char_indices() {
        let w = columns(c);
        if c != ' ' && used > 0 && used + w > width {
            let cut = space.filter(|&s| s > start).unwrap_or(at);
            lines.push(start..cut);
            used = text[cut..at].chars().map(columns).sum();
            start = cut;
            space = None;
            // What the cut kept may still leave no room for this character.
            if used > 0 && used + w > width {
                lines.push(start..at);
                start = at;
                used = 0;
            }
        }
        used += w;
        if c == ' ' {
            space = Some(at + 1);
        }
    }
    lines.push(start..text.len());
    for line in &mut lines {
        line.end = line.start + text[line.clone()].trim_end_matches(' ').len();
    }
    lines
}

/// Why a source has no aligned table.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Unaligned {
    NoTable,
    /// Row ROW, the header the first, has cells past the header's last,
    /// which the parser drops.
    ExtraCells { row: usize },
}

/// SOURCE, a pipe table, with its columns aligned: each cell padded to its
/// column's widest as COLUMNS counts characters, on the side its delimiter
/// row's colons say, and the delimiter row as wide. The source's other
/// lines (around the table) are left out.
pub(crate) fn align(source: &str, columns: &dyn Fn(char) -> usize) -> Result<String, Unaligned> {
    let source = &source[super::FrontMatter::read(source).end()..];
    let (aligns, rows) = align_rows(source)?;
    let count = aligns.len();
    let width = |s: &str| s.chars().map(columns).sum::<usize>();
    let widths: Vec<usize> = (0..count)
        .map(|i| rows.iter().filter_map(|r| r.get(i)).map(|c| width(c)).max().unwrap_or(0).max(3))
        .collect();
    let mut out = String::new();
    let line = |cells: Vec<String>| format!("| {} |\n", cells.join(" | "));
    for (r, row) in rows.iter().enumerate() {
        let cells = (0..count)
            .map(|i| {
                let text = row.get(i).map_or("", String::as_str);
                let pad = widths[i].saturating_sub(width(text));
                match aligns.get(i).copied().unwrap_or(Alignment::None) {
                    Alignment::Right => format!("{}{text}", " ".repeat(pad)),
                    Alignment::Center => format!("{}{text}{}", " ".repeat(pad / 2), " ".repeat(pad - pad / 2)),
                    _ => format!("{text}{}", " ".repeat(pad)),
                }
            })
            .collect();
        out.push_str(&line(cells));
        if r == 0 {
            let rule = widths
                .iter()
                .enumerate()
                .map(|(i, &w)| match aligns.get(i).copied().unwrap_or(Alignment::None) {
                    Alignment::Left => format!(":{}", "-".repeat(w - 1)),
                    Alignment::Right => format!("{}:", "-".repeat(w - 1)),
                    Alignment::Center => format!(":{}:", "-".repeat(w - 2)),
                    Alignment::None => "-".repeat(w),
                })
                .collect();
            out.push_str(&line(rule));
        }
    }
    Ok(out)
}

/// Alignments and trimmed cell texts of SOURCE's first table, in one parse.
fn align_rows(source: &str) -> Result<(Vec<Alignment>, Vec<Vec<String>>), Unaligned> {
    let mut aligns = None;
    let mut rows: Vec<Vec<String>> = Vec::new();
    let mut in_table = false;
    let mut cells_end = 0;
    for (event, range) in Parser::new_ext(source, super::spans::options()).into_offset_iter() {
        match event {
            Event::Start(Tag::Table(a)) if aligns.is_none() => {
                aligns = Some(a);
                in_table = true;
            }
            Event::End(TagEnd::Table) if in_table => break,
            Event::Start(Tag::TableHead | Tag::TableRow) if in_table => rows.push(Vec::new()),
            Event::Start(Tag::TableCell) if in_table => {
                cells_end = range.end;
                if let Some(row) = rows.last_mut() {
                    row.push(cell_text(source, range).1);
                }
            }
            Event::End(TagEnd::TableRow) if in_table => {
                // Only the last cell's closing pipe may follow it.
                let rest = source[cells_end..range.end].trim_matches([' ', '\t', '\r', '\n', '\x0b', '\x0c']);
                if !rest.strip_prefix('|').unwrap_or(rest).is_empty() {
                    return Err(Unaligned::ExtraCells { row: rows.len() });
                }
            }
            _ => {}
        }
    }
    Ok((aligns.ok_or(Unaligned::NoTable)?, rows))
}

/// SOURCE's first table, each cell with its inline runs and links; without
/// rows when SOURCE holds none.
fn read(source: &str, known: &dyn Fn(&str) -> bool) -> Table {
    let parsed = spans_with(source, false, known);
    let links = parsed.links.into_iter().map(|(range, _)| range).collect();
    let mut cells = Cells { source, runs: runs(&parsed.spans), link_hide: parsed.link_hide, links, cursors: [0; 3] };
    let mut table = Table { aligns: Vec::new(), rows: Vec::new() };
    let mut in_table = false;
    for (event, range) in Parser::new_ext(source, super::spans::options()).into_offset_iter() {
        match event {
            Event::Start(Tag::Table(aligns)) => {
                table.aligns = aligns;
                in_table = true;
            }
            Event::End(TagEnd::Table) => break,
            Event::Start(Tag::TableHead | Tag::TableRow) if in_table => table.rows.push(Vec::new()),
            Event::Start(Tag::TableCell) if in_table => {
                if let Some(row) = table.rows.last_mut() {
                    row.push(cells.cell(range));
                }
            }
            _ => {}
        }
    }
    table
}

/// Trimmed body range and tab-expanded text of a table cell at RANGE.
fn cell_text(source: &str, range: Range<usize>) -> (Range<usize>, String) {
    let raw = &source[range.clone()];
    let lead = raw.len() - raw.trim_start().len();
    let body = (range.start + lead)..(range.start + lead + raw.trim().len());
    (body.clone(), source[body].replace('\t', " "))
}

/// A source's runs, link syntax and links, each ascending, and how far the
/// cells read so far reach into them.
struct Cells<'a> {
    source: &'a str,
    runs: Vec<Run>,
    link_hide: Vec<Range<usize>>,
    links: Vec<Range<usize>>,
    cursors: [usize; 3],
}

impl Cells<'_> {
    /// The cell at RANGE of the source, trimmed.
    fn cell(&mut self, range: Range<usize>) -> Cell {
        let (body, text) = cell_text(self.source, range);
        let [runs, hide, links] = &mut self.cursors;
        Cell {
            pieces: vec![(body.start, 0..text.len())],
            text,
            runs: slice_runs(&self.runs, runs, &body),
            link_hide: slice_ranges(&self.link_hide, hide, &body),
            links: slice_ranges(&self.links, links, &body).into_iter().map(|r| (body.start + r.start, r)).collect(),
        }
    }
}

/// Start-ordered ranges over successive nonempty pieces. An autolink can
/// end inside an outer link, so each active range expires independently.
#[derive(Clone, Default)]
struct RangeCursor {
    next: usize,
    active: Vec<usize>,
}

impl RangeCursor {
    fn over<'a, T>(&'a mut self, ranges: &'a [T], piece: &Range<usize>, bounds: impl Fn(&T) -> (usize, usize)) -> impl Iterator<Item = &'a T> {
        self.active.retain(|&i| bounds(&ranges[i]).1 > piece.start);
        for range in &ranges[self.next..] {
            let (start, end) = bounds(range);
            if start >= piece.end { break; }
            if end > piece.start { self.active.push(self.next); }
            self.next += 1;
        }
        self.active.iter().map(|&i| &ranges[i])
    }
}

/// Inline runs from sorted disjoint ALL intersecting BODY, advancing CURSOR.
fn slice_runs(all: &[Run], cursor: &mut usize, body: &Range<usize>) -> Vec<Run> {
    if *cursor > 0 && all[*cursor - 1].end > body.start {
        *cursor = all.partition_point(|r| r.end <= body.start);
    }
    *cursor += all[*cursor..].iter().take_while(|r| r.end <= body.start).count();
    all[*cursor..].iter().take_while(|r| r.start < body.end).filter_map(|r| {
        let kinds: Vec<Kind> = r.kinds.iter().copied().filter(|k| !matches!(k, Kind::Table | Kind::TableHeader)).collect();
        (!kinds.is_empty()).then(|| Run {
            start: r.start.max(body.start) - body.start,
            end: r.end.min(body.end) - body.start,
            kinds,
        })
    }).collect()
}

/// Ranges from sorted disjoint RANGES intersecting BODY, advancing CURSOR.
fn slice_ranges(ranges: &[Range<usize>], cursor: &mut usize, body: &Range<usize>) -> Vec<Range<usize>> {
    if *cursor > 0 && ranges[*cursor - 1].end > body.start {
        *cursor = ranges.partition_point(|r| r.end <= body.start);
    }
    while *cursor < ranges.len() && ranges[*cursor].end <= body.start {
        *cursor += 1;
    }
    let mut out = Vec::new();
    for r in &ranges[*cursor..] {
        if r.start >= body.end {
            break;
        }
        if r.end > body.start {
            out.push((r.start.max(body.start) - body.start)..(r.end.min(body.end) - body.start));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn narrow(_: char) -> usize {
        1
    }

    #[test]
    fn align_handles_alignments_tabs_front_matter_and_ragged_rows() {
        let src = "---\ntitle: t\n---\n\n| a | b\tc | d |\n|:---|---:|:---:|\n| 1 | 222 |\n";
        let aligned = align(src, &narrow).expect("table");
        assert_eq!(
            aligned,
            "| a   | b c |  d  |\n| :-- | --: | :-: |\n| 1   | 222 |     |\n"
        );
        assert_eq!(align("no table here\n", &narrow), Err(Unaligned::NoTable));
    }

    #[test]
    fn align_refuses_cells_past_the_header() {
        let table = |row: &str| align(&format!("| A | B |\n|---|---|\n| 1 | 2 |\n{row}\n"), &narrow);
        for row in ["| x | y | KEEP |", "| x | y | KEEP", "x | y | KEEP", "| x | y | |", "| x | y | \u{a0}"] {
            assert_eq!(table(row), Err(Unaligned::ExtraCells { row: 3 }), "{row}");
        }
        for (row, aligned) in [
            ("| x | y\\|z |", "| x   | y\\|z |"),
            ("| x |", "| x   |     |"),
            ("| x | y", "| x   | y   |"),
            ("x | y |  ", "| x   | y   |"),
        ] {
            let text = table(row).expect(row);
            assert_eq!(text.lines().last(), Some(aligned), "{row}");
        }
    }

    #[test]
    fn wrapped_pieces_take_their_runs_in_one_walk() {
        let runs: Vec<Run> = [(0, 2), (2, 9), (12, 14), (20, 30)]
            .map(|(start, end)| Run { start, end, kinds: vec![Kind::Strong] }).into();
        let mut cursor = RangeCursor::default();
        for piece in [0..4, 4..8, 8..13, 13..14, 14..20, 20..25, 25..30, 30..31, 31..32] {
            let over: Vec<&Run> = runs.iter().filter(|r| r.start < piece.end && r.end > piece.start).collect();
            let before = cursor.next;
            let found: Vec<&Run> = cursor.over(&runs, &piece, |r| (r.start, r.end)).collect();
            assert_eq!(found, over, "{piece:?}");
            assert!(cursor.next >= before, "{piece:?}");
        }
        assert_eq!(cursor.next, runs.len());
    }

    #[test]
    fn wrapped_grid_walks_links_and_source_pieces_once() {
        for count in [64, 128] {
            let source = format!("| [**abcdefghijklmnop** {}](/long) {}| b | c |\n|---|---|---|\n",
                                 "<xx:a> ".repeat(count), "**x** [y](/s) ".repeat(count));
            let mut table = read(&source, &|_| false);
            let row = &mut table.rows[0];
            *row = std::mem::take(row).into_iter().map(|cell| shown(cell, true)).collect();
            let cell = &table.rows[0][0];
            let cuts = wrap(&cell.text, 6, &narrow);
            assert!(cuts[0].end < cell.links[0].1.end);
            assert!(cell.links[1].1.end < cell.links[0].1.end);
            assert!(cuts[0].end < cell.pieces[0].1.end);
            assert!(cuts[0].end < cell.runs[0].end && cell.runs[0].kinds.contains(&Kind::Strong));

            let mut out = Out::default();
            draw(&mut out, &table, 0, &[6, 2, 2], &narrow);
            let scan = |ranges: &[(usize, Range<usize>)], source_pieces: bool| {
                let mut found = Vec::new();
                let mut at = 0;
                for (cut, line) in cuts.iter().zip(out.grid.text.lines()) {
                    for (source, range) in ranges {
                        let start = range.start.max(cut.start);
                        let end = range.end.min(cut.end);
                        if start < end {
                            let offset = if source_pieces { start - range.start } else { 0 };
                            found.push((at + start - cut.start..at + end - cut.start, source + offset));
                        }
                    }
                    at += line.len() + 1;
                }
                found
            };
            let first_cell_end = source.find("| b").expect("second column");
            let first_cell_pieces: Vec<_> = out.grid.pieces.iter()
                .filter(|(_, source)| *source < first_cell_end).cloned().collect();
            assert_eq!(out.grid.links, scan(&cell.links, false));
            assert_eq!(first_cell_pieces, scan(&cell.pieces, true));

            let visits = out.visits.get();
            eprintln!("{count} repetitions: {visits} placement visits");
            assert!(visits <= 20 * count, "{count} repetitions took {visits} placement visits");
        }
    }

    #[test]
    fn large_table_grid_and_align_preserve_inline_runs_and_links() {
        use std::fmt::Write;
        let mut src = String::from("| H1 | H2 | H3 | H4 |\n|---|---|---|---|\n");
        for i in 0..200 {
            let _ = writeln!(src, "| **b{i}** | `c{i}\\|x` | [l{i}](https://e.org/{i}) | ~~s{i}~~ |");
        }
        let g = grid(&src, 120, true, &|_| false, &narrow).expect("grid");
        assert!(g.text.contains("\nb0 "));
        assert!(g.text.contains("\nb199 "));
        assert!(g.text.contains(" l199 "));
        assert_eq!(g.links.len(), 200);
        assert!(!g.text.contains("https://e.org/199"));
        let a = align(&src, &narrow).expect("align");
        assert!(a.contains("**b199**"));
        assert!(a.contains("[l199](https://e.org/199)"));
    }
}
