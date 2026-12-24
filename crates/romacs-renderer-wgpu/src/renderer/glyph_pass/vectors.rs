//! The vectors a pass's stretches draw over their rows' backgrounds and
//! under its text: reply tree connectors (`tree_connector`), then midline
//! rules (`rule`). They are made as their row is tessellated, so they are
//! kept, moved and uploaded with it.

use romacs_display_protocol::frame_glyphs::FrameGlyph;

use super::super::frame_pass::{FrameParams, FramePassCtx};
use super::super::layer_text::extend_moved_rects;
use super::super::rule::add_rule;
use super::super::tree_connector::add_tree_connector;
use super::uploads::{Upload, Uploading, upload};
use crate::vertex::{RectInstance, RoundedRectVertex};

/// One pass's stretch vectors, each kind in glyph order.
#[derive(Default)]
pub(in crate::renderer) struct StretchVectors {
    connectors: Vec<RoundedRectVertex>,
    rules: Vec<RectInstance>,
}

impl StretchVectors {
    /// Add what GLYPH of PARAMS' frame draws at SCALE, if it is a stretch.
    pub(super) fn push(&mut self, params: &FrameParams<'_>, scale: f32, glyph: &FrameGlyph) {
        add_tree_connector(&mut self.connectors, glyph, params.offset, scale);
        add_rule(&mut self.rules, params, glyph, scale);
    }

    /// Add OTHER's after these, each kind after its own, moved DY down.
    pub(super) fn extend_moved(&mut self, other: &Self, dy: f32) {
        self.connectors.extend(other.connectors.iter().map(|&vertex| moved_vertex(vertex, dy)));
        extend_moved_rects(&mut self.rules, &other.rules, dy);
    }

    /// The top and bottom of each thing it draws.
    pub(super) fn y_extents(&self) -> impl Iterator<Item = (f32, f32)> + '_ {
        let corners = self.connectors.iter().map(|vertex| (vertex.position[1], vertex.position[1]));
        corners.chain(self.rules.iter().map(|rect| (rect.bounds[1], rect.bounds[3])))
    }

    /// The bytes it holds.
    pub(super) fn bytes(&self) -> usize {
        size_of_val(&*self.connectors) + size_of_val(&*self.rules)
    }

    pub(super) fn upload(&self, (device, queue, arenas): Uploading<'_>) -> VectorUploads {
        VectorUploads {
            connectors: upload(device, queue, &mut arenas.rounded, &self.connectors),
            rules: upload(device, queue, &mut arenas.quad, &self.rules),
        }
    }
}

/// VERTEX and the box it is a corner of, moved DY down.
fn moved_vertex(vertex: RoundedRectVertex, dy: f32) -> RoundedRectVertex {
    let down = |[x, y]: [f32; 2]| [x, y + dy];
    RoundedRectVertex { position: down(vertex.position), rect_min: down(vertex.rect_min), rect_max: down(vertex.rect_max), ..vertex }
}

/// `StretchVectors` in vertex buffers.
#[derive(Default)]
pub(in crate::renderer) struct VectorUploads {
    connectors: Option<Upload>,
    rules: Option<Upload>,
}

impl VectorUploads {
    pub(in crate::renderer) fn draw(&self, ctx: &mut FramePassCtx<'_, '_>) {
        if let Some(connectors) = &self.connectors {
            connectors.draw_vertices(&mut ctx.pass, ctx.pipes.rounded_rect());
        }
        if let Some(rules) = &self.rules {
            rules.draw_quads(&mut ctx.pass, ctx.pipes.quad());
        }
    }
}
