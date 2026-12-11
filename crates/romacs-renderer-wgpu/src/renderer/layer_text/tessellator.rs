//! One text pass's characters tessellated through the glyph atlas into
//! quads, batched by pipeline and atlas page in glyph order.


use crate::glyph_atlas::SubpixelBin;
use rustc_hash::FxHashSet;

use romacs_display_protocol::frame_glyphs::{DisplaySlotId, FrameGlyph, GlyphRowRole, MaterializedFaceData};
use romacs_display_protocol::present_trace::{self, Stage};
use romacs_display_protocol::types::{FaceId, Rect};

use super::super::super::glyph_atlas::{
    AnyAtlasEntry, ComposedGlyphKey, GlyphAtlasHandle, GlyphKey, SubpixelRequest, WgpuGlyphAtlas,
};
use super::super::super::vertex::{CoverageGlyphInstance, GlyphVertex};
use super::super::WgpuRenderer;
use super::super::clip::{FacePaint, clip_geometry, moved};
use super::super::frame_pass::FrameParams;
use super::super::glyphs::{
    CHAR_OVERLAP_MIN_AXIS, RenderedCharBounds, RenderedGlyphGeometry, coverage_background_color,
    coverage_foreground_color,
};
use super::super::overhang::{PageRuns, clip_coverage, push_coverage};
use super::super::text_geometry::snap_glyph_origin;

/// One pass's glyph quad streams, split by pipeline and batched by atlas
/// page, with the drawn characters' bounds for the geometry diagnostics.
#[derive(Default)]
pub(in crate::renderer) struct TextStreams {
    pub(super) mask: PageRuns<CoverageGlyphInstance>,
    pub(super) subpixel: PageRuns<CoverageGlyphInstance>,
    pub(super) color: PageRuns<[GlyphVertex; 6]>,
    /// Coverage past the text area, blended over what is there.
    pub(super) overhang: PageRuns<CoverageGlyphInstance>,
    pub(super) bounds: Vec<RenderedCharBounds>,
    pub(super) ink: Option<Vec<Option<Rect>>>,
}

/// The distinct glyph keys a frame looks up, kept only for the render
/// stats (`ROMACS_RENDER_STATS`): hashing every key costs every frame.
#[derive(Default)]
pub(in crate::renderer) struct SeenGlyphKeys {
    single: FxHashSet<GlyphKey>,
    composed: FxHashSet<ComposedGlyphKey>,
}

impl SeenGlyphKeys {
    /// How many distinct single and composed keys were seen.
    pub(in crate::renderer) fn counts(&self) -> (usize, usize) {
        (self.single.len(), self.composed.len())
    }
}

/// What every atlas quad of one character shares: where its cell and
/// origin land, its clips, and the paint it is drawn in.
struct CharPaint<'g> {
    index: usize,
    glyph: &'g FrameGlyph,
    slot_id: DisplaySlotId,
    row_role: GlyphRowRole,
    face_id: FaceId,
    font_size: f32,
    /// Its advance cell in the target.
    cell: Rect,
    /// Its origin in whole device pixels, and the subpixel bins of the rest.
    origin: (f32, f32),
    bins: (SubpixelBin, SubpixelBin),
    /// The text area its face paints.
    strict: Option<Rect>,
    /// The room its ink may take.
    ink_clip: Option<Rect>,
    fg: [f32; 4],
    bg: [f32; 4],
}

impl CharPaint<'_> {
    /// Its character as the geometry diagnostics name it.
    fn label(&self) -> String {
        match self.glyph {
            FrameGlyph::Char { composed: Some(text), .. } => text.to_string(),
            FrameGlyph::Char { char, .. } => char.to_string(),
            _ => String::new(),
        }
    }
}

/// The per-glyph atlas tessellation of one text pass.
pub(in crate::renderer) struct TextTessellator<'r, 'p> {
    pub(in crate::renderer) renderer: &'r WgpuRenderer,
    pub(in crate::renderer) atlas: &'r mut WgpuGlyphAtlas,
    pub(in crate::renderer) params: &'r FrameParams<'p>,
    pub(in crate::renderer) enable_subpixel: bool,
    /// Where the looked-up keys are counted, when the stats count them.
    pub(in crate::renderer) seen: Option<&'r mut SeenGlyphKeys>,
    pub(in crate::renderer) glyph_face_cache: Option<(FaceId, MaterializedFaceData)>,
    /// Collect [`RenderedCharBounds`] for the geometry diagnostics.
    pub(in crate::renderer) geometry_diagnostics: bool,
}

/// Whether FRAME's text may draw subpixel masks through ATLAS: only over
/// an opaque frame, whose background the mask blends against.
pub(in crate::renderer) fn subpixel_allowed(atlas: &WgpuGlyphAtlas, frame: &romacs_display_protocol::FrameGlyphBuffer) -> bool {
    atlas.subpixel_enabled() && frame.background_alpha == 1.0
}

impl TextTessellator<'_, '_> {
    /// Whether the ink at INK, glyph INDEX's, is not drawn: outside the
    /// pass's cull bounds, or, when only ink is asked for, recorded clipped
    /// to CLIP instead.
    #[inline]
    fn skip_ink<const INK_ONLY: bool>(&self, out: &mut TextStreams, index: usize, ink: Rect, clip: Option<Rect>) -> bool {
        if !self.geometry_diagnostics && self.params.glyph_cull_bounds.is_some_and(|bounds| !bounds.intersects(&ink)) {
            return true;
        }
        if !INK_ONLY { return false; }
        let Some(inks) = out.ink.as_mut() else { return true };
        if let Some((x, y, w, h)) = clip_geometry(ink.x, ink.y, ink.width, ink.height, clip.as_ref()) {
            inks[index] = Some(inks[index].map_or(Rect::new(x, y, w, h), |old| {
                let (left, top) = (x.min(old.x), y.min(old.y));
                Rect::new(left, top, (x + w).max(old.right()) - left, (y + h).max(old.bottom()) - top)
            }));
        }
        true
    }

    /// Tessellate the characters of one pass, the chrome rows' or the
    /// text rows', into OUT, in glyph order.
    pub(in crate::renderer) fn tessellate<const INK_ONLY: bool>(&mut self, out: &mut TextStreams, want_overlay: bool) {
        let glyphs = &self.params.frame_glyphs.glyphs;
        for (index, glyph) in glyphs.iter().enumerate() {
            if let FrameGlyph::Char { row_role, .. } = glyph
                && row_role.is_chrome() == want_overlay
                && let Some(paint) = self.char_paint(index, glyph)
            {
                self.tessellate_char::<INK_ONLY>(out, &paint);
            }
        }
    }

    /// Tessellate GLYPH, glyph INDEX, when a character, into its pass's
    /// streams of OUT: the text rows', then the chrome rows'.
    pub(in crate::renderer) fn tessellate_glyph(&mut self, out: &mut [TextStreams; 2], index: usize, glyph: &FrameGlyph) {
        if let FrameGlyph::Char { row_role, .. } = glyph
            && let Some(paint) = self.char_paint(index, glyph)
        {
            self.tessellate_char::<false>(&mut out[usize::from(row_role.is_chrome())], &paint);
        }
    }

    /// The face-derived paint of GLYPH, character INDEX.
    fn char_paint<'g>(&mut self, index: usize, glyph: &'g FrameGlyph) -> Option<CharPaint<'g>> {
        let FrameGlyph::Char { slot_id, x, y, baseline, width, height, face_id, row_role, clip_rect, .. } = glyph else {
            return None;
        };
        let face_id = FacePaint::new(*face_id, Rect::new(*x, *y, *width, *height), *clip_rect).face_id();
        // Glyphs arrive in face runs: a one-entry cache resolves each run once.
        let rf = match self.glyph_face_cache {
            Some((id, data)) if id == face_id => data,
            _ => self.glyph_face_cache.insert((face_id, self.params.frame_glyphs.resolved_face(face_id))).1,
        };
        let (offset, sf) = (self.params.offset, self.renderer.scale_factor);
        // Snap glyph origins, where they land in the target, to whole
        // physical pixels: the atlas key must be position-invariant or
        // scrolling re-rasterizes every glyph.
        let (x_int, y_int, x_bin, y_bin) = snap_glyph_origin((*x + offset.0) * sf, (*baseline + offset.1) * sf);
        // The character under a visible filled box cursor is drawn inverse.
        let (fg, bg) = match self.params.cursor_inverse_video {
            Some(inverse) if self.params.cursor_visible && inverse.covers(glyph) => {
                (inverse.paint.glyph_foreground, inverse.paint.body_background)
            }
            _ => (rf.fg, rf.bg),
        };
        Some(CharPaint {
            index,
            glyph,
            slot_id: *slot_id,
            row_role: *row_role,
            face_id,
            font_size: rf.font_size,
            cell: Rect::new(*x + offset.0, *y + offset.1, *width, *height),
            origin: (x_int as f32, y_int as f32),
            bins: (x_bin, y_bin),
            strict: moved(*clip_rect, offset),
            ink_clip: moved(glyph.ink_clip(), offset),
            fg: coverage_foreground_color(fg, fg.a),
            bg: coverage_background_color(bg),
        })
    }

    /// Look PAINT's character up in the atlas, rasterizing it on a miss,
    /// and emit a quad for each atlas entry it draws.
    fn tessellate_char<const INK_ONLY: bool>(&mut self, out: &mut TextStreams, paint: &CharPaint<'_>) {
        let frame = self.params.frame_glyphs;
        let (frame_id, presentation) = (frame.frame_placement.frame().get(), frame.presentation_id);
        // Only painting records atlas spans, and only on a miss.
        let misses_before = self.atlas.cache_misses_this_frame;
        let atlas_start = (!INK_ONLY).then(|| present_trace::stamp(Stage::AtlasUploadStart, frame_id, presentation)).flatten();
        let (composed, single) = self.atlas_handles(paint);
        if self.atlas.cache_misses_this_frame != misses_before
            && let Some(start) = atlas_start
        {
            start.emit();
            present_trace::record(Stage::AtlasUploadEnd, frame_id, presentation);
        }
        for handle in composed.into_iter().chain(single) {
            self.emit_quad::<INK_ONLY>(out, paint, handle.entry);
        }
    }

    /// The atlas handles of PAINT's character: a composed run's, or a
    /// single character's.
    fn atlas_handles(&mut self, paint: &CharPaint<'_>) -> (Vec<GlyphAtlasHandle>, Option<GlyphAtlasHandle>) {
        let FrameGlyph::Char { char, composed, y, baseline, width, height, .. } = paint.glyph else {
            return (Vec::new(), None);
        };
        let (renderer, params) = (self.renderer, self.params);
        let face = params.faces.get(&paint.face_id);
        let subpixel = if self.enable_subpixel { SubpixelRequest::Enabled } else { SubpixelRequest::Disabled };
        let (font_size_bits, (x_bin, y_bin)) = (paint.font_size.to_bits(), paint.bins);
        if let Some(text) = composed {
            if let Some(seen) = self.seen.as_deref_mut() {
                seen.composed.insert(ComposedGlyphKey {
                    text: text.clone(),
                    face_id: paint.face_id,
                    font_size_bits,
                    font_identity: self.atlas.glyph_font_identity_for_char(face, *char),
                    glyph_stream_identity: self.atlas.glyph_stream_identity_for_composed(face, text),
                    x_bin,
                    y_bin,
                });
            }
            let handles = self.atlas.get_or_create_composed_atlas(
                &renderer.device, &renderer.queue, text, paint.face_id, font_size_bits, face, x_bin, y_bin, subpixel,
            );
            return (handles.unwrap_or_default(), None);
        }
        let edges = paint.glyph.box_vertical_edges().unwrap_or_default();
        let cell = (*width, *height, *baseline - *y, renderer.scale_factor);
        let key = GlyphKey::for_cell(*char, paint.face_id, font_size_bits, (x_bin, y_bin), (face, edges), cell);
        if let Some(seen) = self.seen.as_deref_mut() {
            seen.single.insert(key.clone());
        }
        (Vec::new(), self.atlas.get_or_create_atlas(&renderer.device, &renderer.queue, &key, face, subpixel))
    }

    /// Emit the quad of ENTRY, one atlas entry of PAINT's character, to the
    /// stream that draws its kind, cut to the character's clips.
    fn emit_quad<const INK_ONLY: bool>(&mut self, out: &mut TextStreams, paint: &CharPaint<'_>, entry: AnyAtlasEntry) {
        let (metrics, uv, content) = (entry.metrics(), entry.uv(), entry.rect());
        let sf = self.renderer.scale_factor;
        let (left, top) = ((paint.origin.0 + metrics.bearing_x) / sf, (paint.origin.1 - metrics.bearing_y) / sf);
        let ink = Rect::new(left, top, content.width() as f32 / sf, content.height() as f32 / sf);
        super::super::root_picture::reach::note(paint.slot_id.window_id.get(), paint.cell, ink);
        if self.skip_ink::<INK_ONLY>(out, paint.index, ink, paint.ink_clip) {
            return;
        }
        let quad = CoverageGlyphInstance {
            bounds: [ink.x, ink.y, ink.right(), ink.bottom()],
            uv: [uv.min()[0], uv.min()[1], uv.max()[0], uv.max()[1]],
            fg_color: paint.fg,
            bg_color: paint.bg,
        };
        let Some(quad) = clip_coverage(quad, paint.ink_clip.as_ref()) else { return };
        let [x0, y0, x1, y1] = quad.bounds;
        if self.geometry_diagnostics && x1 - x0 > CHAR_OVERLAP_MIN_AXIS && y1 - y0 > CHAR_OVERLAP_MIN_AXIS {
            out.bounds.push(RenderedCharBounds {
                glyph_index: paint.index,
                row_role: paint.row_role,
                slot_id: paint.slot_id,
                label: paint.label(),
                face_id: paint.face_id,
                font_size: paint.font_size,
                geometry: RenderedGlyphGeometry::new(paint.cell, Rect::new(x0, y0, x1 - x0, y1 - y0), ink),
            });
        }
        if matches!(entry, AnyAtlasEntry::Color(_)) {
            out.color.push(entry, color_quad(&quad));
            return;
        }
        let opaque = if matches!(entry, AnyAtlasEntry::Subpixel(_)) { &mut out.subpixel } else { &mut out.mask };
        push_coverage((entry, quad), (paint.strict, paint.ink_clip), opaque, &mut out.overhang);
    }
}

/// QUAD as a color glyph draws it through the image pipeline: six vertices
/// in white, so the atlas's own colors show untinted.
fn color_quad(quad: &CoverageGlyphInstance) -> [GlyphVertex; 6] {
    let ([x0, y0, x1, y1], [u0, v0, u1, v1]) = (quad.bounds, quad.uv);
    let vertex = |position, tex_coords| GlyphVertex { position, tex_coords, color: [1.0; 4] };
    [
        vertex([x0, y0], [u0, v0]),
        vertex([x1, y0], [u1, v0]),
        vertex([x1, y1], [u1, v1]),
        vertex([x0, y0], [u0, v0]),
        vertex([x1, y1], [u1, v1]),
        vertex([x0, y1], [u0, v1]),
    ]
}
