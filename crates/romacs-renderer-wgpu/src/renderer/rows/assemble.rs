//! A frame's layers assembled from its rows: each looked up, the pages of
//! those kept pinned, the rest tessellated, then all moved to where they
//! are, in frame order, the character under a filled box cursor painted
//! inverse as it is moved. A frame drawn whole is the same with no row kept.

use romacs_display_protocol::frame_glyphs::{FrameGlyph, FrameGlyphBuffer};
use romacs_display_protocol::present_trace::Stage;
use romacs_display_protocol::types::Rect;

use super::super::super::glyph_atlas::WgpuGlyphAtlas;
use super::super::cursor_presentation::InverseVideoCell;
use super::super::films::PlacedFilms;
use super::super::frame_pass::FrameParams;
use super::super::glyph_pass::{GlyphLayers, LayerUploads, Tessellated, Under, count_text};
use super::super::glyphs::{coverage_background_color, coverage_foreground_color};
use super::super::layer_backgrounds::RowBgBands;
use super::super::panes::PaneVertices;
use super::super::layer_text::{CoveragePaint, Inverse, SeenGlyphKeys};
use super::super::{GlyphRenderStats, WgpuRenderer};
use super::key::{Paints, clipped_key, row_key};
use super::segments::{Segment, opened, rows};
use super::{Row, RowCache};
use crate::cost;

/// Where a row's instances come from.
#[derive(Clone, Copy)]
enum Look {
    /// The cache, under this key.
    Kept(u64),
    /// Tessellated under clips open top and bottom, kept under this key.
    Open(u64),
    /// Tessellated cut to its clips' rows, kept under this key.
    Cut(u64),
}

/// The smallest whole logical span, up to 64 pixels, that is whole device
/// pixels at SCALE; none at a scale with no such span.
fn period(scale: f32) -> Option<f32> {
    (1_u8..=64).map(f32::from).find(|span| (span * scale).fract() == 0.0)
}

/// The origin of a row whose top is TOP: the last multiple of PERIOD at or
/// above it, so that moving the row moves it whole device pixels; the
/// frame's own top without one.
fn origin(top: f32, period: Option<f32>) -> f32 {
    period.map_or(0.0, |period| (top / period).floor() * period)
}

impl WgpuRenderer {
    /// The layers PARAMS' frame draws, uploaded, its rows kept in CACHE:
    /// the last frame's again when this one repeats it, else each row from
    /// the cache where it holds it and tessellated through ATLAS where not,
    /// and the layers uploaded in the frame submission of EPOCH.
    pub(in crate::renderer) fn row_layers<'c>(&self, params: &FrameParams<'_>, atlas: &mut WgpuGlyphAtlas, cache: &'c mut RowCache, epoch: u64)
                                              -> (&'c GlyphLayers, &'c LayerUploads) {
        let frame = params.frame_glyphs;
        let under = Under::of(self.scale_factor, frame, atlas);
        cache.begin(under);
        if frame.has_surfaces() {
            cost::add(cost::SURFACE_REPAINTS, 1);
        }
        if cache.picture.repeats(under, params, atlas) {
            cost::add(cost::ROOT_REPLAYS, 1);
            cache.picture.replay(epoch);
        } else {
            cache.frame += 1;
            let refusals = atlas.refusals();
            let mut layers = self.assemble(params, atlas, cache);
            layers.panes = PaneVertices::of(frame, self.scale_factor);
            cache.picture.show(under, params, (layers, atlas.refusals() == refusals), (&self.device, &self.queue), epoch);
            cache.evict();
        }
        cost::add(cost::ROWS_CACHE_BYTES, cache.bytes);
        cache.picture.drawn()
    }

    /// PARAMS' frame's layers, from CACHE's rows and new ones through ATLAS.
    fn assemble(&self, params: &FrameParams<'_>, atlas: &mut WgpuGlyphAtlas, cache: &mut RowCache) -> GlyphLayers {
        let frame = params.frame_glyphs;
        let _tessellate = crate::diagnostics::Span::new(Stage::TessellateStart, Stage::TessellateEnd,
                                                        frame.frame_placement.frame().get(), frame.presentation_id);
        let rows = rows(&frame.rows);
        let (mut stats, mut seen) = counted(frame);
        let period = period(self.scale_factor);
        let mut paints = Paints::new(frame);
        // Every kept row's pages are pinned before any row is tessellated.
        let looks: Vec<Look> = rows.segments.iter().map(|segment| cache.look(segment, &mut paints, period, atlas)).collect();
        let kept = looks.iter().filter(|look| matches!(look, Look::Kept(_))).count();
        let keys: Vec<u64> = rows.segments.iter().zip(looks)
            .map(|(segment, look)| self.fill(params, (segment, origin(segment.top, period)), look, atlas, (cache, seen.as_mut())))
            .collect();
        (stats.unique_single_glyph_keys, stats.unique_composed_glyph_keys) = seen.map_or((0, 0), |seen| seen.counts());
        stats.rows_tessellated = rows.segments.len() - kept;
        cost::add(cost::ROWS_REUSED, kept);
        cost::add(cost::ROWS_TESSELLATED, stats.rows_tessellated);
        let mut out = (self.direct_layers(params, &rows.direct), PlacedFilms::default());
        for (segment, key) in rows.segments.iter().zip(keys) {
            if let Some(row) = cache.rows.get(&key) {
                move_row(&mut out, (params, self.scale_factor), (segment, origin(segment.top, period)), &row.layers);
            }
        }
        out.0.finish((params, self.scale_factor), out.1, stats)
    }

    /// The layers PARAMS' frame draws, each of its rows tessellated through
    /// ATLAS for them and none kept.
    pub(in crate::renderer) fn whole_layers(&self, params: &FrameParams<'_>, atlas: &mut WgpuGlyphAtlas) -> GlyphLayers {
        let rows = rows(&params.frame_glyphs.rows);
        let (mut stats, mut seen) = counted(params.frame_glyphs);
        let mut out = (self.direct_layers(params, &rows.direct), PlacedFilms::default());
        for segment in &rows.segments {
            let row = self.tessellate_row(params, segment, false, atlas, seen.as_mut());
            move_row(&mut out, (params, self.scale_factor), (segment, 0.0), &row);
        }
        (stats.unique_single_glyph_keys, stats.unique_composed_glyph_keys) = seen.map_or((0, 0), |seen| seen.counts());
        out.0.finish((params, self.scale_factor), out.1, stats)
    }

    /// The key of SEGMENT's row from ORIGIN as LOOK found it, tessellating
    /// it through ATLAS into CACHE unless kept, its keys counted in SEEN.
    fn fill<'f>(&self, params: &FrameParams<'f>, (segment, origin): (&Segment<'f>, f32), look: Look,
                atlas: &mut WgpuGlyphAtlas, (cache, mut seen): (&mut RowCache, Option<&mut SeenGlyphKeys>)) -> u64 {
        let (key, open) = match look {
            Look::Kept(key) => return key,
            Look::Open(key) => (key, true),
            Look::Cut(key) => (key, false),
        };
        if cache.drawn(key).is_none() {
            let refusals = atlas.refusals();
            let row = self.tessellate_row(&from_origin(params, origin), segment, open, atlas, seen.as_deref_mut());
            cache.insert(key, Row::new(row, cache.frame, atlas.refusals() == refusals));
        }
        let clip = (segment.clip.0 - origin, segment.clip.1 - origin);
        if !open || cache.drawn(key).is_some_and(|row| row.inside(clip)) {
            return key;
        }
        self.fill(params, (segment, origin), Look::Cut(clipped_key(key, segment, origin)), atlas, (cache, seen))
    }

    /// SEGMENT's row tessellated as PARAMS place it through ATLAS, under
    /// clips open top and bottom when OPEN, its cursor not drawn.
    fn tessellate_row<'f>(&self, params: &FrameParams<'f>, segment: &Segment<'f>, open: bool,
                          atlas: &mut WgpuGlyphAtlas, seen: Option<&mut SeenGlyphKeys>) -> Tessellated {
        let boxes = segment.boxes(params.frame_glyphs);
        segment.with_glyphs(|glyphs| {
            if open {
                let opened: Vec<FrameGlyph> = glyphs.iter().map(|glyph| opened(glyph)).collect();
                return self.tessellate(params, (opened.iter(), segment.films(), boxes), atlas, seen);
            }
            self.tessellate(params, (glyphs.iter().copied(), segment.films(), boxes), atlas, seen)
        })
    }

    /// The layers of PARAMS' frame's DIRECT glyphs, drawn apart from its rows.
    fn direct_layers(&self, params: &FrameParams<'_>, direct: &[&FrameGlyph]) -> Tessellated {
        let (mut out, bands) = (Tessellated::default(), RowBgBands::default());
        for &glyph in direct {
            self.push_glyph(&mut out, params, (&bands, &[]), glyph);
        }
        out
    }
}

/// What the stats count of FRAME, and where its glyph keys are: nothing
/// unless they are on, as counting reads every glyph.
fn counted(frame: &FrameGlyphBuffer) -> (GlyphRenderStats, Option<SeenGlyphKeys>) {
    let mut stats = GlyphRenderStats::new();
    if !super::super::stats::stats_enabled() { return (stats, None); }
    count_text(frame.glyph_list().iter(), &mut stats);
    cost::add(cost::GLYPHS_WALKED, frame.len());
    (stats, Some(SeenGlyphKeys::default()))
}

/// PARAMS for a row drawn from ORIGIN to be kept: all of it.
fn from_origin<'f>(params: &FrameParams<'f>, origin: f32) -> FrameParams<'f> {
    FrameParams {
        frame_glyphs: params.frame_glyphs,
        faces: params.faces,
        cursor_visible: false,
        inverse: vec![],
        device_scale: params.device_scale,
        glyph_cull_bounds: None,
        drawable: params.drawable,
        offset: (params.offset.0, params.offset.1 - origin),
    }
}

/// Add ROW, SEGMENT's tessellated from ORIGIN, to OUT where the segment
/// is, its films in the target of PLACE: each character a visible filled
/// box cursor covers painted inverse.
fn move_row<'f>((out, films): &mut (Tessellated, PlacedFilms), place: (&FrameParams<'f>, f32), (segment, origin): (&Segment<'f>, f32), row: &Tessellated) {
    let on_row = |inverse: &&InverseVideoCell| {
        inverse.cursor.inverse_bounds().is_some_and(|bounds| segment.meets(inverse.cursor.window_id, bounds))
    };
    // A segment is one window's, which has one cursor.
    let Some(inverse) = place.0.inverse.iter().find(on_row) else {
        out.extend_moved(row, origin, None);
        row.place_films(films, place, (segment, origin), None);
        return;
    };
    let (fg, bg) = (inverse.paint.glyph_foreground, inverse.paint.body_background);
    let paint: CoveragePaint = (coverage_foreground_color(fg, fg.a), coverage_background_color(bg));
    segment.with_glyphs(|glyphs| {
        let patch = |rank: u32| glyphs.get(rank as usize).filter(|glyph| inverse.covers(glyph)).map(|_| paint);
        let ((x, y, width, height), (dx, dy)) = (inverse.cursor.rect(), place.0.offset);
        out.extend_moved(row, origin, Some(&Inverse { body: Rect::new(x + dx, y + dy, width, height), paint: &patch }));
        row.place_films(films, place, (segment, origin), Some(&patch));
    });
    cost::add(cost::CURSOR_ROWS, 1);
}

impl RowCache {
    /// Where SEGMENT's row of FRAME comes from, from its origin by PERIOD,
    /// its faces' paint in PAINTS: kept, its pages pinned in ATLAS, or to
    /// tessellate; a row that lacks a glyph is never kept.
    fn look(&mut self, segment: &Segment<'_>, paints: &mut Paints<'_>, period: Option<f32>,
            atlas: &mut WgpuGlyphAtlas) -> Look {
        let origin = origin(segment.top, period);
        let open = row_key(paints, segment, origin);
        let clip = (segment.clip.0 - origin, segment.clip.1 - origin);
        let this = self.frame;
        match self.rows.get_mut(&open).filter(|row| row.whole) {
            None => Look::Open(open),
            Some(row) if row.inside(clip) => if row.keep(atlas, this) { Look::Kept(open) } else { Look::Open(open) },
            Some(_) => {
                let cut = clipped_key(open, segment, origin);
                let kept = self.rows.get_mut(&cut).filter(|row| row.whole).is_some_and(|row| row.keep(atlas, this));
                if kept { Look::Kept(cut) } else { Look::Cut(cut) }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use romacs_display_protocol::types::Px;
    use super::{origin, period};

    /// A row moves whole device pixels at any scale with a whole span.
    #[test]
    fn origins_lie_on_whole_device_pixels() {
        assert_eq!(period(1.0), Some(1.0));
        assert_eq!(period(2.0), Some(1.0));
        assert_eq!(period(1.25), Some(4.0));
        assert_eq!(period(1.5), Some(2.0));
        assert_eq!(Px(origin(13.0, period(1.25))), Px(12.0));
        assert_eq!(Px(origin(-3.0, period(1.5))), Px(-4.0));
        assert_eq!(Px(origin(13.0, None)), Px(0.0));
    }
}
