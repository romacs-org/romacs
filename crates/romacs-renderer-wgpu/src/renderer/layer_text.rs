//! Text phases of `render_frame_glyphs` (z-order steps 4-6): box borders,
//! glyph batches, and text decorations, run once for buffer text and once for
//! overlay (mode-line/echo) text.

use romacs_display_protocol::px;
use super::geometry::add_rect;
use romacs_display_protocol::types::{FaceId, Rect};

mod tessellator;
pub(super) use tessellator::{CoveragePaint, Inverse, SeenGlyphKeys, TextStreams, TextTessellator, moved_bounds, subpixel_allowed};

use romacs_display_protocol::face::{FaceAttributes, UnderlineStyle};

use super::clip::moved;
use super::text_geometry::{UnderlineRun, underline_segments};
use romacs_display_protocol::frame_glyphs::{FrameGlyph, MaterializedFaceData, TextBlock};

use super::super::glyph_atlas::{GlyphKey, WgpuGlyphAtlas};
use super::super::vertex::{QUAD_VERTICES, RectInstance};
use super::dynamic_buffer::VertexUpload;
use super::films::FilmRuns;
use super::frame_pass::{BoxSpan, FrameParams, FramePassCtx};
use super::glyph_pass::{GlyphLayers, LayerUploads};
use super::overhang::draw_page_runs;
use super::{GlyphRenderStats, VertexArenas, WgpuRenderer};

/// The slices one text pass draws, one per nonempty stream across all pages.
#[derive(Default)]
pub(super) struct TextUploads {
    mask: Option<VertexUpload>,
    subpixel: Option<VertexUpload>,
    overhang: Option<VertexUpload>,
    color: Option<VertexUpload>,
}

impl TextUploads {
    pub(super) fn count(&self) -> usize {
        [&self.mask, &self.subpixel, &self.overhang, &self.color].into_iter().flatten().count()
    }
}

impl TextStreams {
    pub(super) fn upload(&self, device: &wgpu::Device, queue: &wgpu::Queue, arenas: &mut VertexArenas) -> TextUploads {
        TextUploads {
            mask: arenas.coverage.upload(device, queue, self.mask.quads()),
            subpixel: arenas.coverage.upload(device, queue, self.subpixel.quads()),
            overhang: arenas.coverage.upload(device, queue, self.overhang.quads()),
            color: arenas.glyph.upload(device, queue, self.color.quads().as_flattened()),
        }
    }
}

/// One text pass's decoration lines, kept apart by kind so they draw as
/// they always have: the characters', then the stretches'.
#[derive(Default)]
pub(super) struct PassLines {
    chars: Vec<RectInstance>,
    stretches: Vec<RectInstance>,
    /// The last face a character's lines resolved.
    face: Option<(FaceId, MaterializedFaceData)>,
    /// The underline the pass's characters are running.
    underline: UnderlineRun,
}

impl PassLines {
    /// The lines, in draw order.
    pub(super) fn finish(mut self) -> Vec<RectInstance> {
        self.chars.append(&mut self.stretches);
        self.chars
    }

    /// Add OTHER's lines after these, each kind after its own, moved DY down.
    pub(super) fn extend_moved(&mut self, other: &Self, dy: f32) {
        extend_moved_rects(&mut self.chars, &other.chars, dy);
        extend_moved_rects(&mut self.stretches, &other.stretches, dy);
    }

    /// Every line it holds.
    pub(super) fn rects(&self) -> impl Iterator<Item = &RectInstance> {
        self.chars.iter().chain(&self.stretches)
    }
}

/// Add FROM's rects to TO, moved DY down.
pub(super) fn extend_moved_rects(to: &mut Vec<RectInstance>, from: &[RectInstance], dy: f32) {
    to.extend(from.iter().map(|rect| RectInstance { bounds: moved_bounds(rect.bounds, dy), ..*rect }));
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
            inverse: vec![],
            device_scale,
            glyph_cull_bounds: Some(area),
            drawable: area,
            offset: (0.0, 0.0),
        };
        let enable_subpixel = subpixel_allowed(atlas, frame);
        let mut out = TextStreams { ink: Some(vec![None; frame.len()]), ..Default::default() };
        TextTessellator {
            renderer: self, atlas, params: &params, enable_subpixel,
            seen: None,
            glyph_face_cache: None,
            films: FilmRuns(&[]),
        }.tessellate::<true>(&mut out, false);
        out.ink.unwrap_or_default()
    }

    /// Draw text, the buffer's inline media and chrome in correct z-order.
    ///
    /// Pass 0 (non-overlay): buffer text (with cursor fg swap for inverse video),
    /// then the buffer's inline images and shader surfaces (`draw_buffer_media`).
    /// Pass 1 (overlay): chrome backgrounds and pills, chrome text, chrome images.
    ///
    /// So a floating pane header's pill shows over a browser's or document's surface.
    pub(super) fn draw_text_and_overlay_passes(
        &mut self,
        ctx: &mut FramePassCtx<'_, '_>,
        (layers, uploads): (&GlyphLayers, &LayerUploads),
        glyph_atlas: &mut WgpuGlyphAtlas,
        stats: &mut GlyphRenderStats,
    ) {
        for (pass, streams) in layers.text.iter().enumerate() {
            let want_overlay = pass == 1;
            // === Step 3: buffer media, then overlay backgrounds before overlay text ===
            if want_overlay {
                uploads.panes.dim_under_media(ctx);
                self.draw_buffer_media(ctx, &layers.media);
                self.draw_overlay_background_layer(ctx, uploads.box_fills[1].as_ref(), uploads.overlay_backgrounds.as_ref());
            }
            // Box runs' edges, under the pass's text.
            if let Some(edges) = &uploads.box_edges[pass] {
                edges.draw_quads(&mut ctx.pass, ctx.pipes.quad());
            }
            // Tree connectors and rules, over their rows' backgrounds.
            uploads.vectors[pass].draw(ctx);
            Self::draw_text_glyph_batches(ctx, glyph_atlas, streams, &uploads.text[pass], stats);
            // Underlines, overlines and strike-throughs, over the glyphs.
            if let Some(lines) = &uploads.lines[pass] {
                lines.draw_quads(&mut ctx.pass, ctx.pipes.quad());
            }
        }
        self.draw_inline_images(ctx, &layers.media, true);
    }
}

impl WgpuRenderer {
    /// Draw one pass's glyph streams: mask glyphs, subpixel glyphs, ink
    /// past the text area, then color glyphs, a draw per atlas page run.
    fn draw_text_glyph_batches(
        ctx: &mut FramePassCtx<'_, '_>,
        glyph_atlas: &WgpuGlyphAtlas,
        streams: &TextStreams,
        uploads: &TextUploads,
        stats: &mut GlyphRenderStats,
    ) {
        let pass = &mut ctx.pass;
        // Grayscale coverage keeps the foreground/background contract of LCD masks.
        let grayscale =
            if super::is_opaque(ctx.params.frame_glyphs.background_alpha) { ctx.pipes.grayscale_glyph() } else { ctx.pipes.transparent_glyph() };
        let coverage = [
            (grayscale, &streams.mask, &uploads.mask),
            (ctx.pipes.subpixel_glyph(), &streams.subpixel, &uploads.subpixel),
            // Ink past the text area, over the fringe or padding already there.
            (ctx.pipes.transparent_glyph(), &streams.overhang, &uploads.overhang),
        ];
        for (pipeline, runs, upload) in coverage {
            draw_page_runs(pass, pipeline, runs, upload.as_ref(), (glyph_atlas, &mut *stats), |pass, quads| pass.draw(QUAD_VERTICES, quads));
        }
        // Color glyphs (color emoji) draw their RGBA through the image pipeline.
        draw_page_runs(pass, ctx.pipes.image(), &streams.color, uploads.color.as_ref(), (glyph_atlas, stats), |pass, quads| {
            pass.draw(quads.start.saturating_mul(6)..quads.end.saturating_mul(6), 0..1);
        });
    }

    /// Add GLYPH's lines, a character's over BOXES or a stretch's, to its pass's OUT.
    pub(super) fn push_lines(out: &mut PassLines, params: &FrameParams<'_>, boxes: &[&TextBlock], glyph: &FrameGlyph) {
        match glyph {
            FrameGlyph::Char { .. } | FrameGlyph::Shaped { .. } => Self::push_char_lines(out, params, boxes, glyph),
            // Stretches (align-to gaps in a mode line) take their face's lines too.
            FrameGlyph::Stretch { .. } => Self::push_stretch_lines(&mut out.stretches, params, glyph),
            _ => {}
        }
    }

    /// Add the lines of GLYPH, a character over BOXES, to OUT, clipped as it
    /// is, in its ink where they have no colour of their own.
    fn push_char_lines(out: &mut PassLines, params: &FrameParams<'_>, boxes: &[&TextBlock], glyph: &FrameGlyph) {
        let (FrameGlyph::Char { window_id, x, y, baseline, width, height, ascent, face_id, clip_rect, .. } | FrameGlyph::Shaped { window_id, x, y, baseline, width, height, ascent, face_id, clip_rect, .. }) = glyph else { return };
        let (frame, (dx, dy)) = (params.frame_glyphs, params.offset);
        let paint = super::clip::FacePaint::new(*face_id, Rect::new(*x, *y, *width, *height), *clip_rect);
        let face_id = paint.face_id();
        let rf = match out.face {
            Some((id, data)) if id == face_id => data,
            _ => out.face.insert((face_id, frame.resolved_face(face_id))).1,
        };
        let (ul_position, ul_thick) = frame.faces.get(&face_id)
            .map(|f| (f.underline_placement, px::signed(i64::from(f.underline_thickness)))).unwrap_or_default();
        let (gx, gy, baseline_y) = (*x + dx, *y + dy, *baseline + dy);
        let ink = || super::blocks::ink(boxes, glyph, rf.fg, super::blocks::base_behind(boxes, glyph, rf.bg));
        let vertices = &mut out.chars;
        let start = vertices.len();
        if rf.underline == UnderlineStyle::None {
            out.underline.end();
        } else {
            let color = rf.underline_color.unwrap_or_else(ink);
            let geometry = out.underline.geometry((window_id.get(), gx, baseline_y, *width), ul_position, rf.underline == UnderlineStyle::Wave,
                                                  || ul_position.resolve(gy, *height, baseline_y, ul_thick));
            underline_segments(rf.underline, (gx, *width), (geometry.top_y, geometry.thickness),
                               |x, y, w, h| add_rect(vertices, x, y, w, h, &color));
        }
        if rf.overline {
            add_rect(vertices, gx, gy, *width, ul_thick.max(1.0), &rf.overline_color.unwrap_or_else(ink));
        }
        if rf.strike_through
            && let Some(edge) = rf.strike_through_color
            && let FrameGlyph::Char { char: '\u{F60E}', composed: None, .. } = glyph
        {
            // A coloured strike supplies the second ink of a branch crossing.
            let context = (frame.faces.get(&face_id), glyph.box_vertical_edges().unwrap_or_default());
            let scale = params.device_scale.get();
            let cell = (Rect::new(gx, gy, *width, *height), baseline_y, scale);
            if let Some(bounds) = GlyphKey::for_cell('\u{F60E}', face_id, rf.font_size.to_bits(), context, cell).cell_box {
                let r = bounds.bridge_edge(gx, baseline_y, scale);
                let color = super::blocks::ink(boxes, glyph, edge, super::blocks::base_behind(boxes, glyph, rf.bg));
                add_rect(vertices, r.x, r.y, r.width, r.height, &color);
            }
        } else if rf.strike_through {
            // About a third of the ascent above the baseline.
            let color = rf.strike_through_color.unwrap_or_else(ink);
            add_rect(vertices, gx, baseline_y - *ascent / 3.0, *width, ul_thick.max(1.0), &color);
        }
        super::clip::clip_new_rects(vertices, start, moved(paint.clip(), params.offset).as_ref());
    }

    /// Add the lines GLYPH, a stretch, takes from its face to VERTICES,
    /// clipped as it is.
    fn push_stretch_lines(vertices: &mut Vec<RectInstance>, params: &FrameParams<'_>, glyph: &FrameGlyph) {
        let FrameGlyph::Stretch { x, y, width, height, face_id, clip_rect, .. } = glyph else { return };
        let (frame, (dx, dy)) = (params.frame_glyphs, params.offset);
        let paint = super::clip::FacePaint::new(*face_id, Rect::new(*x, *y, *width, *height), *clip_rect);
        let Some(face) = frame.faces.get(&paint.face_id()) else { return };
        let has = |line| face.attributes.contains(line);
        let (underline, overline, strike) =
            (has(FaceAttributes::UNDERLINE), has(FaceAttributes::OVERLINE), has(FaceAttributes::STRIKE_THROUGH));
        if !(underline || overline || strike) {
            return;
        }
        let (gx, gy, ascent) = (*x + dx, *y + dy, px::signed(i64::from(face.font_ascent)));
        let (baseline_y, ul_thick, fg) = (gy + ascent, px::signed(i64::from(face.underline_thickness)), face.foreground);
        let start = vertices.len();
        if underline {
            let color = face.underline_color.unwrap_or(fg);
            let geometry = face.underline_placement.resolve(gy, *height, baseline_y, ul_thick);
            underline_segments(face.underline_style, (gx, *width), (geometry.top_y, geometry.thickness),
                               |x, y, w, h| add_rect(vertices, x, y, w, h, &color));
        }
        if overline {
            add_rect(vertices, gx, gy, *width, ul_thick.max(1.0), &face.overline_color.unwrap_or(fg));
        }
        if strike {
            let color = face.strike_through_color.unwrap_or(fg);
            add_rect(vertices, gx, baseline_y - ascent / 3.0, *width, ul_thick.max(1.0), &color);
        }
        super::clip::clip_new_rects(vertices, start, moved(paint.clip(), params.offset).as_ref());
    }

    /// Add SPANS' fills and edges to FILLS and EDGES, each pass's apart:
    /// the text rows', then the chrome rows'.
    pub(super) fn push_box_spans((fills, edges): (&mut [Vec<RectInstance>; 2], &mut [Vec<RectInstance>; 2]),
                                 params: &FrameParams<'_>, spans: &[BoxSpan]) {
        let (dx, dy) = params.offset;
        for span in spans {
            let pass = usize::from(span.row_role.is_chrome());
            Self::append_required_box_background_fill_geometry(&mut fills[pass], span, dx, dy);
            if let Some(face) = params.faces.get(&span.face_id) {
                Self::append_box_border_geometry(&mut edges[pass], span, face, params.device_scale, dx, dy);
            }
        }
    }
}
