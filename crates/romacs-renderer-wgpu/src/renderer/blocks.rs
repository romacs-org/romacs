//! Boxes behind the text (`TextBlock`): drawn over the windows' own
//! backgrounds and under the rows', an instance each, uploaded once and
//! kept with the picture. Text with no background of its own leaves its
//! cells bare over one, and each glyph is mixed with the colours it stands
//! on.

use std::hash::{DefaultHasher, Hash, Hasher};
use std::ops::Range;

use romacs_display_protocol::frame_glyphs::{FrameGlyph, FrameGlyphBuffer, RoundBox, TextBlock};
use romacs_display_protocol::types::{Color, Rect};

use super::super::vertex::{BoxInstance, QUAD_VERTICES, draw_count};
use super::clip::moved;
use super::dynamic_buffer::{FrameVertexArena, VertexUpload};
use super::frame_pass::{FrameParams, FramePassCtx};
use super::glyph_pass::Upload;
use super::layer_backgrounds::{draw_background_quads, draw_background_range};
use super::rows::Segment;

/// How wide a block's rail is: `box.wgsl`'s too.
const RAIL: f32 = 3.0;
/// How far a row's ink may leave its cells.
const REACH: f32 = 8.0;

/// BOUNDS, a box's or its rail's, cut to the columns of CLIP, its text
/// area: a line number or a fringe beside them stands on no box. Its rows
/// are not cut, as the text rows' own clips do that where they draw, and
/// a kept row does not change as it nears one.
fn columns(bounds: Rect, clip: Rect) -> Option<Rect> {
    let (left, right) = (bounds.x.max(clip.x), bounds.right().min(clip.right()));
    (left < right).then(|| Rect::new(left, bounds.y, right - left, bounds.height))
}

/// Whether boxes may lie under GLYPH: none do under the window's chrome.
pub(super) fn on_boxes(glyph: &FrameGlyph) -> bool {
    glyph.row_role().is_some_and(|role| !role.is_chrome())
}

/// The boxes of FRAME that SEGMENT, a row of it, or its ink may stand on,
/// outer ones first.
pub(super) fn under_row<'f>(frame: &'f FrameGlyphBuffer, segment: &Segment<'_>) -> Vec<&'f TextBlock> {
    if frame.blocks.is_empty() || !segment.has_text() { return vec![]; }
    crate::cost::add(crate::cost::ROW_BOX_PICKS, 1);
    let reach = |b: Rect| Rect::new(b.x, b.y - REACH, b.width, b.height + 2.0 * REACH);
    let mut boxes: Vec<_> = frame.blocks.iter().filter(|block| segment.meets(block.window, reach(block.bounds))).collect();
    boxes.sort_by_key(|block| block.depth);
    boxes
}

/// Those of BOXES, its row's, GLYPH may stand on.
pub(super) fn under_glyph<'b, 'f>(boxes: &'b [&'f TextBlock], glyph: &FrameGlyph) -> &'b [&'f TextBlock] {
    if on_boxes(glyph) { boxes } else { &[] }
}

/// Those of BOXES that show behind GLYPH.
fn behind<'b>(boxes: &'b [&TextBlock], glyph: &FrameGlyph) -> impl Iterator<Item = &'b TextBlock> {
    let cell = glyph.box_rect().filter(|_| !boxes.is_empty());
    boxes.iter().copied().filter(move |block| {
        cell.zip(columns(block.bounds, block.clip)).is_some_and(|(cell, shown)| shown.intersects(&cell))
    })
}

/// The background of the window whose BOXES show in place of BG, GLYPH's
/// own: BG is the window's, or a selected row's, whose box is there itself,
/// under those of the row's tags.
pub(super) fn base_behind(boxes: &[&TextBlock], glyph: &FrameGlyph, bg: Color) -> Option<Color> {
    // All the boxes of a window name the same.
    let base = behind(boxes, glyph).next()?.base;
    let selected = || behind(boxes, glyph).any(|block| block.selected.is_some() && block.fill == Some(bg));
    (bg == base || selected()).then_some(base)
}

/// FG, the ink of GLYPH, as it draws over BOXES that show in place of its
/// background, in a window with the background BASE: it stands off a
/// selection's fill as far as it does off what that covers, so that no text
/// reads worse on the row at point. A tag's stands on the tag.
pub(super) fn ink(boxes: &[&TextBlock], glyph: &FrameGlyph, fg: Color, base: Option<Color>) -> Color {
    let Some(base) = base else { return fg };
    let filled = || behind(boxes, glyph).filter_map(|block| Some((block, block.fill?)));
    let Some((selection, on)) = filled().find(|(block, _)| block.selected.is_some()) else { return fg };
    if filled().any(|(block, _)| block.depth > selection.depth) { return fg; }
    let under = filled().filter(|(block, _)| block.selected.is_none()).last().map_or(base, |(_, fill)| fill);
    as_far_off(fg, under, on)
}

/// FG, lighter or darker by what keeps the contrast on ON it has on UNDER,
/// as far as there is any, in its own hue while that goes; as it is, where
/// ON gives it more.
fn as_far_off(fg: Color, under: Color, on: Color) -> Color {
    let light = |color: Color| 0.2126 * color.r + 0.7152 * color.g + 0.0722 * color.b;
    // Contrast is a ratio of these (WCAG's).
    let [ink, under, on] = [fg, under, on].map(|color| light(color) + 0.05);
    let (had, wanted) = (light(fg), ink * on / under - 0.05);
    let most = fg.r.max(fg.g).max(fg.b);
    if most <= 0.0 || (ink > under) != (wanted > had) { return fg; }
    let times = (wanted / had).clamp(0.0, 1.0 / most);
    // What a full channel leaves to go is white's to add.
    let white = ((wanted - had * times) / (1.0 - had * times).max(f32::EPSILON)).clamp(0.0, 1.0);
    let moved = |level: f32| { let level = level * times; level + (1.0 - level) * white };
    Color { r: moved(fg.r), g: moved(fg.g), b: moved(fg.b), a: fg.a }
}

/// Whether GLYPH paints none of BG, its background: BOXES show in its place
/// (`base_behind`), or, with none behind it, it is FRAME's, which the frame
/// clears to.
pub(super) fn bare(boxes: &[&TextBlock], glyph: &FrameGlyph, bg: Color, frame: Color) -> bool {
    base_behind(boxes, glyph, bg).is_some() || (bg == frame && behind(boxes, glyph).next().is_none())
}

/// INK, where a character over BOXES with the background BASE draws in
/// PARAMS' target, cut into parts that each stand on one colour.
pub(super) fn pieces(params: &FrameParams<'_>, boxes: &[&TextBlock], base: Color, ink: Rect) -> Vec<(Rect, Color)> {
    let mut pieces = vec![(ink, base)];
    let mut paint = |block: &TextBlock, bounds: Rect, color: Option<Color>| {
        let shown = moved(Some(block.clip), params.offset).filter(|_| bounds.intersects(&ink)).and_then(|clip| columns(bounds, clip));
        let Some((rect, color)) = shown.zip(color) else { return };
        pieces = std::mem::take(&mut pieces).into_iter().flat_map(|piece| repainted(piece, rect, color)).collect();
    };
    for nested in boxes.chunk_by(|a, b| a.depth == b.depth) {
        let boxes = || nested.iter().filter(|block| block.base == base).map(|block| (block, placed(block, params)));
        for (block, bounds) in boxes() { paint(block, bounds, block.fill); }
        for (block, bounds) in boxes() { paint(block, Rect { width: RAIL.min(bounds.width), ..bounds }, block.rail); }
    }
    pieces
}

/// The parts of PIECE, painted PAINT inside RECT and as it is outside.
pub(super) fn repainted<P: Copy>((piece, own): (Rect, P), rect: Rect, paint: P) -> impl Iterator<Item = (Rect, P)> {
    let across = |piece: Rect, from: f32, to: f32| Rect::new(from, piece.y, to - from, piece.height);
    let down = |piece: Rect, from: f32, to: f32| Rect::new(piece.x, from, piece.width, to - from);
    let (left, right) = (rect.x.clamp(piece.x, piece.right()), rect.right().clamp(piece.x, piece.right()));
    let (top, bottom) = (rect.y.clamp(piece.y, piece.bottom()), rect.bottom().clamp(piece.y, piece.bottom()));
    let inner = across(piece, left, right);
    [
        (across(piece, piece.x, left), own), (across(piece, right, piece.right()), own),
        (down(inner, piece.y, top), own), (down(inner, bottom, piece.bottom()), own),
        (down(inner, top, bottom), paint),
    ].into_iter().filter(|(rect, _)| rect.width > 0.0 && rect.height > 0.0)
}

/// KEY, a row's drawn from ORIGIN, and what the boxes of FRAME make of
/// SEGMENT, that row: where a box ends out of the row's reach is not told,
/// so the rows inside a box that grows keep their keys.
pub(super) fn key(key: u64, frame: &FrameGlyphBuffer, segment: &Segment<'_>, origin: f32) -> u64 {
    let mut h = DefaultHasher::new();
    let mut met = false;
    for block in frame.blocks.iter().filter(|block| segment.meets(block.window, block.bounds)) {
        // Its corners and outline are drawn apart from the rows.
        let TextBlock { window: _, depth, bounds, clip, radius: _, fill, edge: _, rail, base, within: _, selected } = block;
        let top = (bounds.y + REACH > segment.top).then(|| (bounds.y - origin).to_bits());
        let bottom = (bounds.bottom() - REACH < segment.bottom).then(|| (bounds.bottom() - origin).to_bits());
        (depth, selected.is_some(), top, bottom, [bounds.x, bounds.width, clip.x, clip.width].map(f32::to_bits)).hash(&mut h);
        for color in [*fill, *rail, Some(*base)] {
            color.map(|color| [color.r, color.g, color.b, color.a].map(f32::to_bits)).hash(&mut h);
        }
        met = true;
    }
    if !met { return key; }
    key.hash(&mut h);
    h.finish()
}

/// BLOCK's box in PARAMS' target (`snapped`).
fn placed(block: &TextBlock, params: &FrameParams<'_>) -> Rect { snapped(block.bounds, params) }

/// B in PARAMS' target, its sides on whole device pixels, one apart at least.
fn snapped(b: Rect, params: &FrameParams<'_>) -> Rect {
    let ((dx, dy), scale) = (params.offset, params.device_scale.get());
    let snap = |v: f32| (v * scale).round() / scale;
    let (x, y) = (snap(b.x + dx), snap(b.y + dy));
    Rect::new(x, y, (snap(b.right() + dx) - x).max(1.0 / scale), (snap(b.bottom() + dy) - y).max(1.0 / scale))
}

/// OUTER in PARAMS' target less the outline it has, and its corners' radius.
fn inside(outer: &RoundBox, params: &FrameParams<'_>) -> (Rect, f32) {
    let (b, edge) = (snapped(outer.bounds, params), if outer.edge { 1.0 / params.device_scale.get() } else { 0.0 });
    (Rect::new(b.x + edge, b.y + edge, b.width - 2.0 * edge, b.height - 2.0 * edge), (outer.radius - edge).max(0.0))
}

/// A frame's boxes, outer ones first, and which of them nest as deep.
#[derive(Default)]
pub(super) struct BoxLayers {
    boxes: Vec<BoxInstance>,
    depths: Vec<Depth>,
}

/// The boxes of one depth, the selections last, and the parts any of them
/// has: all their fills are drawn, then their edges, then their rails.
#[derive(Clone)]
struct Depth {
    level: u8,
    boxes: Range<u32>,
    /// The first of the selections.
    selected: u32,
    parts: [bool; 3],
}

impl BoxLayers {
    /// BLOCKS, of PARAMS' frame, in its target.
    pub(super) fn of(blocks: &[TextBlock], params: &FrameParams<'_>) -> Self {
        let mut blocks: Vec<&TextBlock> = blocks.iter().collect();
        blocks.sort_by_key(|block| (block.depth, block.selected.is_some()));
        let mut out = Self::default();
        for nested in blocks.chunk_by(|a, b| a.depth == b.depth) {
            let first = draw_count(&out.boxes);
            out.boxes.extend(nested.iter().map(|block| instance(block, params)));
            let has = |part: fn(&TextBlock) -> Option<Color>| nested.iter().any(|block| part(block).is_some());
            let parts = [has(|block| block.fill), has(|block| block.edge), has(|block| block.rail)];
            let selected = first + draw_count(&nested[..nested.partition_point(|block| block.selected.is_none())]);
            out.depths.push(Depth { level: nested[0].depth, boxes: first..draw_count(&out.boxes), selected, parts });
        }
        out
    }

    /// Them uploaded to ARENA through QUEUE.
    pub(super) fn upload(&self, device: &wgpu::Device, queue: &wgpu::Queue, arena: &mut FrameVertexArena<BoxInstance>) -> BoxUploads {
        BoxUploads { upload: arena.upload(device, queue, &self.boxes), depths: self.depths.clone() }
    }
}

/// A frame's boxes in a vertex buffer.
#[derive(Default)]
pub(super) struct BoxUploads {
    upload: Option<VertexUpload>,
    depths: Vec<Depth>,
}

impl BoxUploads {
    /// Draw them in CTX's pass, their fills at OPACITY, their edges and
    /// rails whole. One of GLOWS as deep lies over the others as each part
    /// of them does, and under the selection.
    fn draw(&self, ctx: &mut FramePassCtx<'_, '_>, glows: &Self, opacity: f32) {
        let share = f64::from(opacity);
        ctx.pass.set_blend_constant(wgpu::Color { r: share, g: share, b: share, a: share });
        for depth in &self.depths {
            let glow = glows.depths.iter().find(|glow| glow.level == depth.level);
            for part in 0..depth.parts.len() {
                let Some(glow) = glow else { self.draw_part(ctx, depth, part, depth.boxes.clone()); continue };
                self.draw_part(ctx, depth, part, depth.boxes.start..depth.selected);
                glows.draw_part(ctx, glow, part, glow.boxes.clone());
                self.draw_part(ctx, depth, part, depth.selected..depth.boxes.end);
            }
        }
    }

    /// Draw PART, a fill, an edge or a rail, of BOXES, of DEPTH.
    fn draw_part(&self, ctx: &mut FramePassCtx<'_, '_>, depth: &Depth, part: usize, boxes: Range<u32>) {
        let Some(upload) = self.upload.as_ref().filter(|_| depth.parts[part] && !boxes.is_empty()) else { return };
        ctx.pass.set_vertex_buffer(0, upload.buffer_slice());
        ctx.pass.set_pipeline([ctx.pipes.box_fill(), ctx.pipes.box_edge(), ctx.pipes.box_rail()][part]);
        ctx.pass.draw(QUAD_VERTICES, boxes);
    }
}

/// BLOCK in PARAMS' target.
fn instance(block: &TextBlock, params: &FrameParams<'_>) -> BoxInstance {
    let sides = |b: Rect| [b.x, b.y, b.right(), b.bottom()];
    let (dx, dy) = params.offset;
    let clip = Rect { x: block.clip.x + dx, y: block.clip.y + dy, ..block.clip };
    let (within, inner) = block.within.map_or((Rect::new(0.0, 0.0, 0.0, 0.0), -1.0), |outer| inside(&outer, params));
    let paint = |color: Option<Color>| color.map_or([0; 4], |color| {
        let [r, g, b] = [color.r, color.g, color.b].map(Color::linear_component_to_srgb_u8);
        [r, g, b, Color::round_byte(color.a * 255.0)]
    });
    BoxInstance {
        bounds: sides(placed(block, params)), clip: sides(clip), within: sides(within), radii: [block.radius, inner],
        fill: paint(block.fill), edge: paint(block.edge), rail: paint(block.rail),
    }
}

/// Draw RECTS, the text rows' backgrounds, the first WINDOWS of them the
/// windows' own, with BOXES and the GLOWS of selections between the two.
pub(super) fn draw_backgrounds(ctx: &mut FramePassCtx<'_, '_>, (rects, windows): (Option<&Upload>, u32), (boxes, glows): (&BoxUploads, &BoxUploads)) {
    let opacity = ctx.params.frame_glyphs.background_alpha;
    if boxes.depths.is_empty() {
        draw_background_quads(ctx, rects, opacity);
        return;
    }
    if let Some(rects) = rects { draw_background_range(ctx, rects, 0..windows, opacity); }
    boxes.draw(ctx, glows, opacity);
    if let Some(rects) = rects { draw_background_range(ctx, rects, windows..rects.count, opacity); }
}
