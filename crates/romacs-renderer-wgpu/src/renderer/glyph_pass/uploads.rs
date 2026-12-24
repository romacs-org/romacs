//! A glyph pass's rectangle and text layers in vertex buffers (`LayerUploads`):
//! uploaded as the pass begins, or, for a pass that keeps its picture
//! (`GlyphPicture`), once when it is made and drawn from there again by
//! every frame that repeats it, which so uploads none of them.
//!
//! Those kept live in arenas of their own (`KeptArena`), apart from the
//! frame's, which every frame resets. One is reset only when the layers
//! are uploaded again and, as the frame's are, never inside a frame
//! submission a pass has drawn from it in: the submission's uploads all
//! land before it, so a reset there would overwrite what that pass reads.
//! An upload in such a submission goes after what it holds instead.

use super::super::super::vertex::{QUAD_VERTICES, RectInstance};
use super::super::dynamic_buffer::{FrameVertexArena, VertexUpload};
use super::super::layer_backgrounds::at_opacity;
use super::super::layer_text::TextUploads;
use super::super::VertexArenas;
use super::super::blocks::BoxUploads;
use super::super::panes::PaneUploads;
use super::vectors::VectorUploads;
use super::GlyphLayers;

/// Vertices or instances in a buffer, and how many.
pub(in crate::renderer) struct Upload {
    pub(in crate::renderer) upload: VertexUpload,
    pub(in crate::renderer) count: u32,
}

impl Upload {
    /// Draw it, rectangles, as instanced quads through PIPELINE.
    pub(in crate::renderer) fn draw_quads(&self, pass: &mut wgpu::RenderPass<'_>, pipeline: &wgpu::RenderPipeline) {
        self.draw_quad_range(pass, pipeline, 0..self.count);
    }

    /// Draw it, a triangle list's vertices, through PIPELINE.
    pub(in crate::renderer) fn draw_vertices(&self, pass: &mut wgpu::RenderPass<'_>, pipeline: &wgpu::RenderPipeline) {
        pass.set_pipeline(pipeline);
        pass.set_vertex_buffer(0, self.upload.buffer_slice());
        pass.draw(0..self.count, 0..1);
    }

    /// Draw the rectangles in RANGE, as `draw_quads`.
    pub(in crate::renderer) fn draw_quad_range(&self, pass: &mut wgpu::RenderPass<'_>, pipeline: &wgpu::RenderPipeline, range: std::ops::Range<u32>) {
        pass.set_pipeline(pipeline);
        pass.set_vertex_buffer(0, self.upload.buffer_slice());
        pass.draw(QUAD_VERTICES, range);
    }
}

/// ITEMS uploaded to ARENA through QUEUE; none when there are none.
pub(in crate::renderer) fn upload<T: bytemuck::Pod>(device: &wgpu::Device, queue: &wgpu::Queue, arena: &mut FrameVertexArena<T>, items: &[T]) -> Option<Upload> {
    let count = crate::vertex::draw_count(items);
    arena.upload(device, queue, items).map(|upload| Upload { upload, count })
}

/// The arena a pass's kept layers are uploaded to, and the frame
/// submission a pass last drew from it in.
pub(in crate::renderer) struct KeptArena {
    arenas: VertexArenas,
    epoch: Option<u64>,
}

impl KeptArena {
    #[cfg(test)]
    pub(in crate::renderer) fn text_bytes(&self) -> u64 {
        self.arenas.coverage.allocated_bytes() + self.arenas.glyph.allocated_bytes()
    }

    /// Note that a pass of the frame submission of EPOCH draws from it.
    pub(in crate::renderer) fn drawn_in(&mut self, epoch: u64) {
        self.epoch = Some(epoch);
    }
}

impl Default for KeptArena {
    fn default() -> Self {
        Self { arenas: VertexArenas::new(), epoch: None }
    }
}

/// Where a pass's layers are uploaded: the device's queue, into an arena.
pub(in crate::renderer) type Uploading<'a> = (&'a wgpu::Device, &'a wgpu::Queue, &'a mut VertexArenas);

/// A pass's rectangle and text layers in vertex buffers, as `GlyphLayers` holds
/// them; the backgrounds coloured at the frame's opacity.
#[derive(Default)]
pub(in crate::renderer) struct LayerUploads {
    pub(in crate::renderer) backgrounds: Option<Upload>,
    pub(in crate::renderer) boxes: BoxUploads,
    pub(in crate::renderer) fringes: Option<Upload>,
    pub(in crate::renderer) overlay_backgrounds: Option<Upload>,
    pub(in crate::renderer) box_fills: [Option<Upload>; 2],
    pub(in crate::renderer) box_edges: [Option<Upload>; 2],
    pub(in crate::renderer) text: [TextUploads; 2],
    pub(in crate::renderer) lines: [Option<Upload>; 2],
    pub(in crate::renderer) vectors: [VectorUploads; 2],
    pub(in crate::renderer) panes: PaneUploads,
}

impl LayerUploads {
    pub(super) fn text_count(&self) -> usize {
        self.text.iter().map(TextUploads::count).sum()
    }

    /// LAYERS uploaded through UPLOADING, their backgrounds at OPACITY.
    pub(in crate::renderer) fn new(layers: &GlyphLayers, opacity: f32, (device, queue, arenas): Uploading<'_>) -> Self {
        let mut quads = |rects: &[RectInstance]| upload(device, queue, &mut arenas.quad, rects);
        let [fill_0, fill_1] = &layers.box_fills;
        Self {
            backgrounds: quads(&at_opacity(&layers.backgrounds, opacity)),
            fringes: quads(&layers.fringes),
            overlay_backgrounds: quads(&at_opacity(&layers.overlay_backgrounds, opacity)),
            box_fills: [quads(&at_opacity(fill_0, opacity)), quads(&at_opacity(fill_1, opacity))],
            box_edges: [quads(&layers.box_edges[0]), quads(&layers.box_edges[1])],
            lines: [quads(&layers.lines[0]), quads(&layers.lines[1])],
            boxes: layers.boxes.upload(device, queue, &mut arenas.boxes),
            vectors: layers.vectors.each_ref().map(|vectors| vectors.upload((device, queue, &mut *arenas))),
            panes: layers.panes.upload((device, queue, &mut *arenas)),
            text: layers.text.each_ref().map(|streams| streams.upload(device, queue, arenas)),
        }
    }

    /// LAYERS uploaded to KEPT through DEVICE and QUEUE in the frame
    /// submission of EPOCH, their backgrounds at OPACITY; what KEPT held
    /// gone unless a pass of the same submission draws from it.
    pub(in crate::renderer) fn kept(layers: &mut GlyphLayers, opacity: f32, (device, queue): (&wgpu::Device, &wgpu::Queue), kept: &mut KeptArena, epoch: u64) -> Self {
        if kept.epoch != Some(epoch) {
            kept.arenas.begin_frame();
        }
        kept.drawn_in(epoch);
        let uploads = Self::new(layers, opacity, (device, queue, &mut kept.arenas));
        // Nothing reads these again once they are uploaded.
        (layers.vectors, layers.panes, layers.boxes) = Default::default();
        layers.stats.glyph_vertex_buffer_creations = uploads.text_count();
        layers.stats.buffers_created = usize::try_from(kept.arenas.buffers_created_since_snapshot()).unwrap_or(usize::MAX);
        uploads
    }
}
