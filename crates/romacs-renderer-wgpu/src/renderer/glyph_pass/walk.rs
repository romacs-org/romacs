//! The two walks a glyph pass takes over its frame's glyphs: a survey of
//! what only whole rows tell (background bands, box runs, text rows), then
//! one emitting every layer glyph by glyph into buckets kept in draw order.

use romacs_display_protocol::FrameFaceMap;
use romacs_display_protocol::frame_glyphs::{FrameGlyph, FrameGlyphBuffer};
use romacs_display_protocol::present_trace::Stage;

use super::super::super::glyph_atlas::WgpuGlyphAtlas;
use super::super::super::vertex::RectInstance;
use super::super::frame_pass::{BoxSpanAccumulator, BoxSpanSet, FrameParams};
use super::super::glyphs::{glyph_geometry_diagnostics_enabled, trace_face_debug_enabled};
use super::super::layer_backgrounds::{BackgroundBuckets, RowBgBands, RowBgBandsBuilder};
use super::super::layer_text::{PassLines, SeenGlyphKeys, TextStreams, TextTessellator, subpixel_allowed};
use super::super::{GlyphRenderStats, WgpuRenderer};
use super::GlyphLayers;

/// What the survey learns of a frame for the emitting walk.
#[derive(Default)]
struct Survey {
    bands: RowBgBandsBuilder,
    boxes: BoxSpanAccumulator,
    /// Each pass's last text row, its window's and row's, and its row count.
    rows: [(Option<(i64, u32)>, usize); 2],
}

/// The layers the emitting walk fills, each pass's lines and text apart:
/// the text rows' first, then the chrome rows'.
#[derive(Default)]
struct Emitted {
    backgrounds: BackgroundBuckets,
    borders: Vec<RectInstance>,
    lines: [PassLines; 2],
    text: [TextStreams; 2],
}

impl WgpuRenderer {
    /// Collect every layer PARAMS' frame draws, its text through ATLAS.
    pub(in crate::renderer) fn collect_glyph_layers(&mut self, params: &FrameParams<'_>, atlas: &mut WgpuGlyphAtlas) -> GlyphLayers {
        let frame = params.frame_glyphs;
        let mut stats = GlyphRenderStats::new();
        stats.total_frame_glyphs = frame.glyphs.len();
        crate::cost::add(crate::cost::GLYPHS_WALKED, frame.glyphs.len());
        let survey = survey(frame, params.faces, &mut stats);
        let mut seen = super::super::stats::stats_enabled().then(SeenGlyphKeys::default);
        let emitted = self.emit(params, &survey.bands.finish(), atlas, seen.as_mut());
        (stats.unique_single_glyph_keys, stats.unique_composed_glyph_keys) = seen.map_or((0, 0), |seen| seen.counts());
        let [backgrounds, fringes, overlay_backgrounds] = emitted.backgrounds.finish();
        GlyphLayers {
            box_spans: BoxSpanSet { spans: survey.boxes.finish() },
            backgrounds,
            fringes,
            overlay_backgrounds,
            chrome: self.chrome_layers(params, emitted.borders),
            text: emitted.text,
            lines: emitted.lines.map(PassLines::finish),
            stats,
        }
    }

    /// Emit every layer of PARAMS' frame, glyph by glyph: backgrounds
    /// banded by BANDS, borders, lines, and text through ATLAS, its keys
    /// counted in SEEN when the stats count them.
    fn emit(&self, params: &FrameParams<'_>, bands: &RowBgBands, atlas: &mut WgpuGlyphAtlas, seen: Option<&mut SeenGlyphKeys>) -> Emitted {
        let frame = params.frame_glyphs;
        let _tessellate = crate::diagnostics::Span::new(
            Stage::TessellateStart,
            Stage::TessellateEnd,
            frame.frame_placement.frame().get(),
            frame.presentation_id,
        );
        if trace_face_debug_enabled() {
            tracing::info!("face-debug call={} milestone=before_glyph_loop", params.face_debug_call_id);
        }
        let enable_subpixel = subpixel_allowed(atlas, frame);
        let geometry_diagnostics = glyph_geometry_diagnostics_enabled();
        let mut text =
            TextTessellator { renderer: self, atlas, params, enable_subpixel, seen, glyph_face_cache: None, geometry_diagnostics };
        let mut out = Emitted::default();
        for (index, glyph) in frame.glyphs.iter().enumerate() {
            self.push_background(&mut out.backgrounds, params, bands, glyph);
            self.push_border(&mut out.borders, glyph, params.offset);
            if let Some(role) = glyph.row_role() {
                self.push_lines(&mut out.lines[usize::from(role.is_chrome())], params, glyph);
            }
            text.tessellate_glyph(&mut out.text, index, glyph);
        }
        out
    }
}

/// Survey FRAME, whose faces are FACES, counting its text into STATS.
fn survey(frame: &FrameGlyphBuffer, faces: &FrameFaceMap, stats: &mut GlyphRenderStats) -> Survey {
    let mut survey = Survey::default();
    for glyph in &frame.glyphs {
        survey.bands.note(frame, faces, glyph);
        survey.boxes.push_glyph(glyph, faces);
        if let FrameGlyph::Char { window_id, slot_id, row_role, composed, .. } = glyph {
            stats.text_glyphs += 1;
            stats.composed_glyphs += usize::from(composed.is_some());
            // A pass's text rows: runs of its characters on one window's row.
            let (last, rows) = &mut survey.rows[usize::from(row_role.is_chrome())];
            let row = Some((window_id.get(), slot_id.row));
            if row != *last {
                (*last, *rows) = (row, *rows + 1);
            }
        }
    }
    let rows = survey.rows[0].1 + survey.rows[1].1;
    stats.rows_tessellated += rows;
    crate::cost::add_rows(rows);
    survey
}
