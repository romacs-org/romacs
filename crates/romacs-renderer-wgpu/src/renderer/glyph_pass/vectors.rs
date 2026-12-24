//! The vectors a pass's stretches draw over their rows' backgrounds and
//! under its text: reply tree connectors (`tree_connector`), then midline
//! rules (`rule`).
//!
//! Both stand on whole device pixels, and where a row falls on them is told
//! by its place in the target alone: a row kept from its own origin rounds
//! otherwise at a scale such as 1.05. So a row keeps what its stretches
//! draw (`Mark`), and the vertices are made where the row is placed, once
//! for each frame assembled.

use romacs_display_protocol::frame_glyphs::{FrameGlyph, RuleStyle, TreeConnector};
use romacs_display_protocol::types::{Color, Rect};

use super::super::clip::moved;
use super::super::frame_pass::{FrameParams, FramePassCtx};
use super::super::rule::{add_rule, rule_reach};
use super::super::tree_connector::add_tree_connector;
use super::uploads::{Upload, Uploading, upload};
use crate::vertex::{RectInstance, RoundedRectVertex};

/// What one stretch draws besides its background, where it draws it: its
/// cell and clip in the target.
#[derive(Clone, Copy)]
pub(in crate::renderer) struct Mark {
    cell: Rect,
    clip: Option<Rect>,
    tree: Option<TreeConnector>,
    /// The rule and its face's foreground.
    rule: Option<(RuleStyle, Color)>,
    /// The top and bottom of all it may draw, wherever it is placed.
    reach: (f32, f32),
}

impl Mark {
    /// What GLYPH of PARAMS' frame draws at SCALE; None when it is no
    /// stretch or a plain one.
    pub(super) fn of(params: &FrameParams<'_>, scale: f32, glyph: &FrameGlyph) -> Option<Self> {
        let FrameGlyph::Stretch { x, y, width, height, clip_rect, face_id, tree, rule, .. } = glyph else { return None };
        let cell = Rect::new(x + params.offset.0, y + params.offset.1, *width, *height);
        // A connector is cut to its cell.
        let reaches = [tree.as_ref().map(|_| (cell.y, cell.bottom())), rule.map(|style| rule_reach(style, cell, scale))];
        let reach = reaches.into_iter().flatten().reduce(|(top, bottom), (t, b)| (top.min(t), bottom.max(b)))?;
        Some(Self {
            cell,
            clip: moved(*clip_rect, params.offset),
            tree: tree.as_deref().copied(),
            rule: rule.map(|style| (style, params.frame_glyphs.resolved_face(*face_id).fg)),
            reach,
        })
    }

    /// It, DY further down.
    pub(super) fn moved(&self, dy: f32) -> Self {
        let down = |rect: Rect| Rect { y: rect.y + dy, ..rect };
        Self { cell: down(self.cell), clip: self.clip.map(down), reach: (self.reach.0 + dy, self.reach.1 + dy), ..*self }
    }

    /// The top and bottom of all it may draw.
    pub(super) fn reach(&self) -> (f32, f32) {
        self.reach
    }
}

/// One pass's stretch vectors, each kind in glyph order.
#[derive(Default)]
pub(in crate::renderer) struct StretchVectors {
    connectors: Vec<RoundedRectVertex>,
    rules: Vec<RectInstance>,
}

impl StretchVectors {
    /// What MARKS draw at SCALE.
    pub(super) fn of(marks: &[Mark], scale: f32) -> Self {
        let mut out = Self::default();
        for Mark { cell, clip, tree, rule, reach: _ } in marks {
            if let Some(tree) = tree { add_tree_connector(&mut out.connectors, tree, (*cell, *clip), scale); }
            if let Some(rule) = rule { add_rule(&mut out.rules, *rule, (*cell, *clip), scale); }
        }
        out
    }

    pub(super) fn upload(&self, (device, queue, arenas): Uploading<'_>) -> VectorUploads {
        VectorUploads {
            connectors: upload(device, queue, &mut arenas.rounded, &self.connectors),
            rules: upload(device, queue, &mut arenas.quad, &self.rules),
        }
    }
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
