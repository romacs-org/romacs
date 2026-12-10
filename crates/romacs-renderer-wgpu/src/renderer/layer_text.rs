//! Text phases of `render_frame_glyphs` (z-order steps 4-6): box borders,
//! glyph batches, and text decorations, run once for buffer text and once for
//! overlay (mode-line/echo) text.

use romacs_display_protocol::types::{FaceId, Rect};
use std::collections::HashSet;

use romacs_display_protocol::face::{FaceAttributes, UnderlineStyle};

use super::clip::moved;
use super::text_geometry::{UnderlineRun, snap_glyph_origin, underline_segments};
use romacs_display_protocol::frame_glyphs::{FrameGlyph, MaterializedFaceData};
use romacs_display_protocol::types::Color;

use super::super::glyph_atlas::{
    AnyAtlasEntry, ComposedGlyphKey, GlyphKey, SubpixelRequest, WgpuGlyphAtlas,
};
use super::super::vertex::{CoverageGlyphVertex, GlyphVertex, RectVertex};
use super::frame_pass::{BoxSpanSet, FrameParams, FramePassCtx};
use super::overhang::{CoverageQuad, draw_coverage, push_coverage};
use super::glyphs::{
    CHAR_OVERLAP_MIN_AXIS, RenderedCharBounds, RenderedGlyphGeometry, build_coverage_vertices,
    color_is_grayscale, coverage_background_color, coverage_foreground_color,
    glyph_geometry_diagnostics_enabled, log_rendered_char_overlaps,
    trace_face_debug_enabled,
};
use super::{GlyphRenderStats, WgpuRenderer};

/// Per-pass glyph vertex batches keyed by atlas entry, split by pipeline.
pub(super) struct TextGlyphBatches {
    mask_data: Vec<(AnyAtlasEntry, [CoverageGlyphVertex; 6])>,
    subpixel_data: Vec<(AnyAtlasEntry, [CoverageGlyphVertex; 6])>,
    color_data: Vec<(AnyAtlasEntry, [GlyphVertex; 6])>,
    overhang_data: Vec<CoverageQuad>,
    rendered_char_bounds: Vec<RenderedCharBounds>,
}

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
            logical_w: frame.width,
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
        overlay_rect_vertices: &[RectVertex],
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
                log_rendered_char_overlaps(frame_id, pass_name, &batches.rendered_char_bounds);
            }

            self.draw_box_borders(ctx, want_overlay, spans);
            self.draw_stretch_vectors(ctx, want_overlay);
            self.draw_text_glyph_batches(ctx, want_overlay, glyph_atlas, &batches, stats);
            self.draw_text_decorations(ctx, want_overlay);
        }
        self.draw_inline_images(ctx, true);
    }

    /// Build the glyph vertex batches for one text pass: every glyph of the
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
    ) -> TextGlyphBatches {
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

        TextGlyphBatches {
            mask_data: out.mask,
            subpixel_data: out.subpixel,
            color_data: out.color,
            overhang_data: out.overhang,
            rendered_char_bounds: out.bounds,
        }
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

/// One pass's glyph vertex streams, split by pipeline, with the drawn
/// characters' bounds for the geometry diagnostics.
#[derive(Default)]
struct TextStreams {
    mask: Vec<(AnyAtlasEntry, [CoverageGlyphVertex; 6])>,
    subpixel: Vec<(AnyAtlasEntry, [CoverageGlyphVertex; 6])>,
    color: Vec<(AnyAtlasEntry, [GlyphVertex; 6])>,
    /// Coverage past the text area, blended over what is there.
    overhang: Vec<CoverageQuad>,
    bounds: Vec<RenderedCharBounds>,
    ink: Option<Vec<Option<Rect>>>,
}

/// The per-glyph atlas tessellation of one text pass.
struct TextTessellator<'r, 'p> {
    renderer: &'r WgpuRenderer,
    atlas: &'r mut WgpuGlyphAtlas,
    params: &'r FrameParams<'p>,
    want_overlay: bool,
    enable_subpixel: bool,
    seen_single_keys: &'r mut HashSet<GlyphKey>,
    seen_composed_keys: &'r mut HashSet<ComposedGlyphKey>,
    glyph_face_cache: Option<(FaceId, MaterializedFaceData)>,
    /// Collect [`RenderedCharBounds`] for the geometry diagnostics.
    geometry_diagnostics: bool,
}

impl TextTessellator<'_, '_> {
    #[inline]
    fn skip_ink<const INK_ONLY: bool>(&self, out: &mut TextStreams, index: usize, ink: Rect, clip: Option<Rect>) -> bool {
        if !self.geometry_diagnostics && self.params.glyph_cull_bounds.is_some_and(|bounds| !bounds.intersects(&ink)) {
            return true;
        }
        if !INK_ONLY { return false; }
        let Some(inks) = out.ink.as_mut() else { return true };
        if let Some((x, y, w, h)) = super::clip::clip_geometry(ink.x, ink.y, ink.width, ink.height, clip.as_ref()) {
            inks[index] = Some(inks[index].map_or(Rect::new(x, y, w, h), |old| {
                let (left, top) = (x.min(old.x), y.min(old.y));
                Rect::new(left, top, (x + w).max(old.right()) - left, (y + h).max(old.bottom()) - top)
            }));
        }
        true
    }

    fn tessellate<const INK_ONLY: bool>(&mut self, out: &mut TextStreams) {
        let frame_glyphs = self.params.frame_glyphs;
        let want_overlay = self.want_overlay;

        for (glyph_index, glyph) in frame_glyphs.glyphs.iter().enumerate() {
            if let FrameGlyph::Char {
                slot_id,
                char,
                composed,
                x,
                y,
                baseline,
                width,
                height,
                ascent,
                face_id,
                row_role,
                clip_rect,
                ..
            } = glyph
            {
                if row_role.is_chrome() != want_overlay {
                    continue;
                }

                // Resolve the face-derived attributes that used to be
                // inlined on the glyph. Glyphs arrive in face-runs, so a
                // one-entry cache avoids re-resolving per glyph.
                let paint = super::clip::FacePaint::new(
                    *face_id,
                    Rect::new(*x, *y, *width, *height),
                    *clip_rect,
                );
                let face_id = paint.face_id();
                let offset = self.params.offset;
                let effective_clip = moved(glyph.ink_clip(), offset);
                let rf = match self.glyph_face_cache {
                    Some((id, ref data)) if id == face_id => *data,
                    _ => {
                        let data = frame_glyphs.resolved_face(face_id);
                        self.glyph_face_cache = Some((face_id, data));
                        data
                    }
                };
                let fg = &rf.fg;
                let bg: Option<Color> = Some(rf.bg);
                let font_size = rf.font_size;

                let face = self.params.faces.get(&face_id);

                // Snap glyph origins, where they land in the target, to whole
                // physical pixels (`snap_glyph_origin`): the atlas key must be
                // position-invariant or scrolling re-rasterizes every glyph.
                let sf = self.renderer.scale_factor;
                let (x_int, y_int, x_bin, y_bin) =
                    snap_glyph_origin((*x + offset.0) * sf, (*baseline + offset.1) * sf);
                let cell = Rect::new(*x + offset.0, *y + offset.1, *width, *height);

                let subpixel_request = if self.enable_subpixel {
                    SubpixelRequest::Enabled
                } else {
                    SubpixelRequest::Disabled
                };
                // Only painting records atlas spans, and only on a miss.
                let misses_before = self.atlas.cache_misses_this_frame;
                let atlas_start = (!INK_ONLY).then(|| romacs_display_protocol::present_trace::stamp(
                    romacs_display_protocol::present_trace::Stage::AtlasUploadStart,
                    frame_glyphs.frame_placement.frame().get(),
                    frame_glyphs.presentation_id,
                )).flatten();
                let handles = if let Some(text) = composed {
                    self.seen_composed_keys.insert(ComposedGlyphKey {
                        text: text.clone(),
                        face_id,
                        font_size_bits: font_size.to_bits(),
                        font_identity: self.atlas.glyph_font_identity_for_char(face, *char),
                        glyph_stream_identity: self
                            .atlas
                            .glyph_stream_identity_for_composed(face, text),
                        x_bin,
                        y_bin,
                    });
                    self.atlas
                        .get_or_create_composed_atlas(
                            &self.renderer.device,
                            &self.renderer.queue,
                            text,
                            face_id,
                            font_size.to_bits(),
                            face,
                            x_bin,
                            y_bin,
                            subpixel_request,
                        )
                        .unwrap_or_default()
                } else {
                    let key = GlyphKey::for_cell(*char, face_id, font_size.to_bits(), (x_bin, y_bin), (face, glyph.box_vertical_edges().unwrap_or_default()), (*width, *height, *baseline - *y, sf));
                    self.seen_single_keys.insert(key.clone());
                    if trace_face_debug_enabled() && !want_overlay && !color_is_grayscale(*fg) {
                        tracing::info!(
                            "face-debug call={} milestone=before_get_or_create char={:?} face={} pos=({:.1},{:.1}) fg=({:.3},{:.3},{:.3},{:.3})",
                            self.params.face_debug_call_id,
                            char,
                            face_id,
                            x,
                            y,
                            fg.r,
                            fg.g,
                            fg.b,
                            fg.a
                        );
                    }
                    self.atlas
                        .get_or_create_atlas(
                            &self.renderer.device,
                            &self.renderer.queue,
                            &key,
                            face,
                            subpixel_request,
                        )
                        .into_iter()
                        .collect()
                };

                if self.atlas.cache_misses_this_frame != misses_before
                    && let Some(start) = atlas_start {
                        start.emit();
                        romacs_display_protocol::present_trace::record(
                            romacs_display_protocol::present_trace::Stage::AtlasUploadEnd,
                            frame_glyphs.frame_placement.frame().get(),
                            frame_glyphs.presentation_id,
                        );
                    }

                for handle in handles {
                    let entry = handle.entry;
                    let metrics = entry.metrics();
                    let uv = entry.uv();
                    let content_rect = entry.rect();
                    let glyph_x = (x_int as f32 + metrics.bearing_x) / sf;
                    let glyph_y = (y_int as f32 - metrics.bearing_y) / sf;
                    let glyph_w = content_rect.width() as f32 / sf;
                    let glyph_h = content_rect.height() as f32 / sf;
                    let raster_bounds = Rect::new(glyph_x, glyph_y, glyph_w, glyph_h);
                    let ink = Rect::new(glyph_x, glyph_y, glyph_w, glyph_h);
                    super::root_picture::reach::note(slot_id.window_id.get(), cell, ink);
                    if self.skip_ink::<INK_ONLY>(out, glyph_index, ink, effective_clip) {
                        continue;
                    }

                    let tex_u_min = uv.min()[0];
                    let tex_u_max = uv.max()[0];
                    let tex_v_min_base = uv.min()[1];
                    let tex_v_max_base = uv.max()[1];

                    let (glyph_x, glyph_w, tex_u_min, tex_u_max) =
                        if let Some(clip) = &effective_clip {
                            let full_w = glyph_w;
                            let u_range = tex_u_max - tex_u_min;
                            let mut x0 = glyph_x;
                            let mut w0 = glyph_w;
                            let mut u0 = tex_u_min;
                            let mut u1 = tex_u_max;
                            let left = clip.x;
                            let right = clip.x + clip.width;
                            if x0 < left {
                                let cut = left - x0;
                                if cut >= w0 {
                                    continue;
                                }
                                x0 = left;
                                w0 -= cut;
                                u0 += (cut / full_w) * u_range;
                            }
                            if x0 + w0 > right {
                                let cut = (x0 + w0) - right;
                                if cut >= w0 {
                                    continue;
                                }
                                w0 -= cut;
                                u1 -= (cut / full_w) * u_range;
                            }
                            (x0, w0, u0, u1)
                        } else {
                            (glyph_x, glyph_w, tex_u_min, tex_u_max)
                        };

                    let (glyph_y, glyph_h, tex_v_min, tex_v_max) =
                        if let Some(clip) = &effective_clip {
                            let full_h = glyph_h;
                            let v_range = tex_v_max_base - tex_v_min_base;
                            let mut y0 = glyph_y;
                            let mut h0 = glyph_h;
                            let mut v0 = tex_v_min_base;
                            let mut v1 = tex_v_max_base;
                            let top = clip.y;
                            let bottom = clip.y + clip.height;
                            if y0 < top {
                                let cut = top - y0;
                                if cut >= h0 {
                                    continue;
                                }
                                y0 = top;
                                h0 -= cut;
                                v0 += (cut / full_h) * v_range;
                            }
                            if y0 + h0 > bottom {
                                let cut = (y0 + h0) - bottom;
                                if cut >= h0 {
                                    continue;
                                }
                                h0 -= cut;
                                v1 -= (cut / full_h) * v_range;
                            }
                            (y0, h0, v0, v1)
                        } else {
                            (glyph_y, glyph_h, tex_v_min_base, tex_v_max_base)
                        };

                    if self.geometry_diagnostics
                        && glyph_w > CHAR_OVERLAP_MIN_AXIS
                        && glyph_h > CHAR_OVERLAP_MIN_AXIS
                    {
                        out.bounds.push(RenderedCharBounds {
                            glyph_index,
                            row_role: *row_role,
                            slot_id: *slot_id,
                            label: composed
                                .as_deref()
                                .map(str::to_owned)
                                .unwrap_or_else(|| char.to_string()),
                            face_id,
                            font_size,
                            geometry: RenderedGlyphGeometry::new(
                                cell,
                                Rect::new(glyph_x, glyph_y, glyph_w, glyph_h),
                                raster_bounds,
                            ),
                        });
                    }

                    // Determine effective foreground color.
                    // For the character under a filled box cursor, swap to
                    // cursor_fg (inverse video) when cursor is visible.
                    let mut effective_fg = *fg;
                    let mut effective_bg =
                        WgpuRenderer::face_background(face, bg)
                            .unwrap_or(Color::rgb(1.0, 1.0, 1.0));
                    if self.params.cursor_visible
                        && let Some(inverse) = self.params.cursor_inverse_video
                        && inverse.covers(glyph)
                    {
                        effective_fg = inverse.paint.glyph_foreground;
                        effective_bg = inverse.paint.body_background;
                    }

                    // Color glyphs use white vertex color (no tinting),
                    // mask glyphs use foreground color for tinting
                    let is_color = matches!(entry, AnyAtlasEntry::Color(_));
                    let color = if is_color {
                        [1.0, 1.0, 1.0, 1.0]
                    } else {
                        [effective_fg.r, effective_fg.g, effective_fg.b, effective_fg.a]
                    };
                    let subpixel_fg = coverage_foreground_color(effective_fg, effective_fg.a);
                    let subpixel_bg = coverage_background_color(effective_bg);

                    // Debug: log glyphs near y≈27 (where gray line appears in screenshot)
                    // and first few header glyphs (y < 5) to see row start
                    if !want_overlay && (glyph_y + glyph_h > 24.0 && glyph_y < 32.0) {
                        tracing::trace!(
                            "glyph_near_y27: char='{}' face={} pos=({:.1},{:.1}) size=({:.1},{:.1}) ascent={:.1} bottom={:.1} fg=({:.3},{:.3},{:.3},{:.3}) is_color={} cell=({:.1},{:.1},{:.1})",
                            if let Some(text) = composed {
                                text.to_string()
                            } else {
                                format!("{}", *char as u8 as char)
                            },
                            face_id,
                            glyph_x,
                            glyph_y,
                            glyph_w,
                            glyph_h,
                            *ascent,
                            glyph_y + glyph_h,
                            color[0],
                            color[1],
                            color[2],
                            color[3],
                            is_color,
                            *x,
                            *y,
                            *width,
                        );
                    }
                    if !want_overlay && *y < 1.0 {
                        tracing::trace!(
                            "first_row_glyph: char='{}' face={} cell=({:.1},{:.1},{:.1}) glyph_pos=({:.1},{:.1}) glyph_size=({:.1},{:.1}) ascent={:.1} fg=({:.3},{:.3},{:.3})",
                            if let Some(text) = composed {
                                text.to_string()
                            } else {
                                format!("{}", *char as u8 as char)
                            },
                            face_id,
                            *x,
                            *y,
                            *width,
                            glyph_x,
                            glyph_y,
                            glyph_w,
                            glyph_h,
                            *ascent,
                            color[0],
                            color[1],
                            color[2],
                        );
                    }

                    let vertices = [
                        GlyphVertex {
                            position: [glyph_x, glyph_y],
                            tex_coords: [tex_u_min, tex_v_min],
                            color,
                        },
                        GlyphVertex {
                            position: [glyph_x + glyph_w, glyph_y],
                            tex_coords: [tex_u_max, tex_v_min],
                            color,
                        },
                        GlyphVertex {
                            position: [glyph_x + glyph_w, glyph_y + glyph_h],
                            tex_coords: [tex_u_max, tex_v_max],
                            color,
                        },
                        GlyphVertex {
                            position: [glyph_x, glyph_y],
                            tex_coords: [tex_u_min, tex_v_min],
                            color,
                        },
                        GlyphVertex {
                            position: [glyph_x + glyph_w, glyph_y + glyph_h],
                            tex_coords: [tex_u_max, tex_v_max],
                            color,
                        },
                        GlyphVertex {
                            position: [glyph_x, glyph_y + glyph_h],
                            tex_coords: [tex_u_min, tex_v_max],
                            color,
                        },
                    ];

                    if is_color {
                        out.color.push((entry, vertices));
                        continue;
                    }
                    let opaque = if matches!(entry, AnyAtlasEntry::Subpixel(_)) { &mut out.subpixel } else { &mut out.mask };
                    let quad = build_coverage_vertices(glyph_x, glyph_y, glyph_w, glyph_h,
                        tex_u_min, tex_u_max, tex_v_min, tex_v_max, subpixel_fg, subpixel_bg);
                    push_coverage((entry, quad), (moved(*clip_rect, offset), effective_clip), opaque, &mut out.overhang);
                }
            }
        }
    }
}

impl WgpuRenderer {
    /// Draw one pass's glyph batches: mask glyphs, subpixel glyphs, ink
    /// past the text area, then color glyphs, batched by atlas page.
    fn draw_text_glyph_batches(
        &mut self,
        ctx: &mut FramePassCtx<'_, '_>,
        want_overlay: bool,
        glyph_atlas: &mut WgpuGlyphAtlas,
        batches: &TextGlyphBatches,
        stats: &mut GlyphRenderStats,
    ) {
        let render_pass = &mut ctx.pass;
        let logical_w = ctx.params.logical_w;
        let face_debug_call_id = ctx.params.face_debug_call_id;
        let TextGlyphBatches {
            mask_data,
            subpixel_data,
            color_data,
            overhang_data,
            ..
        } = batches;
        tracing::trace!(
            "render_frame_glyphs: role={:?} {} mask glyphs, {} color glyphs",
            want_overlay,
            mask_data.len(),
            color_data.len()
        );
        if trace_face_debug_enabled() {
            tracing::info!(
                "face-debug call={} milestone=after_glyph_loop overlay={} mask={} subpixel={} color={}",
                face_debug_call_id,
                want_overlay,
                mask_data.len(),
                subpixel_data.len(),
                color_data.len()
            );
        }
        // Debug: dump first few glyph positions
        if !mask_data.is_empty() && !want_overlay {
            for (i, (entry, verts)) in mask_data.iter().take(3).enumerate() {
                let p0 = verts[0].position;
                let c0 = verts[0].fg_color;
                tracing::trace!(
                    "  glyph[{}]: page={:?} pos=({:.1},{:.1}) color=({:.3},{:.3},{:.3},{:.3}) logical_w={:.1}",
                    i,
                    entry.binding_id_value(),
                    p0[0],
                    p0[1],
                    c0[0],
                    c0[1],
                    c0[2],
                    c0[3],
                    logical_w
                );
            }
        }

        // Draw grayscale coverage with the same foreground/background contract as LCD masks.
        // Batch consecutive glyphs sharing the same atlas page.
        if !mask_data.is_empty() {
            render_pass.set_pipeline(if ctx.params.frame_glyphs.background_alpha == 1.0 {
                ctx.pipes.grayscale_glyph()
            } else {
                ctx.pipes.transparent_glyph()
            });

            let all_vertices: Vec<CoverageGlyphVertex> = mask_data
                .iter()
                .flat_map(|(_, verts)| verts.iter().copied())
                .collect();

            if trace_face_debug_enabled() {
                for (idx, vertex) in all_vertices.iter().take(6).enumerate() {
                    let raw = bytemuck::bytes_of(vertex);
                    tracing::info!(
                        "face-debug call={} mask-vertex idx={} pos=({:.1},{:.1}) uv=({:.3},{:.3}) color=({:.3},{:.3},{:.3},{:.3}) raw={:02x?}",
                        face_debug_call_id,
                        idx,
                        vertex.position[0],
                        vertex.position[1],
                        vertex.tex_coords[0],
                        vertex.tex_coords[1],
                        vertex.fg_color[0],
                        vertex.fg_color[1],
                        vertex.fg_color[2],
                        vertex.fg_color[3],
                        raw,
                    );
                }
                if let Some((idx, vertex)) = all_vertices.iter().enumerate().find(|(_, v)| {
                    let [r, g, b, _] = v.fg_color;
                    (r - g).abs() > 0.001 || (g - b).abs() > 0.001
                }) {
                    let raw = bytemuck::bytes_of(vertex);
                    tracing::info!(
                        "face-debug call={} mask-vertex-colored idx={} pos=({:.1},{:.1}) uv=({:.3},{:.3}) color=({:.3},{:.3},{:.3},{:.3}) raw={:02x?}",
                        face_debug_call_id,
                        idx,
                        vertex.position[0],
                        vertex.position[1],
                        vertex.tex_coords[0],
                        vertex.tex_coords[1],
                        vertex.fg_color[0],
                        vertex.fg_color[1],
                        vertex.fg_color[2],
                        vertex.fg_color[3],
                        raw,
                    );
                } else {
                    tracing::info!(
                        "face-debug call={} mask-vertex-colored none",
                        face_debug_call_id
                    );
                }
            }

            let mask_upload = self
                .arenas
                .coverage
                .upload(&self.device, &self.queue, &all_vertices);
            stats.glyph_vertex_buffer_creations += 1;

            if let Some(ref upload) = mask_upload {
                render_pass.set_vertex_buffer(0, self.arenas.coverage.slice(upload));
            }

            let mut i = 0;
            while i < mask_data.len() {
                let (entry, _) = &mask_data[i];
                let page_id = entry.binding_id_value();
                let batch_start = i;
                i += 1;
                while i < mask_data.len() && mask_data[i].0.binding_id_value() == page_id {
                    i += 1;
                }
                let bg = match glyph_atlas.atlas_bind_group(*entry) {
                    Ok(bg) => bg,
                    Err(err) => {
                        tracing::warn!(?err, "skipping stale mask glyph batch");
                        continue;
                    }
                };
                let vert_start = (batch_start * 6) as u32;
                let vert_end = (i * 6) as u32;
                render_pass.set_bind_group(1, bg, &[]);
                stats.glyph_bind_group_changes += 1;
                render_pass.draw(vert_start..vert_end, 0..1);
                stats.glyph_draw_calls += 1;
            }
        }

        let arena = (&*self.device, &*self.queue, &mut self.arenas.coverage);
        draw_coverage(render_pass, ctx.pipes.subpixel_glyph(), subpixel_data, arena, glyph_atlas, stats);
        // Ink past the text area, over the fringe or padding already there.
        let arena = (&*self.device, &*self.queue, &mut self.arenas.coverage);
        draw_coverage(render_pass, ctx.pipes.transparent_glyph(), overhang_data, arena, glyph_atlas, stats);

        // Draw color glyphs with image pipeline (direct RGBA, e.g. color emoji)
        if !color_data.is_empty() {
            render_pass.set_pipeline(ctx.pipes.image());

            let all_vertices: Vec<GlyphVertex> = color_data
                .iter()
                .flat_map(|(_, verts)| verts.iter().copied())
                .collect();

            let color_upload = self
                .arenas
                .glyph
                .upload(&self.device, &self.queue, &all_vertices);
            stats.glyph_vertex_buffer_creations += 1;

            if let Some(ref upload) = color_upload {
                render_pass.set_vertex_buffer(0, self.arenas.glyph.slice(upload));
            }

            let mut i = 0;
            while i < color_data.len() {
                let (entry, _) = &color_data[i];
                let page_id = entry.binding_id_value();
                let batch_start = i;
                i += 1;
                while i < color_data.len() && color_data[i].0.binding_id_value() == page_id {
                    i += 1;
                }
                let bg = match glyph_atlas.atlas_bind_group(*entry) {
                    Ok(bg) => bg,
                    Err(err) => {
                        tracing::warn!(?err, "skipping stale color glyph batch");
                        continue;
                    }
                };
                let vert_start = (batch_start * 6) as u32;
                let vert_end = (i * 6) as u32;
                render_pass.set_bind_group(1, bg, &[]);
                stats.glyph_bind_group_changes += 1;
                render_pass.draw(vert_start..vert_end, 0..1);
                stats.glyph_draw_calls += 1;
            }
        }
    }

    /// Draw underline/overline/strike-through decorations for one text pass,
    /// over its glyphs. Box borders draw apart, from merged box spans.
    fn draw_text_decorations(&mut self, ctx: &mut FramePassCtx<'_, '_>, want_overlay: bool) {
        let mut vertices: Vec<RectVertex> = Vec::new();
        self.add_char_decorations(&mut vertices, ctx.params, want_overlay);
        // Stretches (align-to gaps in a mode line) take their face's lines too.
        self.add_stretch_decorations(&mut vertices, ctx.params, want_overlay);
        self.draw_rect_vertex_layer(&mut ctx.pass, ctx.pipes.rect(), &vertices);
    }

    /// Add to VERTICES the lines of PARAMS' characters of one text pass
    /// (chrome rows' when `want_overlay`), each clipped as its glyph is.
    fn add_char_decorations(&self, vertices: &mut Vec<RectVertex>, params: &FrameParams<'_>, want_overlay: bool) {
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
            super::clip::clip_new_rect_vertices(vertices, start, moved(paint.clip(), params.offset).as_ref());
            // A wave or a low underline can leave the cell.
            super::root_picture::reach::note_points(window_id.get(), Rect::new(gx, gy, *width, *height),
                                                    vertices[start..].iter().map(|v| v.position));
        }
    }

    /// Add to VERTICES the lines PARAMS' stretches of one text pass (chrome
    /// rows' when `want_overlay`) take from their faces, each clipped as it is.
    fn add_stretch_decorations(&self, vertices: &mut Vec<RectVertex>, params: &FrameParams<'_>, want_overlay: bool) {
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
            super::clip::clip_new_rect_vertices(vertices, start, moved(paint.clip(), params.offset).as_ref());
            super::root_picture::reach::note_points(window_id.get(), Rect::new(gx, gy, *width, *height),
                                                    vertices[start..].iter().map(|v| v.position));
        }
    }

    /// Draw merged box-span borders for one text pass.
    fn draw_box_borders(&mut self, ctx: &mut FramePassCtx<'_, '_>, want_overlay: bool, spans: &BoxSpanSet) {
        let (faces, (dx, dy)) = (ctx.params.faces, ctx.params.offset);
        let mut vertices: Vec<RectVertex> = Vec::new();
        for span in spans.spans.iter().filter(|span| span.row_role.is_chrome() == want_overlay) {
            let start = vertices.len();
            if let Some(face) = faces.get(&span.face_id) {
                self.append_box_border_geometry(&mut vertices, span, face, ctx.params.device_scale, dx, dy);
            }
            super::root_picture::reach::note_points(span.window, Rect::new(span.x + dx, span.y + dy, span.width, span.height),
                                                    vertices[start..].iter().map(|v| v.position));
        }
        self.draw_rect_vertex_layer(&mut ctx.pass, ctx.pipes.rect(), &vertices);
    }
}
