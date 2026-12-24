//! What a glyph pass draws of a row of its frame's glyphs: a survey of
//! what only the whole row tells (background bands, box runs), then a walk
//! emitting every layer glyph by glyph into buckets kept in draw order.

use romacs_display_protocol::display_rows::RowFilm;
use romacs_display_protocol::frame_glyphs::{FrameGlyph, TextBlock};
use romacs_display_protocol::types::Rect;

use super::super::super::glyph_atlas::{AnyAtlasEntry, WgpuGlyphAtlas};
use super::super::super::vertex::RectInstance;
use super::super::blocks::{BoxLayers, under_glyph};
use super::super::films::{FilmRuns, PlacedFilms};
use super::super::frame_pass::{BoxSpan, BoxSpanAccumulator, FrameParams};
use super::super::layer_backgrounds::{BackgroundBuckets, RowBgBands, RowBgBandsBuilder};
use super::super::layer_media::Media;
use super::super::layer_text::{
    CoveragePaint, PassLines, SeenGlyphKeys, TextStreams, TextTessellator, extend_moved_rects, subpixel_allowed,
};
use super::super::{GlyphRenderStats, WgpuRenderer};
use super::super::panes::PaneVertices;
use super::super::rows::Segment;
use super::GlyphLayers;
use super::vectors::{Mark, StretchVectors};

/// Every layer some of a frame's glyphs draw, kept apart by kind, each in
/// glyph order: the text rows' lines, text and boxes apart from the chrome
/// rows'.
#[derive(Default)]
pub(in crate::renderer) struct Tessellated {
    backgrounds: BackgroundBuckets,
    borders: Vec<RectInstance>,
    lines: [PassLines; 2],
    text: [TextStreams; 2],
    /// Box runs' fills (where an image leaves its slot bare) and edges.
    box_fills: [Vec<RectInstance>; 2],
    box_edges: [Vec<RectInstance>; 2],
    /// What draws tree connectors and rules.
    marks: [Vec<Mark>; 2],
    media: Vec<Media>,
}

impl Tessellated {
    /// Add OTHER's layers after these, each after its own kind, moved DY
    /// down; its characters' coverage painted as PAINT gives the paint of
    /// each by its place among them, when it gives one.
    pub(in crate::renderer) fn extend_moved(&mut self, other: &Self, dy: f32, paint: Option<&dyn Fn(u32) -> Option<CoveragePaint>>) {
        self.backgrounds.extend_moved(&other.backgrounds, dy);
        extend_moved_rects(&mut self.borders, &other.borders, dy);
        self.media.extend(other.media.iter().map(|media| media.moved(dy)));
        for pass in 0..2 {
            self.lines[pass].extend_moved(&other.lines[pass], dy);
            self.text[pass].extend_moved(&other.text[pass], dy, paint);
            extend_moved_rects(&mut self.box_fills[pass], &other.box_fills[pass], dy);
            extend_moved_rects(&mut self.box_edges[pass], &other.box_edges[pass], dy);
            self.marks[pass].extend(other.marks[pass].iter().map(|mark| mark.moved(dy)));
        }
    }

    /// Every rect it holds.
    fn rects(&self) -> impl Iterator<Item = &RectInstance> {
        let passes = (0..2).flat_map(|pass| {
            self.lines[pass].rects().chain(&self.box_fills[pass]).chain(&self.box_edges[pass])
        });
        self.backgrounds.rects().chain(&self.borders).chain(passes)
    }

    /// The top and bottom of everything it draws; None when it draws nothing.
    pub(in crate::renderer) fn y_extent(&self) -> Option<(f32, f32)> {
        let rects = self.rects().map(|rect| (rect.bounds[1], rect.bounds[3]));
        rects.chain(self.text.iter().flat_map(TextStreams::y_extents))
            .chain(self.marks.iter().flatten().map(Mark::reach))
            .chain(self.media.iter().filter_map(Media::y_extent))
            .reduce(|(top, bottom), (t, b)| (top.min(t), bottom.max(b)))
    }

    /// The atlas entries its text samples, a run's first for each run.
    pub(in crate::renderer) fn entries(&self) -> impl Iterator<Item = AnyAtlasEntry> + '_ {
        self.text.iter().flat_map(TextStreams::entries)
    }

    /// The bytes it holds.
    pub(in crate::renderer) fn bytes(&self) -> usize {
        let rects = self.rects().count() * size_of::<RectInstance>();
        rects + self.text.iter().map(TextStreams::bytes).sum::<usize>() + self.marks.iter().map(|marks| size_of_val(&**marks)).sum::<usize>()
            + size_of_val(&*self.media)
    }

    /// Add its films to FILMS, as those of SEGMENT, DY further down in the
    /// target of PLACE, over CURSOR (`PlacedFilms::add`).
    pub(in crate::renderer) fn place_films<'f>(&self, films: &mut PlacedFilms, place: (&FrameParams<'f>, f32), (segment, dy): (&Segment<'f>, f32),
                                               cursor: Option<(Rect, CoveragePaint)>) {
        for (pass, text) in self.text.iter().enumerate() {
            for mark in text.films() { films.add(pass, &mark.moved(dy), segment, place, cursor); }
        }
    }

    /// The layers a pass draws of PARAMS' frame at SCALE, with FILMS and STATS.
    pub(in crate::renderer) fn finish(mut self, (params, scale): (&FrameParams<'_>, f32), films: PlacedFilms, stats: GlyphRenderStats) -> GlyphLayers {
        for (text, quads) in self.text.iter_mut().zip(films.quads) { text.put_films_under(quads); }
        let ([backgrounds, fringes, overlay_backgrounds], windows) = self.backgrounds.finish();
        GlyphLayers {
            backgrounds,
            boxes: BoxLayers::of(params),
            windows: u32::try_from(windows).unwrap_or(u32::MAX),
            fringes,
            overlay_backgrounds,
            borders: self.borders,
            box_fills: self.box_fills,
            box_edges: self.box_edges,
            text: self.text,
            lines: self.lines.map(PassLines::finish),
            vectors: self.marks.map(|marks| StretchVectors::of(&marks, scale)),
            media: self.media,
            films: films.cast,
            panes: PaneVertices::default(),
            stats,
        }
    }
}

impl WgpuRenderer {
    /// Tessellate GLYPHS, a row of PARAMS' frame's over BOXES which shows
    /// FILMS, their text through ATLAS, its keys counted in SEEN when the
    /// stats count them. No cursor is drawn: it is put on as the row is
    /// moved to its place.
    pub(in crate::renderer) fn tessellate<'g>(
        &self,
        params: &FrameParams<'_>,
        (glyphs, films, boxes): (impl Iterator<Item = &'g FrameGlyph> + Clone, &[RowFilm], &[&TextBlock]),
        atlas: &mut WgpuGlyphAtlas,
        seen: Option<&mut SeenGlyphKeys>,
    ) -> Tessellated {
        let (bands, spans) = survey(params, glyphs.clone());
        let mut out = Tessellated::default();
        Self::push_box_spans((&mut out.box_fills, &mut out.box_edges), params, &spans);
        let enable_subpixel = subpixel_allowed(atlas, params.frame_glyphs);
        let mut text = TextTessellator { renderer: self, atlas, params, enable_subpixel, seen, glyph_face_cache: None, films: FilmRuns(films) };
        let mut glyphs = glyphs.enumerate().peekable();
        let mut previous = None;
        while let Some((index, glyph)) = glyphs.next() {
            let boxes = under_glyph(boxes, glyph);
            self.push_glyph(&mut out, params, (&bands, boxes), glyph);
            let next = glyphs.peek().map(|(_, g)| *g);
            text.tessellate_glyph(&mut out.text, (index, glyph), [previous, next], boxes);
            previous = Some(glyph);
        }
        out
    }

    /// Add GLYPH's background, border, lines, marks and media, as ROW, its background bands and the boxes under it, makes them, to OUT.
    pub(in crate::renderer) fn push_glyph(&self, out: &mut Tessellated, params: &FrameParams<'_>, row: (&RowBgBands, &[&TextBlock]), glyph: &FrameGlyph) {
        Self::push_background(&mut out.backgrounds, params, row, glyph);
        Self::push_border(&mut out.borders, glyph, params.offset);
        let Some(role) = glyph.row_role() else { return };
        let pass = usize::from(role.is_chrome());
        Self::push_lines(&mut out.lines[pass], params, glyph);
        match glyph {
            FrameGlyph::Stretch { .. } => out.marks[pass].extend(Mark::of(params, self.scale_factor, glyph)),
            FrameGlyph::Image { .. } | FrameGlyph::Surface { .. } => out.media.extend(Media::of(glyph, params.offset)),
            _ => {}
        }
    }
}

/// Count GLYPHS' characters and text rows into STATS.
pub(in crate::renderer) fn count_text<'g>(glyphs: impl Iterator<Item = &'g FrameGlyph>, stats: &mut GlyphRenderStats) {
    stats.total_frame_glyphs = 0;
    // Each pass's last text row, its window's and row's, and its row count.
    let mut rows: [(Option<(i64, u32)>, usize); 2] = Default::default();
    for glyph in glyphs {
        stats.total_frame_glyphs += 1;
        if let FrameGlyph::Char { window_id, slot_id, row_role, .. } | FrameGlyph::Shaped { window_id, slot_id, row_role, .. } = glyph {
            stats.text_glyphs += 1;
            stats.composed_glyphs += usize::from(matches!(glyph, FrameGlyph::Char { composed: Some(_), .. }));
            let (last, count) = &mut rows[usize::from(row_role.is_chrome())];
            let row = Some((window_id.get(), slot_id.row));
            if row != *last {
                (*last, *count) = (row, *count + 1);
            }
        }
    }
    stats.rows_tessellated = rows[0].1 + rows[1].1;
}

/// What GLYPHS of PARAMS' frame tell only whole: their rows' background
/// bands and their box runs.
fn survey<'g>(params: &FrameParams<'_>, glyphs: impl Iterator<Item = &'g FrameGlyph>) -> (RowBgBands, Vec<BoxSpan>) {
    let (frame, faces) = (params.frame_glyphs, params.faces);
    let mut bands = RowBgBandsBuilder::default();
    let mut boxes = BoxSpanAccumulator::default();
    for glyph in glyphs {
        bands.note(frame, faces, glyph);
        boxes.push_glyph(glyph, faces);
    }
    (bands.finish(), boxes.finish())
}
