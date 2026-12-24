//! Boxes behind the text (`TextBlock`): drawn over the windows' own
//! backgrounds and under the rows'. Text with no background of its own
//! paints the window's in its cells, which would hide a box; over one its
//! cells stay bare, and each glyph is drawn on the colours it stands on.

use std::hash::{DefaultHasher, Hash, Hasher};

use romacs_display_protocol::frame_glyphs::{FrameGlyph, FrameGlyphBuffer, GlyphRowRole, RoundBox, TextBlock};
use romacs_display_protocol::types::{Color, DisplayWindowId, Rect};

use super::super::vertex::RoundedRectVertex;
use super::{PassPipelines, WgpuRenderer};
use super::clip::{clip_new_rounded_vertices, moved};
use super::frame_pass::{FrameParams, FramePassCtx};
use super::geometry::add_rounded_rect;
use super::glyph_pass::Upload;
use super::layer_backgrounds::draw_background_range;
use super::rows::Segment;

/// How wide a block's rail is.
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

    /// The boxes that may lie under GLYPH or its ink: none under the
    /// window's chrome.
    pub(super) fn under(&mut self, glyph: &FrameGlyph) -> &[&'f TextBlock] {
        if self.frame.blocks.is_empty() || glyph.row_role().is_none_or(GlyphRowRole::is_chrome) { return &[]; }
        let Some((window, cell)) = glyph.window_id().zip(glyph.box_rect()) else { return &[] };
        let kept = self.row.is_some_and(|(of, top, bottom)| of == window && top <= cell.y - REACH && cell.bottom() + REACH <= bottom);
        if !kept { self.pick(window, cell); }
        &self.boxes
    }

    /// Pick the boxes of WINDOW a row and more around CELL, so that the smaller
    /// and larger characters of its row find theirs too.
    fn pick(&mut self, window: DisplayWindowId, cell: Rect) {
        let room = cell.height + REACH;
        let (top, bottom) = (cell.y - room, cell.bottom() + room);
        crate::cost::add(crate::cost::ROW_BOX_PICKS, 1);
        self.boxes.clear();
        self.boxes.extend(self.frame.blocks.iter().filter(|block| block.window == window && top < block.bounds.bottom() && block.bounds.y < bottom));
        self.boxes.sort_by_key(|block| block.depth);
        self.row = Some((window, top, bottom));
    }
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

/// The vertices of the boxes that nest as deep: fills and rails premultiplied, outlines straight.
#[derive(Default)]
pub(super) struct BlockVertices {
    pub(super) fills: Vec<RoundedRectVertex>,
    pub(super) edges: Vec<RoundedRectVertex>,
    pub(super) rails: Vec<RoundedRectVertex>,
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

/// PARAMS' frame's boxes by depth, each cut to its window's text area.
pub(super) fn vertices(params: &FrameParams<'_>) -> Vec<BlockVertices> {
    let mut depths: Vec<BlockVertices> = vec![];
    let (offset, scale) = (params.offset, params.device_scale.get());
    for block in &params.frame_glyphs.blocks {
        let Some(clip) = moved(Some(block.clip), offset) else { continue };
        let b = placed(block, params);
        let depth = usize::from(block.depth);
        if depths.len() <= depth { depths.resize_with(depth + 1, BlockVertices::default); }
        let out = &mut depths[depth];
        let draw = |to: &mut Vec<RoundedRectVertex>, (b, radius): (Rect, f32), color: Option<Color>, border: f32, clip: Rect| {
            let Some(color) = color else { return };
            let start = to.len();
            add_rounded_rect(to, b.x, b.y, b.width, b.height, border, radius, &color);
            clip_new_rounded_vertices(to, start, Some(&clip));
        };
        let add = |to: &mut Vec<RoundedRectVertex>, color, border, clip| draw(to, (b, block.radius), color, border, clip);
        // A square box in a round one is as much of that as lies in it.
        if let Some(outer) = block.within {
            let clip = Rect::new(b.x.max(clip.x), b.y.max(clip.y), b.right().min(clip.right()) - b.x.max(clip.x), b.bottom().min(clip.bottom()) - b.y.max(clip.y));
            if clip.width > 0.0 && clip.height > 0.0 { draw(&mut out.fills, inside(&outer, params), block.fill, 0.0, clip); }
        } else { add(&mut out.fills, block.fill, 0.0, clip); }
        add(&mut out.edges, block.edge, 1.0 / scale, clip);
        let width = (b.x + RAIL).min(clip.right()) - b.x.max(clip.x);
        if width > 0.0 { add(&mut out.rails, block.rail, 0.0, Rect::new(b.x.max(clip.x), clip.y, width, clip.height)); }
    }
    depths
}

impl WgpuRenderer {
    /// Draw RECTS, the text rows' backgrounds, the first WINDOWS of them
    /// the windows' own, with the frame's blocks between the two.
    pub(super) fn draw_backgrounds(&mut self, ctx: &mut FramePassCtx<'_, '_>, rects: Option<&Upload>, windows: u32) {
        let opacity = ctx.params.frame_glyphs.background_alpha;
        if ctx.params.frame_glyphs.blocks.is_empty() {
            super::layer_backgrounds::draw_background_quads(ctx, rects, opacity);
            return;
        }
        if let Some(rects) = rects { draw_background_range(ctx, rects, 0..windows, opacity); }
        for boxes in vertices(ctx.params) {
            if super::is_opaque(opacity) { self.draw_block_layer(ctx, PassPipelines::rounded_fill, &boxes.fills); } else {
                self.draw_background_rounded_rects(ctx, &boxes.fills, opacity);
            }
            self.draw_block_layer(ctx, PassPipelines::rounded_rect, &boxes.edges);
            self.draw_block_layer(ctx, PassPipelines::rounded_fill, &boxes.rails);
        }
        if let Some(rects) = rects { draw_background_range(ctx, rects, windows..rects.count, opacity); }
    }

    fn draw_block_layer(&mut self, ctx: &mut FramePassCtx<'_, '_>, pipeline: fn(&PassPipelines) -> &wgpu::RenderPipeline, vertices: &[RoundedRectVertex]) {
        let Some(upload) = self.arenas.rounded.upload(&self.device, &self.queue, vertices) else { return };
        ctx.pass.set_pipeline(pipeline(&ctx.pipes));
        ctx.pass.set_vertex_buffer(0, upload.buffer_slice());
        ctx.pass.draw(0..crate::vertex::draw_count(vertices), 0..1);
    }
}
