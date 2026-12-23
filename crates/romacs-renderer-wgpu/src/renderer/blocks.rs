//! Boxes behind the text (`TextBlock`): drawn over the windows' own
//! backgrounds and under the rows'. Text with no background of its own
//! paints the window's in its cells, which would hide a box; over one its
//! cells stay bare, and its glyphs are blended with what they stand on.

use std::hash::{DefaultHasher, Hash, Hasher};

use romacs_display_protocol::frame_glyphs::{FrameGlyph, FrameGlyphBuffer, TextBlock};
use romacs_display_protocol::types::{Color, Point, Rect};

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

/// What a glyph with the window's background stands on.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) enum Ground {
    /// One colour, all over its cell.
    Even(Color),
    /// A box's side, corner or rail crosses its cell.
    Mixed,
}

/// Where a cell lies of a box.
#[derive(Clone, Copy, PartialEq)]
enum Lies { Outside, Inside, Across }

fn lies(cell: Rect, block: &TextBlock) -> Lies {
    let b = block.bounds;
    if !cell.intersects(&b) { return Lies::Outside; }
    let edge = if block.edge.is_some() { 1.0 } else { 0.0 };
    let left = if block.rail.is_some() { RAIL } else { edge };
    // A cell that ends where the box does is inside it.
    let slack = 0.01;
    let within = [(cell.x - left, cell.y - edge), (cell.right() + edge, cell.y - edge), (cell.x - left, cell.bottom() + edge), (cell.right() + edge, cell.bottom() + edge)]
        .into_iter().all(|(x, y)| {
            let (x, y) = (if x < b.x + b.width / 2.0 { x + slack } else { x - slack }, if y < b.y + b.height / 2.0 { y + slack } else { y - slack });
            b.contains_rounded(Point::new(x, y), block.radius)
        });
    if within { Lies::Inside } else { Lies::Across }
}

/// What GLYPH of FRAME, whose background is BG, stands on where a box
/// shows behind it; None where it paints its own.
pub(super) fn ground(frame: &FrameGlyphBuffer, glyph: &FrameGlyph, bg: Color) -> Option<Ground> {
    if frame.blocks.is_empty() { return None; }
    let (window, cell) = (glyph.window_id()?, glyph.box_rect()?);
    let mut ground = None;
    for block in frame.blocks.iter().filter(|block| block.window == window && block.base == bg) {
        ground = match (lies(cell, block), block.fill) {
            (Lies::Outside, _) => ground,
            (Lies::Across, _) => Some(Ground::Mixed),
            (Lies::Inside, Some(fill)) => Some(Ground::Even(fill)),
            (Lies::Inside, None) => ground.or(Some(Ground::Even(bg))),
        };
    }
    ground
}

/// KEY, a row's drawn from ORIGIN, and what the boxes of FRAME make of
/// SEGMENT, that row: a box's end out of the row's reach is not told, so
/// the rows inside a box that grows keep their keys.
pub(super) fn key(key: u64, frame: &FrameGlyphBuffer, segment: &Segment<'_>, origin: f32) -> u64 {
    let mut h = DefaultHasher::new();
    let mut met = false;
    for block in frame.blocks.iter().filter(|block| segment.meets(block.window, block.bounds)) {
        let TextBlock { window: _, bounds, clip: _, radius, fill, edge, rail, base } = block;
        let reach = radius + 1.0;
        let top = (bounds.y + reach > segment.top).then(|| (bounds.y - origin).to_bits());
        let bottom = (bounds.bottom() - reach < segment.bottom).then(|| (bounds.bottom() - origin).to_bits());
        (top, bottom, [bounds.x, bounds.width, *radius].map(f32::to_bits), edge.is_some(), rail.is_some()).hash(&mut h);
        for color in [fill.unwrap_or(*base), *base] { [color.r, color.g, color.b, color.a].map(f32::to_bits).hash(&mut h); }
        fill.is_some().hash(&mut h);
        met = true;
    }
    if !met { return key; }
    key.hash(&mut h);
    h.finish()
}

/// The boxes' vertices: fills and rails premultiplied, outlines straight.
#[derive(Default)]
pub(super) struct BlockVertices {
    pub(super) fills: Vec<RoundedRectVertex>,
    pub(super) edges: Vec<RoundedRectVertex>,
    pub(super) rails: Vec<RoundedRectVertex>,
}

/// R with its sides on whole device pixels at SCALE.
fn snapped(r: Rect, scale: f32) -> Rect {
    let snap = |v: f32| (v * scale).round() / scale;
    let (x, y) = (snap(r.x), snap(r.y));
    Rect::new(x, y, snap(r.right()) - x, snap(r.bottom()) - y)
}

/// PARAMS' frame's boxes, each cut to its window's text area.
pub(super) fn vertices(params: &FrameParams<'_>) -> BlockVertices {
    let mut out = BlockVertices::default();
    let (offset, scale) = (params.offset, params.device_scale.get());
    for block in &params.frame_glyphs.blocks {
        let Some(clip) = moved(Some(block.clip), offset) else { continue };
        let Some(b) = moved(Some(block.bounds), offset).map(|b| snapped(b, scale)) else { continue };
        let add = |to: &mut Vec<RoundedRectVertex>, color: Option<Color>, border: f32, clip: Rect| {
            let Some(color) = color else { return };
            let start = to.len();
            add_rounded_rect(to, b.x, b.y, b.width, b.height, border, block.radius, &color);
            clip_new_rounded_vertices(to, start, Some(&clip));
        };
        add(&mut out.fills, block.fill, 0.0, clip);
        add(&mut out.edges, block.edge, 1.0 / scale, clip);
        let width = (b.x + RAIL).min(clip.right()) - b.x.max(clip.x);
        if width > 0.0 { add(&mut out.rails, block.rail, 0.0, Rect::new(b.x.max(clip.x), clip.y, width, clip.height)); }
    }
    out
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
        let boxes = vertices(ctx.params);
        if super::is_opaque(opacity) { self.draw_block_layer(ctx, PassPipelines::rounded_fill, &boxes.fills); } else {
            self.draw_background_rounded_rects(ctx, &boxes.fills, opacity);
        }
        self.draw_block_layer(ctx, PassPipelines::rounded_rect, &boxes.edges);
        self.draw_block_layer(ctx, PassPipelines::rounded_fill, &boxes.rails);
        if let Some(rects) = rects { draw_background_range(ctx, rects, windows..rects.count, opacity); }
    }

    fn draw_block_layer(&mut self, ctx: &mut FramePassCtx<'_, '_>, pipeline: fn(&PassPipelines) -> &wgpu::RenderPipeline, vertices: &[RoundedRectVertex]) {
        let Some(upload) = self.arenas.rounded.upload(&self.device, &self.queue, vertices) else { return };
        ctx.pass.set_pipeline(pipeline(&ctx.pipes));
        ctx.pass.set_vertex_buffer(0, upload.buffer_slice());
        ctx.pass.draw(0..crate::vertex::draw_count(vertices), 0..1);
    }
}
