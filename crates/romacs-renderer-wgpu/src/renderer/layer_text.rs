//! Text phases of `render_frame_glyphs` (z-order steps 4-6): box borders,
//! glyph batches, and text decorations, run once for buffer text and once for
//! overlay (mode-line/echo) text.

use romacs_display_protocol::types::{FaceId, Rect};
use std::collections::HashSet;

mod tessellator;
use tessellator::{TextStreams, TextTessellator};

use romacs_display_protocol::face::{FaceAttributes, UnderlineStyle};

use super::clip::moved;
use super::text_geometry::{UnderlineRun, underline_segments};
use romacs_display_protocol::frame_glyphs::{FrameGlyph, MaterializedFaceData};

use super::super::glyph_atlas::{ComposedGlyphKey, GlyphKey, WgpuGlyphAtlas};
use super::super::vertex::{QUAD_VERTICES, RectInstance};
use super::frame_pass::{BoxSpanSet, FrameParams, FramePassCtx};
use super::overhang::draw_page_runs;
use super::glyphs::{glyph_geometry_diagnostics_enabled, log_rendered_char_overlaps, trace_face_debug_enabled};
use super::{GlyphRenderStats, WgpuRenderer};

impl WgpuRenderer {
    /// Clipped glyph ink from the same tessellator that draws the text pass.
    /// A busy badge calls this only when its saved plate geometry expires.
    pub(super) fn busy_text_ink(
        &self,
        frame: &romacs_display_protocol::FrameGlyphBuffer,
        atlas: &mut WgpuGlyphAtlas,
        area: Rect,
    ) -> Vec<Option<Rect>> {
        let Ok(device_scale) = romacs_display_protocol::DeviceScale::new(self.scale_factor) else {
            return Vec::new();
        };
        atlas.set_current_frame_fonts(frame.font_bindings());
        let params = FrameParams {
            frame_glyphs: frame,
            faces: &frame.faces,
            cursor_visible: false,
            cursor_inverse_video: None,
            device_scale,
            glyph_cull_bounds: Some(area),
            face_debug_call_id: 0,
            offset: (0.0, 0.0),
        };
        let enable_subpixel = atlas.subpixel_enabled() && frame.background_alpha == 1.0;
        let mut out = TextStreams { ink: Some(vec![None; frame.glyphs.len()]), ..Default::default() };
        TextTessellator {
            renderer: self, atlas, params: &params, want_overlay: false, enable_subpixel,
            seen_single_keys: &mut HashSet::new(), seen_composed_keys: &mut HashSet::new(),
            glyph_face_cache: None, geometry_diagnostics: false,
        }.tessellate::<true>(&mut out);
        out.ink.unwrap_or_default()
    }

    /// Draw text, the buffer's inline media and chrome in correct z-order.
    ///
    /// Pass 0 (non-overlay): buffer text (with cursor fg swap for inverse video),
    /// then the buffer's inline images and shader surfaces (`draw_buffer_media`).
    /// Pass 1 (overlay): chrome backgrounds and pills, chrome text, chrome images.
    ///
    /// So a floating pane header's pill shows over a browser's or document's surface.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn draw_text_and_overlay_passes(
        &mut self,
        ctx: &mut FramePassCtx<'_, '_>,
        spans: &BoxSpanSet,
        overlay_rect_vertices: &[RectInstance],
        glyph_atlas: &mut WgpuGlyphAtlas,
        stats: &mut GlyphRenderStats,
        seen_single_keys: &mut HashSet<GlyphKey>,
        seen_composed_keys: &mut HashSet<ComposedGlyphKey>,
    ) {
        let geometry_diagnostics = glyph_geometry_diagnostics_enabled();
        for overlay_pass in 0..2 {
            let want_overlay = overlay_pass == 1;

            // === Step 3: buffer media, then overlay backgrounds before overlay text ===
            if want_overlay {
                self.draw_buffer_media(ctx);
                self.draw_overlay_background_layer(ctx, spans, overlay_rect_vertices);
            }

            let batches = self.build_text_glyph_batches(
                ctx.params, want_overlay, glyph_atlas, seen_single_keys, seen_composed_keys, stats, geometry_diagnostics,
            );

            if geometry_diagnostics {
                let frame_id = ctx.params.frame_glyphs.frame_placement.frame().get();
                let pass_name = if want_overlay { "overlay" } else { "text" };
                log_rendered_char_overlaps(frame_id, pass_name, &batches.bounds);
            }

            self.draw_box_borders(ctx, want_overlay, spans);
            self.draw_stretch_vectors(ctx, want_overlay);
            self.draw_text_glyph_batches(ctx, want_overlay, glyph_atlas, &batches, stats);
            self.draw_text_decorations(ctx, want_overlay);
        }
        self.draw_inline_images(ctx, true);
    }

    /// Build the glyph quad streams of one text pass: every glyph of the
    /// pass tessellated through the atlas, in glyph order.
    fn build_text_glyph_batches(
        &mut self,
        params: &FrameParams<'_>,
        want_overlay: bool,
        glyph_atlas: &mut WgpuGlyphAtlas,
        seen_single_keys: &mut HashSet<GlyphKey>,
        seen_composed_keys: &mut HashSet<ComposedGlyphKey>,
        stats: &mut GlyphRenderStats,
        geometry_diagnostics: bool,
    ) -> TextStreams {
        let frame_glyphs = params.frame_glyphs;
        let _tessellate = crate::diagnostics::Span::new(
            romacs_display_protocol::present_trace::Stage::TessellateStart,
            romacs_display_protocol::present_trace::Stage::TessellateEnd,
            frame_glyphs.frame_placement.frame().get(),
            frame_glyphs.presentation_id,
        );
        let face_debug_call_id = params.face_debug_call_id;
        if trace_face_debug_enabled() {
            tracing::info!(
                "face-debug call={} milestone=before_glyph_loop overlay={}",
                face_debug_call_id,
                want_overlay
            );
        }

        let enable_subpixel =
            glyph_atlas.subpixel_enabled() && frame_glyphs.background_alpha == 1.0;
        let mut out = TextStreams::default();
        TextTessellator {
            renderer: self,
            atlas: glyph_atlas,
            params,
            want_overlay,
            enable_subpixel,
            seen_single_keys,
            seen_composed_keys,
            glyph_face_cache: None,
            geometry_diagnostics,
        }
        .tessellate::<false>(&mut out);
        let rows = text_rows(&frame_glyphs.glyphs, want_overlay);
        stats.rows_tessellated += rows;
        crate::cost::add_rows(rows);
        out
    }
}

/// The text rows of one pass: runs of its glyphs on one window's row.
fn text_rows<'a>(glyphs: impl IntoIterator<Item = &'a FrameGlyph>, want_overlay: bool) -> usize {
    let mut last = None;
    let mut rows = 0;
    for glyph in glyphs {
        let FrameGlyph::Char { window_id, slot_id, row_role, .. } = glyph else {
            continue;
        };
        if row_role.is_chrome() != want_overlay {
            continue;
        }
        let row = Some((window_id.get(), slot_id.row));
        if row != last {
            rows += 1;
            last = row;
        }
    }
    rows
}

impl WgpuRenderer {
    /// Draw one pass's glyph streams: mask glyphs, subpixel glyphs, ink
    /// past the text area, then color glyphs, a draw per atlas page run.
    fn draw_text_glyph_batches(
        &mut self,
        ctx: &mut FramePassCtx<'_, '_>,
        want_overlay: bool,
        glyph_atlas: &WgpuGlyphAtlas,
        streams: &TextStreams,
        stats: &mut GlyphRenderStats,
    ) {
        if trace_face_debug_enabled() {
            tracing::info!(
                "face-debug call={} milestone=after_glyph_loop overlay={} mask={} subpixel={} color={}",
                ctx.params.face_debug_call_id,
                want_overlay,
                streams.mask.len(),
                streams.subpixel.len(),
                streams.color.len()
            );
        }
        let pass = &mut ctx.pass;
        // Grayscale coverage keeps the foreground/background contract of LCD masks.
        let grayscale =
            if ctx.params.frame_glyphs.background_alpha == 1.0 { ctx.pipes.grayscale_glyph() } else { ctx.pipes.transparent_glyph() };
        let coverage = [
            (grayscale, &streams.mask),
            (ctx.pipes.subpixel_glyph(), &streams.subpixel),
            // Ink past the text area, over the fringe or padding already there.
            (ctx.pipes.transparent_glyph(), &streams.overhang),
        ];
        for (pipeline, runs) in coverage {
            let arena = (&*self.device, &*self.queue, &mut self.arenas.coverage);
            draw_page_runs(pass, pipeline, runs, arena, (glyph_atlas, &mut *stats), |pass, quads| pass.draw(QUAD_VERTICES, quads));
        }
        // Color glyphs (color emoji) draw their RGBA through the image pipeline.
        let arena = (&*self.device, &*self.queue, &mut self.arenas.glyph);
        draw_page_runs(pass, ctx.pipes.image(), &streams.color, arena, (glyph_atlas, stats), |pass, quads| {
            pass.draw(quads.start.saturating_mul(6)..quads.end.saturating_mul(6), 0..1);
        });
    }

    /// Draw underline/overline/strike-through decorations for one text pass,
    /// over its glyphs. Box borders draw apart, from merged box spans.
    fn draw_text_decorations(&mut self, ctx: &mut FramePassCtx<'_, '_>, want_overlay: bool) {
        let mut vertices: Vec<RectInstance> = Vec::new();
        self.add_char_decorations(&mut vertices, ctx.params, want_overlay);
        // Stretches (align-to gaps in a mode line) take their face's lines too.
        self.add_stretch_decorations(&mut vertices, ctx.params, want_overlay);
        self.draw_quad_layer(&mut ctx.pass, ctx.pipes.quad(), &vertices);
    }

    /// Add to VERTICES the lines of PARAMS' characters of one text pass
    /// (chrome rows' when `want_overlay`), each clipped as its glyph is.
    fn add_char_decorations(&self, vertices: &mut Vec<RectInstance>, params: &FrameParams<'_>, want_overlay: bool) {
        let frame = params.frame_glyphs;
        let (dx, dy) = params.offset;
        let mut face_cache: Option<(FaceId, MaterializedFaceData)> = None;
        let mut underline_run = UnderlineRun::default();
        for glyph in &frame.glyphs {
            let FrameGlyph::Char { window_id, x, y, baseline, width, height, ascent, face_id, row_role, clip_rect, .. } = glyph else {
                continue;
            };
            if row_role.is_chrome() != want_overlay {
                continue;
            }
            let paint = super::clip::FacePaint::new(*face_id, Rect::new(*x, *y, *width, *height), *clip_rect);
            let face_id = paint.face_id();
            let rf = match face_cache {
                Some((id, ref data)) if id == face_id => *data,
                _ => face_cache.insert((face_id, frame.resolved_face(face_id))).1,
            };
            let (ul_position, ul_thick) = frame.faces.get(&face_id)
                .map(|f| (f.underline_placement, f.underline_thickness as f32)).unwrap_or_default();
            let (gx, gy, baseline_y) = (*x + dx, *y + dy, *baseline + dy);
            let start = vertices.len();
            if rf.underline == UnderlineStyle::None {
                underline_run.end();
            } else {
                let color = rf.underline_color.unwrap_or(rf.fg);
                let geometry = underline_run.geometry((window_id.get(), gx, gy, *width), ul_position, rf.underline == UnderlineStyle::Wave,
                                                      || ul_position.resolve(gy, *height, baseline_y, ul_thick));
                underline_segments(rf.underline, (gx, *width), (geometry.top_y, geometry.thickness),
                                   |x, y, w, h| self.add_rect(vertices, x, y, w, h, &color));
            }
            if rf.overline {
                self.add_rect(vertices, gx, gy, *width, ul_thick.max(1.0), &rf.overline_color.unwrap_or(rf.fg));
            }
            if rf.strike_through {
                // About a third of the ascent above the baseline.
                let color = rf.strike_through_color.unwrap_or(rf.fg);
                self.add_rect(vertices, gx, baseline_y - *ascent / 3.0, *width, ul_thick.max(1.0), &color);
            }
            super::clip::clip_new_rects(vertices, start, moved(paint.clip(), params.offset).as_ref());
            // A wave or a low underline can leave the cell.
            super::root_picture::reach::note_points(window_id.get(), Rect::new(gx, gy, *width, *height),
                                                    vertices[start..].iter().flat_map(RectInstance::corners));
        }
    }

    /// Add to VERTICES the lines PARAMS' stretches of one text pass (chrome
    /// rows' when `want_overlay`) take from their faces, each clipped as it is.
    fn add_stretch_decorations(&self, vertices: &mut Vec<RectInstance>, params: &FrameParams<'_>, want_overlay: bool) {
        let frame = params.frame_glyphs;
        let (dx, dy) = params.offset;
        for glyph in &frame.glyphs {
            let FrameGlyph::Stretch { window_id, x, y, width, height, face_id, row_role, clip_rect, .. } = glyph else {
                continue;
            };
            if row_role.is_chrome() != want_overlay {
                continue;
            }
            let paint = super::clip::FacePaint::new(*face_id, Rect::new(*x, *y, *width, *height), *clip_rect);
            let Some(face) = frame.faces.get(&paint.face_id()) else { continue };
            let has = |line| face.attributes.contains(line);
            let (underline, overline, strike) =
                (has(FaceAttributes::UNDERLINE), has(FaceAttributes::OVERLINE), has(FaceAttributes::STRIKE_THROUGH));
            if !(underline || overline || strike) {
                continue;
            }
            let (gx, gy, ascent) = (*x + dx, *y + dy, face.font_ascent as f32);
            let (baseline_y, ul_thick, fg) = (gy + ascent, face.underline_thickness as f32, face.foreground);
            let start = vertices.len();
            if underline {
                let color = face.underline_color.unwrap_or(fg);
                let geometry = face.underline_placement.resolve(gy, *height, baseline_y, ul_thick);
                underline_segments(face.underline_style, (gx, *width), (geometry.top_y, geometry.thickness),
                                   |x, y, w, h| self.add_rect(vertices, x, y, w, h, &color));
            }
            if overline {
                self.add_rect(vertices, gx, gy, *width, ul_thick.max(1.0), &face.overline_color.unwrap_or(fg));
            }
            if strike {
                let color = face.strike_through_color.unwrap_or(fg);
                self.add_rect(vertices, gx, baseline_y - ascent / 3.0, *width, ul_thick.max(1.0), &color);
            }
            super::clip::clip_new_rects(vertices, start, moved(paint.clip(), params.offset).as_ref());
            super::root_picture::reach::note_points(window_id.get(), Rect::new(gx, gy, *width, *height),
                                                    vertices[start..].iter().flat_map(RectInstance::corners));
        }
    }

    /// Draw merged box-span borders for one text pass.
    fn draw_box_borders(&mut self, ctx: &mut FramePassCtx<'_, '_>, want_overlay: bool, spans: &BoxSpanSet) {
        let (faces, (dx, dy)) = (ctx.params.faces, ctx.params.offset);
        let mut vertices: Vec<RectInstance> = Vec::new();
        for span in spans.spans.iter().filter(|span| span.row_role.is_chrome() == want_overlay) {
            let start = vertices.len();
            if let Some(face) = faces.get(&span.face_id) {
                self.append_box_border_geometry(&mut vertices, span, face, ctx.params.device_scale, dx, dy);
            }
            super::root_picture::reach::note_points(span.window, Rect::new(span.x + dx, span.y + dy, span.width, span.height),
                                                    vertices[start..].iter().flat_map(RectInstance::corners));
        }
        self.draw_quad_layer(&mut ctx.pass, ctx.pipes.quad(), &vertices);
    }
}
