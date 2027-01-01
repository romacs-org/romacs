//! One text pass's characters tessellated through the glyph atlas into
//! quads, batched by pipeline and atlas page in glyph order.

use std::sync::Arc;

use romacs_display_protocol::px;
use romacs_motion::Film;
use rustc_hash::FxHashSet;

use romacs_display_protocol::font::{ResolvedFontId, ResolvedGlyphId};
use romacs_display_protocol::frame_glyphs::{FrameGlyph, MaterializedFaceData, TextBlock};
use romacs_display_protocol::present_trace::{self, Stage};
use romacs_display_protocol::types::{Color, FaceId, Rect};

use super::super::super::glyph_atlas::{
    AnyAtlasEntry, ComposedGlyphKey, GlyphAtlasHandle, GlyphKey, SubpixelRequest, WgpuGlyphAtlas,
};
use super::super::super::vertex::{CoverageGlyphInstance, GlyphVertex};
use super::super::WgpuRenderer;
use super::super::clip::{FacePaint, clip_geometry, moved};
use super::super::films::{FilmMark, FilmPaint, FilmRuns, column_size};
use super::super::frame_pass::FrameParams;
use super::super::glyphs::{coverage_background_color, coverage_foreground_color};
use super::super::overhang::{PageRuns, clip_coverage, push_coverage};
use super::super::blocks::repainted;
use super::super::text_geometry::snap_glyph_origin;

/// One pass's glyph quad streams, split by pipeline and batched by atlas
/// page.
#[derive(Default)]
pub(in crate::renderer) struct TextStreams {
    pub(super) mask: PageRuns<CoverageGlyphInstance>,
    pub(super) subpixel: PageRuns<CoverageGlyphInstance>,
    pub(super) color: PageRuns<[GlyphVertex; 6]>,
    /// Coverage past the text area, blended over what is there.
    pub(super) overhang: PageRuns<CoverageGlyphInstance>,
    pub(super) ink: Option<Vec<Option<Rect>>>,
    /// The films, whose quads are made where their row is placed.
    pub(super) films: Vec<FilmMark>,
    /// Which of the pass's characters, by its place among them, drew each
    /// coverage quad: the mask's, the subpixel's, then the overhang's.
    pub(super) owners: [Vec<u32>; 3],
}

/// What a quad of one character is painted in: its foreground and its
/// background, as a coverage instance carries them.
pub(in crate::renderer) type CoveragePaint = ([f32; 4], [f32; 4]);

/// A filled box cursor on a row, whose characters are drawn inverse.
pub(in crate::renderer) struct Inverse<'c> {
    /// Its box, in the target.
    pub(in crate::renderer) body: Rect,
    /// What the character of a place among the pass's is painted in, when it covers it.
    pub(in crate::renderer) paint: &'c dyn Fn(u32) -> Option<CoveragePaint>,
}

impl Inverse<'_> {
    /// QUAD, a covered character's in PAINT: its ink on the cursor's box
    /// painted so, and what leans out of it as it was.
    fn over(&self, quad: CoverageGlyphInstance, paint: CoveragePaint) -> impl Iterator<Item = CoverageGlyphInstance> {
        let [left, top, right, bottom] = quad.bounds;
        let own = (quad.fg_color, quad.bg_color);
        repainted((Rect::new(left, top, right - left, bottom - top), own), self.body, paint)
            .filter_map(move |(part, (fg_color, bg_color))| Some(CoverageGlyphInstance { fg_color, bg_color, ..clip_coverage(quad, Some(&part))? }))
    }
}

impl TextStreams {
    /// Note that the character at INDEX drew every coverage quad not yet owned.
    fn own(&mut self, index: usize) {
        let index = u32::try_from(index).unwrap_or(u32::MAX);
        let lens = [self.mask.quads().len(), self.subpixel.quads().len(), self.overhang.quads().len()];
        for (owners, len) in self.owners.iter_mut().zip(lens) {
            owners.resize(len, index);
        }
    }

    /// Add OTHER's quads after these, moved DY down, those of the characters
    /// CURSOR covers painted inverse on it.
    pub(in crate::renderer) fn extend_moved(&mut self, other: &Self, dy: f32, cursor: Option<&Inverse<'_>>) {
        let streams = [(&mut self.mask, &other.mask), (&mut self.subpixel, &other.subpixel), (&mut self.overhang, &other.overhang)];
        for ((to, from), owners) in streams.into_iter().zip(&other.owners) {
            to.extend_parts(from, |at, quad, out| {
                let quad = CoverageGlyphInstance { bounds: moved_bounds(quad.bounds, dy), ..quad };
                let inverse = cursor.zip(owners.get(at)).and_then(|(cursor, &owner)| Some((cursor, (cursor.paint)(owner)?)));
                let Some((cursor, paint)) = inverse else { return out(quad) };
                cursor.over(quad, paint).for_each(out);
            });
        }
        self.color.extend_mapped(&other.color, |_, vertices| vertices.map(|v| GlyphVertex { position: [v.position[0], v.position[1] + dy], ..v }));
    }

    /// The films its characters show.
    pub(in crate::renderer) fn films(&self) -> &[FilmMark] { &self.films }

    /// Draw FILMS before all of its text, grayscale or not: a letter beside
    /// one that leans into its cell is over it.
    pub(in crate::renderer) fn put_films_under(&mut self, films: PageRuns<CoverageGlyphInstance>) {
        if films.quads().is_empty() { return; }
        let text = std::mem::replace(&mut self.mask, films);
        self.mask.extend_mapped(&text, |_, quad| quad);
    }

    /// The top and bottom of every quad it holds.
    pub(in crate::renderer) fn y_extents(&self) -> impl Iterator<Item = (f32, f32)> + '_ {
        let coverage = [&self.mask, &self.subpixel, &self.overhang].into_iter().flat_map(PageRuns::quads);
        coverage.map(|quad| (quad.bounds[1], quad.bounds[3]))
            .chain(self.color.quads().iter().map(|v| (v[0].position[1], v[2].position[1])))
            .chain(self.films.iter().map(FilmMark::reach))
    }

    /// The atlas entries its quads sample, a run's first for each run.
    pub(in crate::renderer) fn entries(&self) -> impl Iterator<Item = AnyAtlasEntry> + '_ {
        let coverage = [&self.mask, &self.subpixel, &self.overhang].into_iter().flat_map(PageRuns::entries);
        coverage.chain(self.color.entries()).chain(self.films.iter().map(FilmMark::entry))
    }

    /// The bytes its quads hold.
    pub(in crate::renderer) fn bytes(&self) -> usize {
        let coverage = self.mask.quads().len() + self.subpixel.quads().len() + self.overhang.quads().len();
        coverage * (size_of::<CoverageGlyphInstance>() + size_of::<u32>()) + size_of_val(self.color.quads()) + size_of_val(&*self.films)
    }
}

/// BOUNDS `[left, top, right, bottom]` moved DY down.
pub(in crate::renderer) fn moved_bounds([left, top, right, bottom]: [f32; 4], dy: f32) -> [f32; 4] {
    [left, top + dy, right, bottom + dy]
}

/// The distinct glyph keys a frame looks up, kept only for the render
/// stats (`ROMACS_RENDER_STATS`): hashing every key costs every frame.
#[derive(Default)]
pub(in crate::renderer) struct SeenGlyphKeys {
    single: FxHashSet<GlyphKey>,
    positioned: FxHashSet<(ResolvedFontId, ResolvedGlyphId, FaceId)>,
    composed: FxHashSet<ComposedGlyphKey>,
}

impl SeenGlyphKeys {
    /// How many distinct single and composed keys were seen.
    pub(in crate::renderer) fn counts(&self) -> (usize, usize) {
        (self.single.len() + self.positioned.len(), self.composed.len())
    }
}

/// What every atlas quad of one character shares: where its cell and
/// origin land, its clips, and the paint it is drawn in.
#[derive(Clone, Copy)]
struct CharPaint<'g> {
    index: usize,
    glyph: &'g FrameGlyph,
    face_id: FaceId,
    font_size: f32,
    /// Its origin in whole device pixels.
    origin: (f32, f32),
    /// The text area its face paints.
    strict: Option<Rect>,
    /// The room its ink may take.
    ink_clip: Option<Rect>,
    fg: [f32; 4],
    bg: [f32; 4],
    /// The boxes behind it, and the colour it stands on where they are not.
    boxes: &'g [&'g TextBlock],
    base: Color,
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
    /// The films its glyphs show.
    pub(in crate::renderer) films: FilmRuns<'r>,
}

/// Whether FRAME's text may draw subpixel masks through ATLAS: only over
/// an opaque frame, whose background the mask blends against.
pub(in crate::renderer) fn subpixel_allowed(atlas: &WgpuGlyphAtlas, frame: &romacs_display_protocol::FrameGlyphBuffer) -> bool {
    atlas.subpixel_enabled() && super::super::is_opaque(frame.background_alpha)
}

impl TextTessellator<'_, '_> {
    /// Whether the ink at INK, glyph INDEX's, is not drawn: outside the
    /// pass's cull bounds, or, when only ink is asked for, recorded clipped
    /// to CLIP instead.
    #[inline]
    fn skip_ink<const INK_ONLY: bool>(&self, out: &mut TextStreams, index: usize, ink: Rect, clip: Option<Rect>) -> bool {
        if self.params.glyph_cull_bounds.is_some_and(|bounds| !bounds.intersects(&ink)) {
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
        let glyphs = self.params.frame_glyphs.glyph_list();
        for (index, glyph) in glyphs.iter().enumerate() {
            if let FrameGlyph::Char { row_role, .. } | FrameGlyph::Shaped { row_role, .. } = glyph
                && row_role.is_chrome() == want_overlay
                && let Some(paint) = self.char_paint(index, glyph, &[])
            {
                let neighbors = [index.checked_sub(1).and_then(|i| glyphs.get(i)), glyphs.get(index + 1)];
                self.tessellate_char::<INK_ONLY>(out, &paint, neighbors);
            }
        }
    }

    /// Tessellate GLYPH, glyph INDEX, when a character, into its pass's
    /// streams of OUT, over BOXES: the text rows', then the chrome rows'.
    pub(in crate::renderer) fn tessellate_glyph(&mut self, out: &mut [TextStreams; 2], (index, glyph): (usize, &FrameGlyph), neighbors: [Option<&FrameGlyph>; 2], boxes: &[&TextBlock]) {
        if let FrameGlyph::Char { row_role, .. } | FrameGlyph::Shaped { row_role, .. } = glyph
            && let Some(paint) = self.char_paint(index, glyph, boxes)
        {
            let streams = &mut out[usize::from(row_role.is_chrome())];
            if !self.films.at(index).is_some_and(|(film, column)| self.film(streams, &paint, film, column)) {
                self.tessellate_char::<false>(streams, &paint, neighbors);
            }
            streams.own(index);
        }
    }

    /// Add COLUMN of FILM in the cell of PAINT's character, in its paint, to
    /// OUT; false where the atlas does not hold the film.
    fn film(&mut self, out: &mut TextStreams, paint: &CharPaint<'_>, film: &Arc<Film>, column: u32) -> bool {
        let (FrameGlyph::Char { x, y, width, height, .. }, scale) = (paint.glyph, self.renderer.scale_factor) else { return false };
        let Some(size) = column_size((*width, *height), scale) else { return false };
        let Some(entry) = self.atlas.film_cell(&self.renderer.device, film, size, column) else { return false };
        let cell = Rect::new(x + self.params.offset.0, y + self.params.offset.1, *width, *height);
        // A film keeps to the text area: nothing of it hangs over.
        let paint = FilmPaint {
            clips: [paint.strict, paint.ink_clip],
            paint: (paint.fg, paint.bg),
            boxed: (!paint.boxes.is_empty()).then_some(paint.base),
        };
        out.films.push(FilmMark::new((film, column), (entry, size), (cell, scale), paint));
        true
    }

    /// The face-derived paint of GLYPH, character INDEX, over BOXES: a
    /// cursor's is put on when its row is where it is drawn (`extend_moved`).
    fn char_paint<'g>(&mut self, index: usize, glyph: &'g FrameGlyph, boxes: &'g [&'g TextBlock]) -> Option<CharPaint<'g>> {
        let (FrameGlyph::Char { x, y, baseline, width, height, face_id, clip_rect, .. } | FrameGlyph::Shaped { x, y, baseline, width, height, face_id, clip_rect, .. }) = glyph else {
            return None;
        };
        let face_id = FacePaint::new(*face_id, Rect::new(*x, *y, *width, *height), *clip_rect).face_id();
        // Glyphs arrive in face runs: a one-entry cache resolves each run once.
        let rf = match self.glyph_face_cache {
            Some((id, data)) if id == face_id => data,
            _ => self.glyph_face_cache.insert((face_id, self.params.frame_glyphs.resolved_face(face_id))).1,
        };
        let (offset, sf) = (self.params.offset, self.renderer.scale_factor);
        let base = super::super::blocks::base_behind(boxes, glyph, rf.bg);
        let fg = super::super::blocks::ink(boxes, glyph, rf.fg, base);
        // Snap glyph origins, where they land in the target, to whole
        // physical pixels: the atlas key must be position-invariant or
        // scrolling re-rasterizes every glyph.
        let (x_int, y_int) = snap_glyph_origin((*x + offset.0) * sf, (*baseline + offset.1) * sf);
        Some(CharPaint {
            index,
            glyph,
            face_id,
            font_size: rf.font_size,
            origin: (px::signed(i64::from(x_int)), px::signed(i64::from(y_int))),
            strict: moved(*clip_rect, offset),
            ink_clip: moved(glyph.ink_clip(), offset),
            fg: coverage_foreground_color(fg, fg.a),
            bg: coverage_background_color(rf.bg),
            boxes: if base.is_some() { boxes } else { &[] },
            base: base.unwrap_or(rf.bg),
        })
    }

    /// Look PAINT's character up in the atlas, rasterizing it on a miss,
    /// and emit a quad for each atlas entry it draws.
    fn tessellate_char<const INK_ONLY: bool>(&mut self, out: &mut TextStreams, paint: &CharPaint<'_>, neighbors: [Option<&FrameGlyph>; 2]) {
        let frame = self.params.frame_glyphs;
        let (frame_id, presentation) = (frame.frame_placement.frame().get(), frame.presentation_id);
        // Only painting records atlas spans, and only on a miss.
        let misses_before = self.atlas.cache_misses_this_frame;
        let atlas_start = (!INK_ONLY).then(|| present_trace::stamp(Stage::AtlasUploadStart, frame_id, presentation)).flatten();
        if let Some(handle) = self.atlas_handle(paint) {
            self.emit_quad::<INK_ONLY>(out, paint, handle.entry);
        }
        if matches!(paint.glyph, FrameGlyph::Shaped { .. })
            || neighbors.iter().any(|g| matches!(g, Some(FrameGlyph::Shaped { .. })))
        {
            self.shaped_ink::<INK_ONLY>(out, paint, neighbors);
        }
        if self.atlas.cache_misses_this_frame != misses_before
            && let Some(start) = atlas_start
        {
            start.emit();
            present_trace::record(Stage::AtlasUploadEnd, frame_id, presentation);
        }
    }

    /// A mark or cursive join may cross a cell boundary. The receiving
    /// cell owns the paint and cursor, even when it is an ordinary space.
    fn shaped_ink<const INK_ONLY: bool>(&mut self, out: &mut TextStreams, paint: &CharPaint<'_>, neighbors: [Option<&FrameGlyph>; 2]) {
        let cell = paint.glyph;
        let (FrameGlyph::Char { x, width, baseline, .. } | FrameGlyph::Shaped { x, width, baseline, .. }) = cell else { return };
        if *width <= 0.0 { return; }
        let (mut prev, mut next) = (None, None);
        for other in neighbors.into_iter().flatten() {
            let (FrameGlyph::Char { x: nx, width: nw, baseline: ny, .. }
                | FrameGlyph::Shaped { x: nx, width: nw, baseline: ny, .. }) = other else { continue };
            if *nw <= 0.0 || (baseline - ny).abs() >= 0.001 || cell.window_id() != other.window_id()
                || cell.row_role() != other.row_role() || cell.ink_clip() != other.ink_clip()
            {
                continue;
            }
            if (nx + nw - x).abs() < 0.001 { prev = Some(other); }
            if (x + width - nx).abs() < 0.001 { next = Some(other); }
        }
        // At an exposed edge the row's ink clip, including any permitted
        // fringe, bounds the raster. Keep vertical room for accents.
        let clip = paint.ink_clip.unwrap_or(Rect::new(0.0, -1.0e7, 1.0e7, 2.0e7));
        let start = x + self.params.offset.0;
        let left = if prev.is_some() { start.max(clip.x) } else { clip.x };
        let right = if next.is_some() { (start + width).min(clip.right()) } else { clip.right() };
        if right <= left { return; }
        let part = CharPaint { ink_clip: Some(Rect::new(left, clip.y, right - left, clip.height)), ..*paint };
        self.positioned::<INK_ONLY>(out, &part, cell);
        for neighbor in [prev, next].into_iter().flatten() {
            if !same_cluster(cell, neighbor) {
                self.positioned::<INK_ONLY>(out, &part, neighbor);
            }
        }
    }

    /// Each letter owns its slice of a ligature. Snap only the final
    /// position so the two slices sample the same physical raster.
    fn positioned<const INK_ONLY: bool>(&mut self, out: &mut TextStreams, paint: &CharPaint<'_>, source: &FrameGlyph) {
        let FrameGlyph::Shaped { x, baseline, span, face_id, .. } = source else { return };
        if span.base.is_whitespace() && span.glyphs.len() == 1 { return; }
        let (dx, dy) = self.params.offset;
        let face = self.params.faces.get(face_id);
        let sf = self.renderer.scale_factor;
        let request = if self.enable_subpixel { SubpixelRequest::Enabled } else { SubpixelRequest::Disabled };
        for glyph in &*span.glyphs {
            if let Some(seen) = self.seen.as_deref_mut() {
                seen.positioned.insert((glyph.resolved_font_id, glyph.glyph_id, *face_id));
            }
            let handle = self.atlas.positioned(&self.renderer.device, &self.renderer.queue, glyph, face, request);
            let entry = match handle {
                Ok(handle) => handle.entry,
                Err(err) => {
                    tracing::warn!(?err, id = ?glyph.glyph_id, font = ?glyph.resolved_font_id, "positioned glyph atlas lookup failed");
                    continue;
                }
            };
            let (left, top) = snap_glyph_origin((*x + glyph.x + dx) * sf, (*baseline - glyph.y + dy) * sf);
            let origin = (px::signed(i64::from(left)), px::signed(i64::from(top)));
            let part = CharPaint { origin, ..*paint };
            self.emit_quad::<INK_ONLY>(out, &part, entry);
        }
    }

    /// The atlas handle of PAINT's character: a composed run's, or a
    /// single character's.
    fn atlas_handle(&mut self, paint: &CharPaint<'_>) -> Option<GlyphAtlasHandle> {
        let FrameGlyph::Char { char, composed, x, y, baseline, width, height, .. } = paint.glyph else {
            return None;
        };
        let (renderer, params) = (self.renderer, self.params);
        let face = params.faces.get(&paint.face_id);
        let subpixel = if self.enable_subpixel { SubpixelRequest::Enabled } else { SubpixelRequest::Disabled };
        let font_size_bits = paint.font_size.to_bits();
        if let Some(text) = composed {
            if let Some(seen) = self.seen.as_deref_mut() {
                seen.composed.insert(ComposedGlyphKey {
                    text: text.clone(),
                    face_id: paint.face_id,
                    font_size_bits,
                    font_identity: self.atlas.glyph_font_identity_for_char(face, *char),
                    glyph_stream_identity: self.atlas.glyph_stream_identity_for_composed(face, text),
                });
            }
            return self.atlas.get_or_create_composed_atlas(
                &renderer.device, &renderer.queue, text, paint.face_id, font_size_bits, face, subpixel,
            );
        }
        let edges = paint.glyph.box_vertical_edges().unwrap_or_default();
        let (dx, dy) = params.offset;
        let cell = (Rect::new(*x + dx, *y + dy, *width, *height), *baseline + dy, renderer.scale_factor);
        let key = GlyphKey::for_cell(*char, paint.face_id, font_size_bits, (face, edges), cell);
        if let Some(seen) = self.seen.as_deref_mut() {
            seen.single.insert(key.clone());
        }
        self.atlas.get_or_create_atlas(&renderer.device, &renderer.queue, &key, face, subpixel)
    }

    /// Emit the quad of ENTRY, one atlas entry of PAINT's character, to the
    /// stream that draws its kind, cut to the character's clips.
    fn emit_quad<const INK_ONLY: bool>(&mut self, out: &mut TextStreams, paint: &CharPaint<'_>, entry: AnyAtlasEntry) {
        let (metrics, uv, content) = (entry.metrics(), entry.uv(), entry.rect());
        let sf = self.renderer.scale_factor;
        let (left, top) = ((paint.origin.0 + metrics.bearing_x) / sf, (paint.origin.1 - metrics.bearing_y) / sf);
        let ink = Rect::new(left, top, px::of(content.width()) / sf, px::of(content.height()) / sf);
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
        if matches!(entry, AnyAtlasEntry::Color(_)) {
            out.color.push(entry, GlyphVertex::quad(quad.bounds, quad.uv, [1.0; 4]));
            return;
        }
        let inside = if matches!(entry, AnyAtlasEntry::Subpixel(_)) { &mut out.subpixel } else { &mut out.mask };
        if paint.boxes.is_empty() {
            push_coverage((entry, quad), (paint.strict, paint.ink_clip), inside, &mut out.overhang);
            return;
        }
        for (piece, color) in super::super::blocks::pieces(self.params, paint.boxes, paint.base, ink) {
            let Some(part) = clip_coverage(quad, Some(&piece)) else { continue };
            let part = CoverageGlyphInstance { bg_color: coverage_background_color(color), ..part };
            push_coverage((entry, part), (paint.strict, paint.ink_clip), inside, &mut out.overhang);
        }
    }
}

/// Adjacent letters of a shared ligature already carry the same raster.
fn same_cluster(cell: &FrameGlyph, other: &FrameGlyph) -> bool {
    let FrameGlyph::Shaped { x, span, .. } = cell else { return false };
    let FrameGlyph::Shaped { x: nx, span: next, .. } = other else { return false };
    let Some((first, second)) = span.glyphs.first().zip(next.glyphs.first()) else { return false };
    first.resolved_font_id == second.resolved_font_id && first.glyph_id == second.glyph_id
        && (x + first.x - (nx + second.x)).abs() < 0.001
}
