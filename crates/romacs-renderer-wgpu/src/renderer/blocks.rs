//! Boxes behind the text (`TextBlock`): drawn over the windows' own
//! backgrounds and under the rows', an instance each, uploaded once and
//! kept with the picture. Text with no background of its own leaves its
//! cells bare over one, and each glyph is mixed with the colours it stands
//! on.

use std::hash::{DefaultHasher, Hash, Hasher};
use std::ops::Range;

use romacs_display_protocol::frame_glyphs::{FrameGlyph, FrameGlyphBuffer, GlyphRowRole, RoundBox, TextBlock};
use romacs_display_protocol::types::{Color, DisplayWindowId, Rect};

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

/// The boxes of a frame near the glyph last asked about, outer ones first.
/// Glyphs arrive row by row, so each row looks through the frame's boxes
/// once and its glyphs only through its own.
pub(super) struct RowBoxes<'f> {
    frame: &'f FrameGlyphBuffer,
    /// The window and the rows BOXES were picked for.
    row: Option<(DisplayWindowId, f32, f32)>,
    boxes: Vec<&'f TextBlock>,
}

impl<'f> RowBoxes<'f> {
    pub(super) fn new(frame: &'f FrameGlyphBuffer) -> Self {
        Self { frame, row: None, boxes: vec![] }
    }

    /// The boxes that may lie under GLYPH or its ink, REST the glyphs after
    /// it: none under the window's chrome.
    pub(super) fn under<'g>(&mut self, glyph: &FrameGlyph, rest: &(impl Iterator<Item = (usize, &'g FrameGlyph)> + Clone)) -> &[&'f TextBlock] {
        if self.frame.blocks.is_empty() { return &[]; }
        let Some((window, cell)) = text_cell(glyph) else { return &[] };
        let kept = self.row.is_some_and(|(of, top, bottom)| of == window && top <= cell.y - REACH && cell.bottom() + REACH <= bottom);
        if !kept { self.pick(window, row_extent(window, cell, rest.clone().map(|(_, glyph)| glyph))); }
        &self.boxes
    }

    /// Pick the boxes of WINDOW a row from TOP to BOTTOM may stand on.
    fn pick(&mut self, window: DisplayWindowId, (top, bottom): (f32, f32)) {
        let (top, bottom) = (top - REACH, bottom + REACH);
        crate::cost::add(crate::cost::ROW_BOX_PICKS, 1);
        self.boxes.clear();
        self.boxes.extend(self.frame.blocks.iter().filter(|block| block.window == window && top < block.bounds.bottom() && block.bounds.y < bottom));
        self.boxes.sort_by_key(|block| block.depth);
        self.row = Some((window, top, bottom));
    }
}

/// A text row's GLYPH's window and cell: None for the window's chrome.
fn text_cell(glyph: &FrameGlyph) -> Option<(DisplayWindowId, Rect)> {
    if glyph.row_role().is_none_or(GlyphRowRole::is_chrome) { return None; }
    glyph.window_id().zip(glyph.box_rect())
}

/// The top and bottom of the row of WINDOW that CELL starts, its other
/// glyphs, of whatever size, the first of REST: those that reach into it.
/// Rows that only touch, or overlap by less than a pixel, are two.
fn row_extent<'g>(window: DisplayWindowId, cell: Rect, rest: impl Iterator<Item = &'g FrameGlyph>) -> (f32, f32) {
    let mut extent = (cell.y, cell.bottom());
    for (of, cell) in rest.filter_map(text_cell) {
        if of != window || cell.y > extent.1 - 1.0 || cell.bottom() < extent.0 + 1.0 { break; }
        extent = (extent.0.min(cell.y), extent.1.max(cell.bottom()));
    }
    extent
}

/// The background of the window whose BOXES show behind GLYPH, when one does.
/// All its boxes name the same.
fn base_under(boxes: &[&TextBlock], glyph: &FrameGlyph) -> Option<Color> {
    let cell = glyph.box_rect().filter(|_| !boxes.is_empty())?;
    let shows = |block: &&&TextBlock| columns(block.bounds, block.clip).is_some_and(|shown| shown.intersects(&cell));
    boxes.iter().find(shows).map(|block| block.base)
}

/// Whether one of BOXES shows behind GLYPH, whose background is BG.
pub(super) fn behind(boxes: &[&TextBlock], glyph: &FrameGlyph, bg: Color) -> bool {
    base_under(boxes, glyph) == Some(bg)
}

/// Whether GLYPH paints none of BG, its background: it is its window's where
/// one of BOXES shows behind it, else FRAME's, which the frame clears to.
pub(super) fn bare(boxes: &[&TextBlock], glyph: &FrameGlyph, bg: Color, frame: Color) -> bool {
    base_under(boxes, glyph).unwrap_or(frame) == bg
}

/// INK, where a character over BOXES with the background BASE draws in
/// PARAMS' target, cut into parts that each stand on one colour.
pub(super) fn pieces(params: &FrameParams<'_>, boxes: &[&TextBlock], base: Color, ink: Rect) -> Vec<(Rect, Color)> {
    let mut pieces = vec![(ink, base)];
    for block in boxes.iter().filter(|block| block.base == base) {
        let bounds = placed(block, params);
        let Some(clip) = moved(Some(block.clip), params.offset).filter(|_| bounds.intersects(&ink)) else { continue };
        let rail = Rect::new(bounds.x, bounds.y, RAIL.min(bounds.width), bounds.height);
        for (rect, color) in [(bounds, block.fill), (rail, block.rail)] {
            let Some((rect, color)) = columns(rect, clip).zip(color) else { continue };
            pieces = pieces.into_iter().flat_map(|piece| repainted(piece, rect, color)).collect();
        }
    }
    pieces
}

/// The parts of PIECE, painted COLOR inside RECT and as it is outside.
fn repainted((piece, own): (Rect, Color), rect: Rect, color: Color) -> impl Iterator<Item = (Rect, Color)> {
    let across = |piece: Rect, from: f32, to: f32| Rect::new(from, piece.y, to - from, piece.height);
    let down = |piece: Rect, from: f32, to: f32| Rect::new(piece.x, from, piece.width, to - from);
    let (left, right) = (rect.x.clamp(piece.x, piece.right()), rect.right().clamp(piece.x, piece.right()));
    let (top, bottom) = (rect.y.clamp(piece.y, piece.bottom()), rect.bottom().clamp(piece.y, piece.bottom()));
    let inner = across(piece, left, right);
    [
        (across(piece, piece.x, left), own), (across(piece, right, piece.right()), own),
        (down(inner, piece.y, top), own), (down(inner, bottom, piece.bottom()), own),
        (down(inner, top, bottom), color),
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
        let TextBlock { window: _, depth, bounds, clip, radius: _, fill, edge: _, rail, base, within: _ } = block;
        let top = (bounds.y + REACH > segment.top).then(|| (bounds.y - origin).to_bits());
        let bottom = (bounds.bottom() - REACH < segment.bottom).then(|| (bounds.bottom() - origin).to_bits());
        (depth, top, bottom, [bounds.x, bounds.width, clip.x, clip.width].map(f32::to_bits)).hash(&mut h);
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

/// The boxes of one depth, and the parts any of them has: all their fills
/// are drawn, then their edges, then their rails.
#[derive(Clone)]
struct Depth {
    boxes: Range<u32>,
    parts: [bool; 3],
}

impl BoxLayers {
    /// The boxes of PARAMS' frame in its target.
    pub(super) fn of(params: &FrameParams<'_>) -> Self {
        let mut blocks: Vec<&TextBlock> = params.frame_glyphs.blocks.iter().collect();
        blocks.sort_by_key(|block| block.depth);
        let mut out = Self::default();
        for nested in blocks.chunk_by(|a, b| a.depth == b.depth) {
            let first = draw_count(&out.boxes);
            out.boxes.extend(nested.iter().map(|block| instance(block, params)));
            let has = |part: fn(&TextBlock) -> Option<Color>| nested.iter().any(|block| part(block).is_some());
            let parts = [has(|block| block.fill), has(|block| block.edge), has(|block| block.rail)];
            out.depths.push(Depth { boxes: first..draw_count(&out.boxes), parts });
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
    /// rails whole.
    fn draw(&self, ctx: &mut FramePassCtx<'_, '_>, opacity: f32) {
        let Some(upload) = &self.upload else { return };
        let share = f64::from(opacity);
        ctx.pass.set_blend_constant(wgpu::Color { r: share, g: share, b: share, a: share });
        ctx.pass.set_vertex_buffer(0, upload.buffer_slice());
        let pipelines = [ctx.pipes.box_fill(), ctx.pipes.box_edge(), ctx.pipes.box_rail()];
        for depth in &self.depths {
            for (pipeline, _) in pipelines.iter().zip(depth.parts).filter(|(_, has)| *has) {
                ctx.pass.set_pipeline(pipeline);
                ctx.pass.draw(QUAD_VERTICES, depth.boxes.clone());
            }
        }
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
/// windows' own, with BOXES between the two.
pub(super) fn draw_backgrounds(ctx: &mut FramePassCtx<'_, '_>, (rects, windows): (Option<&Upload>, u32), boxes: &BoxUploads) {
    let opacity = ctx.params.frame_glyphs.background_alpha;
    if boxes.depths.is_empty() {
        draw_background_quads(ctx, rects, opacity);
        return;
    }
    if let Some(rects) = rects { draw_background_range(ctx, rects, 0..windows, opacity); }
    boxes.draw(ctx, opacity);
    if let Some(rects) = rects { draw_background_range(ctx, rects, windows..rects.count, opacity); }
}
