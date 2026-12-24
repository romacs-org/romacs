//! What a glyph pass last drew of one frame, uploaded, and what makes
//! another frame draw the same (`GlyphPicture`): a frame that repeats it
//! is drawn from there, nothing walked and none of its rows' rectangles or
//! text uploaded. The root pass keeps one beside its rows (`RowCache`);
//! each child frame has one of its own.
//!
//! What is animated is not in it: cursors and motion overlays are read
//! from the frame at every draw, what trails a moved box is handed over
//! beside it (`box_tails`), and of an image or a surface it holds only
//! which one draws where (`Media`).

use std::sync::Arc;

use romacs_display_protocol::font::FontCatalogGeneration;
use romacs_display_protocol::frame_glyphs::FrameGlyphBuffer;
use romacs_display_protocol::types::Rect;

use super::super::super::glyph_atlas::{AnyAtlasEntry, WgpuGlyphAtlas};
use super::super::WgpuRenderer;
use super::super::cursor_presentation::InverseVideoCell;
use super::super::frame_pass::FrameParams;
use super::super::layer_text::subpixel_allowed;
use super::{GlyphLayers, KeptArena, LayerUploads};
use crate::cost;

/// What a frame's instances depend on besides its glyphs: the device
/// scale, the raster policy, the atlas pages and the font catalog.
#[derive(Clone, Copy, PartialEq)]
pub(in crate::renderer) struct Under {
    scale: u32,
    subpixel: bool,
    pages: u64,
    catalog: FontCatalogGeneration,
}

impl Under {
    pub(in crate::renderer) fn of(scale: f32, frame: &FrameGlyphBuffer, atlas: &WgpuGlyphAtlas) -> Self {
        Self {
            scale: scale.to_bits(),
            subpixel: subpixel_allowed(atlas, frame),
            pages: atlas.pages_epoch(),
            catalog: frame.font_catalog_generation,
        }
    }
}

/// Where a frame's instances were placed: its offset in the target, and
/// the bounds glyphs and films were culled to.
#[derive(Clone, Copy, PartialEq)]
struct Place {
    offset: (f32, f32),
    cull: Option<Rect>,
    drawable: Rect,
}

impl Place {
    fn of(params: &FrameParams<'_>) -> Self {
        Self { offset: params.offset, cull: params.glyph_cull_bounds, drawable: params.drawable }
    }
}

/// What makes a frame draw as the last one did: one nonzero layout
/// identity (the layout's promise of the same glyphs and tables), drawn
/// under the same, at the same place, the same setting, the same characters
/// drawn inverse; and the pages it sampled.
struct Shown {
    under: Under,
    place: Place,
    setting: FrameGlyphBuffer,
    inverse: Vec<InverseVideoCell>,
    pages: Vec<AnyAtlasEntry>,
}

/// The layers a frame's glyph pass last drew, their rectangles and text
/// uploaded to KEPT, and what makes another frame the same.
#[derive(Default)]
pub struct GlyphPicture {
    layers: GlyphLayers,
    uploads: LayerUploads,
    kept: KeptArena,
    shown: Option<Shown>,
}

impl GlyphPicture {
    /// Whether PARAMS' frame draws UNDER as the last one did, its pages
    /// pinned in ATLAS.
    pub(in crate::renderer) fn repeats(&self, under: Under, params: &FrameParams<'_>, atlas: &mut WgpuGlyphAtlas) -> bool {
        let frame = params.frame_glyphs;
        self.shown.as_ref().is_some_and(|shown| {
            frame.layout_identity != 0
                && shown.setting.layout_identity == frame.layout_identity
                && shown.under == under
                && shown.place == Place::of(params)
                && shown.setting.sets_glyphs_like(frame)
                && shown.inverse == params.inverse
                && shown.pages.iter().all(|&entry| atlas.pin_live(entry))
        })
    }

    /// Draw it again in the frame submission of EPOCH.
    pub(in crate::renderer) fn replay(&mut self, epoch: u64) {
        self.kept.drawn_in(epoch);
        self.layers.stats.glyph_vertex_buffer_creations = 0;
        self.layers.stats.buffers_created = 0;
    }

    /// Upload LAYERS, what PARAMS' frame drew UNDER, through GPU in the
    /// frame submission of EPOCH, to draw again for a frame that repeats it
    /// when they are WHOLE (no glyph refused a slot).
    pub(in crate::renderer) fn show(&mut self, under: Under, params: &FrameParams<'_>, (mut layers, whole): (GlyphLayers, bool),
                                    gpu: (&wgpu::Device, &wgpu::Queue), epoch: u64) {
        let frame = params.frame_glyphs;
        self.uploads = LayerUploads::kept(&mut layers, frame.background_alpha, gpu, &mut self.kept, epoch);
        self.shown = (whole && frame.layout_identity != 0).then(|| Shown {
            under,
            place: Place::of(params),
            setting: setting_of(frame),
            inverse: params.inverse.clone(),
            pages: distinct_pages(layers.entries()),
        });
        self.layers = layers;
    }

    /// Its layers, and where they are uploaded.
    pub(in crate::renderer) fn drawn(&self) -> (&GlyphLayers, &LayerUploads) {
        (&self.layers, &self.uploads)
    }

    #[cfg(test)]
    pub(in crate::renderer) fn text_bytes(&self) -> u64 {
        self.kept.text_bytes()
    }
}

/// ENTRIES, one for each atlas page they name.
pub(in crate::renderer) fn distinct_pages(entries: impl Iterator<Item = AnyAtlasEntry>) -> Vec<AnyAtlasEntry> {
    let mut pages: Vec<AnyAtlasEntry> = Vec::new();
    for entry in entries {
        if !pages.iter().any(|page| page.page_id_value() == entry.page_id_value()) {
            pages.push(entry);
        }
    }
    pages
}

/// What FRAME sets for its glyphs (`FrameGlyphBuffer::sets_glyphs_like`)
/// and its layout identity, without them.
fn setting_of(frame: &FrameGlyphBuffer) -> FrameGlyphBuffer {
    FrameGlyphBuffer {
        width: frame.width,
        height: frame.height,
        char_width: frame.char_width,
        char_height: frame.char_height,
        font_pixel_size: frame.font_pixel_size,
        background: frame.background,
        background_alpha: frame.background_alpha,
        panes: frame.panes.clone(),
        rounded_fills: frame.rounded_fills.clone(),
        blocks: Arc::clone(&frame.blocks),
        fringe_bitmaps: frame.fringe_bitmaps.clone(),
        font_catalog_generation: frame.font_catalog_generation,
        layout_identity: frame.layout_identity,
        ..FrameGlyphBuffer::default()
    }
}

impl WgpuRenderer {
    /// The layers PARAMS' child frame draws, uploaded: PICTURE's again when
    /// the frame repeats it, else walked whole through ATLAS and kept in
    /// it, uploaded in the frame submission of EPOCH.
    pub(super) fn child_layers<'p>(&mut self, params: &FrameParams<'_>, atlas: &mut WgpuGlyphAtlas, picture: &'p mut GlyphPicture, epoch: u64)
                                   -> (&'p GlyphLayers, &'p LayerUploads) {
        let under = Under::of(self.scale_factor, params.frame_glyphs, atlas);
        if picture.repeats(under, params, atlas) {
            cost::add(cost::CHILD_REPLAYS, 1);
            picture.replay(epoch);
        } else {
            let refusals = atlas.refusals();
            let layers = self.whole_layers(params, atlas);
            picture.show(under, params, (layers, atlas.refusals() == refusals), (&self.device, &self.queue), epoch);
        }
        picture.drawn()
    }
}
