//! Where a window's blocks (`romacs_layout_input::Block`) show, worked out
//! from the rows it placed: a box takes its rows' tops and bottoms, and as
//! much of their width as its extent says. The rows know nothing of it.
use crate::color;
use romacs_display_protocol::display_rows::{DisplayRow, RowGlyph};
use romacs_display_protocol::frame_glyphs::Selected;
use romacs_display_protocol::{DisplayWindowId, Rect, RoundBox, TextBlock};
use romacs_layout_input::{Block, Extent, FaceHandle, Sides, WindowSnapshot};
use std::ops::Range;
use std::sync::Arc;

/// A placed row as a box needs it, in the frame's pixels.
pub(crate) struct Line {
    /// Its display bytes, its newline's too.
    pub(crate) bytes: Range<usize>,
    /// Its text's end, before a newline.
    pub(crate) text_end: usize,
    pub(crate) top: f32,
    pub(crate) bottom: f32,
    /// What of the row its boxes keep free around its glyphs.
    pub(crate) room: Around,
    /// Its pixel zero, its text's left edge unless a prefix comes first,
    /// and where its last character ends, each scrolled as it is.
    pub(crate) origin: f32,
    pub(crate) left: Option<f32>,
    pub(crate) right: f32,
    pub(crate) rtl: bool,
    /// Its glyphs, and whether they are not in the order of their bytes.
    pub(crate) row: Option<Arc<DisplayRow>>,
    pub(crate) reordered: bool,
}

/// Pixels free beside a row's glyphs, over them and under them.
#[derive(Clone, Copy)]
pub(crate) struct Around { pub(crate) sides: Sides, pub(crate) over: f32, pub(crate) under: f32 }

impl Line {
    /// How far a box that stands OUTSIDE inside its rows is from the sides of
    /// this one, whose room may have had to give way to its text.
    fn outside(&self, outside: Sides) -> Sides {
        let Sides { left, right, .. } = self.room.sides;
        Sides { left: outside.left.min(left), right: outside.right.min(right), ..outside }
    }

    /// Where the glyph that starts at BYTE is; none when no glyph does.
    fn glyph_at(&self, byte: usize) -> Option<f32> {
        let at = u32::try_from(byte.checked_sub(self.bytes.start)?).ok()?;
        self.row.as_ref()?.glyphs.iter().find(|glyph| glyph.byte == at).map(|glyph| self.origin + glyph.x)
    }
}

/// Less than a device pixel at any scale: a box is drawn one wide at least.
const HAIRLINE: f32 = 0.01;
/// Past any block's: a line between columns lies over the boxes of its rows.
const COLUMN_DEPTH: u8 = 8;

/// Where a line's byte starts, from the line's number and the byte.
type Edge<'a> = dyn FnMut(usize, usize) -> Result<f32, String> + 'a;

/// The boxes SNAPSHOT's blocks make in WINDOW, whose LINES show in AREA
/// after a line number GUTTER wide, each inside its rows by its OUTSIDE.
/// EDGE says where a byte inside a line is.
pub(crate) fn boxes(snapshot: &WindowSnapshot, outside: &[Sides], (window, area, gutter): (DisplayWindowId, Rect, f32), lines: &[Line], edge: &mut Edge<'_>) -> Result<Vec<TextBlock>, String> {
    let mut out = vec![];
    let mut round: Vec<(&Block, RoundBox)> = vec![];
    for (block, &outside) in snapshot.blocks.iter().zip(outside) {
        let first = lines.partition_point(|line| line.bytes.end <= block.bytes.start);
        let end = lines.partition_point(|line| line.bytes.start < block.bytes.end);
        if first >= end { continue; }
        let mut add = |bounds: Rect| {
            let made = text_block(snapshot, block, window, bounds, area);
            if made.shown().is_some() { out.push(made); }
        };
        if block.extent == Extent::Inline {
            for (at, line) in lines.iter().enumerate().take(end).skip(first) {
                for (left, right) in runs(line, at, &block.bytes, edge)? {
                    add(grown(block.bleed, (left, right), (line.top + line.room.over, line.bottom - line.room.under)));
                }
            }
            continue;
        }
        let outside = lines[first].outside(outside);
        let rows = tall((block, outside), lines, first..end);
        let width = match block.extent {
            Extent::Fit => fitted((block, outside), area, (gutter, first..end), lines, edge)?,
            Extent::Full | Extent::Inline => (area.x + gutter + f32::from(outside.left) + block.left, area.right() - f32::from(outside.right) - block.inset_right),
        };
        if width.0 >= width.1 { continue; }
        let mut whole = text_block(snapshot, block, window, grown((block.bleed.0, reach(block, lines, first..end)), width, rows), area);
        if whole.radius > 0.0 { round.push((block, RoundBox { bounds: whole.bounds, radius: whole.radius, edge: whole.edge.is_some() })); } else {
            whole.within = round.iter().rev().find(|(outer, _)| outer.depth < block.depth && holds(&outer.bytes, &block.bytes)).map(|(_, round)| *round);
        }
        // A row's line alone paints no box.
        if whole.shown().is_some() && (whole.fill.is_some() || whole.edge.is_some() || whole.rail.is_some()) { out.push(whole); }
        let start = if block.extent == Extent::Fit { lines[first].origin } else { area.x };
        out.extend(columns(snapshot, block, start + gutter + f32::from(lines[first].room.sides.left), &whole));
    }
    join_tiles(&mut out);
    Ok(out)
}

/// Make one box of the pieces of each selected tile among BLOCKS, where its
/// first is: text of many tiles has a stretch of each on every line, as wide
/// on each, and so a box of each. Pieces that make no rectangle, as of text
/// that wraps or is read both ways, stay as they are, over none but their own.
fn join_tiles(blocks: &mut Vec<TextBlock>) {
    let mut tiles: Vec<TextBlock> = vec![];
    // Of a tile its first piece stays, and becomes the whole.
    blocks.retain(|block| {
        if block.selected.is_none() { return true; }
        let above = tiles.iter_mut().find(|tile| tile.selected == block.selected && stands_on(tile.bounds, block.bounds));
        let Some(tile) = above else { tiles.push(*block); return true };
        tile.bounds.height = block.bounds.bottom() - tile.bounds.y;
        tile.radius = tile.radius.max(block.radius);
        false
    });
    for (block, tile) in blocks.iter_mut().filter(|block| block.selected.is_some()).zip(tiles) { *block = tile; }
}

/// Whether A stands on B, as wide, with nothing between: the two are one
/// rectangle.
fn stands_on(a: Rect, b: Rect) -> bool {
    let near = |a: f32, b: f32| (a - b).abs() < 0.5;
    near(a.x, b.x) && near(a.right(), b.right()) && a.y < b.y && b.y < a.bottom() + 0.5
}

fn holds(outer: &Range<usize>, inner: &Range<usize>) -> bool { outer.start <= inner.start && inner.end <= outer.end }

/// The lines between the columns of BLOCK, and the one along its bottom,
/// where its box is WHOLE and its text area's left edge is LEFT.
fn columns(snapshot: &WindowSnapshot, block: &Block, left: f32, whole: &TextBlock) -> Vec<TextBlock> {
    let line = |bounds: Rect, face: FaceHandle, within| {
        let fill = Some(color(snapshot.faces[face.0 as usize].foreground));
        TextBlock { depth: COLUMN_DEPTH, bounds, radius: 0.0, fill, edge: None, rail: None, within, selected: None, ..*whole }
    };
    let down = block.columns.iter().map(|column| Rect { x: left + column, width: HAIRLINE, ..whole.bounds })
        .filter(|line| line.x > whole.bounds.x && line.right() < whole.bounds.right())
        .filter_map(|bounds| Some(line(bounds, block.face?, None)));
    let round = whole.within.or((whole.radius > 0.0).then_some(RoundBox { bounds: whole.bounds, radius: whole.radius, edge: whole.edge.is_some() }));
    // From side to side of a table, though its own row is no wider than its text.
    let along = Rect { y: whole.bounds.bottom() - 1.0, height: HAIRLINE, ..round.map_or(whole.bounds, |round| round.bounds) };
    down.chain(block.rule.map(|face| line(along, face, round))).filter(|line| line.shown().is_some()).collect()
}

/// The top and bottom of BLOCK over the lines COVERED of LINES, past them
/// where it goes on beyond what the window shows, by more than its corners
/// and what it stands inside them; else inside them by its OUTSIDE.
fn tall((block, outside): (&Block, Sides), lines: &[Line], covered: Range<usize>) -> (f32, f32) {
    let (first, last) = (&lines[covered.start], &lines[covered.end - 1]);
    let [above_by, below_by] = block.bleed.1.map(|reach| block.radius + 2.0 + (-reach).max(0.0));
    let above = block.bytes.start < first.bytes.start || (block.open[0] && covered.start == 0);
    let below = block.bytes.end > last.bytes.end || (block.open[1] && covered.end == lines.len());
    (first.top + if above { -above_by } else { outside.top.into() }, last.bottom + if below { below_by } else { -f32::from(outside.bottom) })
}

/// The width of BLOCK as its widest line of COVERED has it: from its left,
/// or from its right where its text reads from there. The room beside a
/// line's text is in the box, but for what is OUTSIDE it.
fn fitted((block, outside): (&Block, Sides), area: Rect, (gutter, covered): (f32, Range<usize>), lines: &[Line], edge: &mut Edge<'_>) -> Result<(f32, f32), String> {
    let mut reach: Option<(f32, f32)> = None;
    let (left_of, right_of) = (f32::from(outside.left), f32::from(outside.right));
    for at in covered.clone() {
        let room = lines[at].room.sides;
        // Where its text starts is no matter to a line read from the left.
        if let Some(right) = reading_end(&lines[at], at, &block.bytes, edge)? {
            let right = right + f32::from(room.right) - right_of;
            reach = Some(reach.map_or((right, right), |(l, r)| (l.min(right), r.max(right))));
            continue;
        }
        for (left, right) in runs(&lines[at], at, &block.bytes, edge)? {
            let (left, right) = (left - f32::from(room.left) + left_of, right + f32::from(room.right) - right_of);
            reach = Some(reach.map_or((left, right), |(l, r)| (l.min(left), r.max(right))));
        }
    }
    let line = &lines[covered.start];
    let Some((left, right)) = reach else { return Ok((0.0, 0.0)) };
    Ok(if line.rtl {
        (left, area.right() + (line.origin - area.x) - right_of - block.left)
    } else { (line.origin + gutter + left_of + block.left, right) })
}

/// Where the text of BYTES ends on LINE, number AT, which is read from the
/// left; none for another line, or with none of the text on it.
fn reading_end(line: &Line, at: usize, bytes: &Range<usize>, edge: &mut Edge<'_>) -> Result<Option<f32>, String> {
    let (from, to) = (bytes.start.max(line.bytes.start), bytes.end.min(line.text_end));
    if from >= to || line.reordered || line.rtl { return Ok(None); }
    ending(line, at, to, edge).map(Some)
}

/// Where what comes before byte TO of LINE, number AT, ends.
fn ending(line: &Line, at: usize, to: usize, edge: &mut Edge<'_>) -> Result<f32, String> {
    if to == line.text_end { Ok(line.right) } else { starting(line, at, to, edge) }
}

/// Where byte BYTE of LINE, number AT, starts: its glyph says, else EDGE.
fn starting(line: &Line, at: usize, byte: usize, edge: &mut Edge<'_>) -> Result<f32, String> {
    line.glyph_at(byte).map_or_else(|| edge(at, byte), Ok)
}

/// The stretches of LINE, number AT, the text of BYTES takes, left to
/// right: one, unless the line is reordered.
fn runs(line: &Line, at: usize, bytes: &Range<usize>, edge: &mut Edge<'_>) -> Result<Vec<(f32, f32)>, String> {
    let (from, to) = (bytes.start.max(line.bytes.start), bytes.end.min(line.text_end));
    if from >= to { return Ok(vec![]); }
    if line.reordered && let Some(row) = &line.row { return Ok(reordered(line, row, &(from..to))); }
    let left = match line.left.filter(|_| from == line.bytes.start) { Some(left) => left, None => starting(line, at, from, edge)? };
    let right = ending(line, at, to, edge)?;
    Ok(if left < right { vec![(left, right)] } else { vec![] })
}

/// Each unbroken stretch of ROW's glyphs that show BYTES. A glyph of no
/// byte (a space, a side of a box) goes with the ones on both sides of it.
fn reordered(line: &Line, row: &DisplayRow, bytes: &Range<usize>) -> Vec<(f32, f32)> {
    let mut out: Vec<(f32, f32)> = vec![];
    let mut joined = false;
    for glyph in &*row.glyphs {
        if glyph.byte == RowGlyph::NO_BYTE { continue; }
        let inside = usize::try_from(glyph.byte).is_ok_and(|byte| bytes.contains(&(line.bytes.start + byte)));
        let (left, right) = (line.origin + glyph.x, line.origin + glyph.x + glyph.width);
        match out.last_mut() {
            Some(last) if inside && joined => last.1 = right,
            _ if inside => out.push((left, right)),
            _ => {}
        }
        joined = inside;
    }
    out
}

/// How far up and down BLOCK grows past the lines COVERED of LINES: over a
/// blank one alone.  Past the first or last one shown it would lose its edge.
/// One that paints a row's line alone covers no letter, and grows over text.
fn reach(block: &Block, lines: &[Line], covered: Range<usize>) -> [f32; 2] {
    let [up, down] = block.bleed.1;
    if block.face.is_none() && !block.edge && block.rail.is_none() { return [up, down]; }
    let least = |by: f32, line: Option<&Line>| if line.is_some_and(|line| line.text_end == line.bytes.start) { by } else { by.min(0.0) };
    [least(up, covered.start.checked_sub(1).map(|above| &lines[above])), least(down, lines.get(covered.end))]
}

/// The box on what a block covers, grown by its bleed, H on each side.
fn grown((h, [up, down]): (f32, [f32; 2]), (left, right): (f32, f32), (top, bottom): (f32, f32)) -> Rect {
    Rect::new(left - h, top - up, right - left + 2.0 * h, bottom - top + up + down)
}

/// BLOCK as BOUNDS paints it in WINDOW's text AREA. A face with the
/// default background fills nothing, as one that names none.
fn text_block(snapshot: &WindowSnapshot, block: &Block, window: DisplayWindowId, bounds: Rect, area: Rect) -> TextBlock {
    let faces = &snapshot.faces;
    let base = faces[0].background;
    let face = block.face.map(|face| &faces[face.0 as usize]);
    TextBlock {
        window, depth: block.depth, bounds, clip: area,
        radius: block.radius.min(bounds.width / 2.0).min(bounds.height / 2.0).max(0.0),
        fill: face.map(|face| face.background).filter(|&fill| fill != base).map(color),
        edge: face.filter(|_| block.edge).map(|face| color(face.foreground)),
        rail: block.rail.map(|rail| color(faces[rail.0 as usize].foreground)),
        base: color(base),
        within: None,
        selected: block.selected.map(|row| Selected { row, buffer: None }),
    }
}
