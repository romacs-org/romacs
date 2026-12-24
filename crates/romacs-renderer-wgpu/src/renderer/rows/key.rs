//! What a kept row is known by: a placed row by its id and its placement,
//! any other by its glyphs as they lie from its origin; each face by what
//! it paints rather than by its id. Face ids are places in one frame's
//! table, free to move between frames; what a face paints is not.
//!
//! A placed row's id names its glyphs and, with its faces' paint, the
//! fonts layout resolved them to: what makes layout resolve them otherwise
//! empties its line cache, and the rows frozen again take new ids.
//!
//! Everything a row's tessellation reads of a glyph, a placement and the
//! tables they name is hashed here, read through exhaustive patterns: a
//! field added to one fails the build until it is hashed or said not to
//! paint. What the frame's own setting adds (scale, raster policy, atlas,
//! font catalog) empties the cache instead (`RowCache::under`).

use std::fmt::Write as _;
use std::hash::{DefaultHasher, Hash, Hasher};

use romacs_display_protocol::display_rows::{PlacedRow, RowFilm};
use romacs_display_protocol::face::{Face, UnderlinePosition};
use romacs_display_protocol::font::{ResolvedCharGlyph, ResolvedGlyph};
use romacs_display_protocol::frame_glyphs::{FrameGlyph, FrameGlyphBuffer, TreeConnector};
use romacs_display_protocol::types::{Color, FaceId, Rect};
use rustc_hash::FxHashMap;

use super::segments::{Glyphs, Segment};

/// What each face of one frame paints, hashed once per frame.
pub(super) struct Paints<'f> {
    frame: &'f FrameGlyphBuffer,
    memo: FxHashMap<FaceId, u64>,
}

impl<'f> Paints<'f> {
    pub(super) fn new(frame: &'f FrameGlyphBuffer) -> Self {
        Self { frame, memo: FxHashMap::default() }
    }

    /// What face ID paints in the frame.
    fn of(&mut self, id: FaceId) -> u64 {
        let frame = self.frame;
        *self.memo.entry(id).or_insert_with(|| face_paint(frame, id))
    }
}

/// A hasher's input as text, for the few values that show only their
/// `Debug` form.
struct Text<'h>(&'h mut DefaultHasher);

impl std::fmt::Write for Text<'_> {
    fn write_str(&mut self, s: &str) -> std::fmt::Result {
        self.0.write(s.as_bytes());
        Ok(())
    }
}

/// What face ID paints in FRAME: the face, its id aside; or, for an id the
/// frame lacks, what `FrameGlyphBuffer::resolved_face` falls back to.
fn face_paint(frame: &FrameGlyphBuffer, id: FaceId) -> u64 {
    let mut h = DefaultHasher::new();
    if let Some(face) = frame.faces.get(&id) {
        hash_face(&mut h, face);
    } else {
        hash_color(&mut h, frame.background);
        frame.font_pixel_size.to_bits().hash(&mut h);
    }
    h.finish()
}

fn hash_color(h: &mut DefaultHasher, Color { r, g, b, a }: Color) {
    [r, g, b, a].map(f32::to_bits).hash(h);
}

fn hash_some_color(h: &mut DefaultHasher, color: Option<Color>) {
    color.is_some().hash(h);
    if let Some(color) = color {
        hash_color(h, color);
    }
}

/// Hash all FACE paints: its colours, font, decorations and box.
fn hash_face(h: &mut DefaultHasher, face: &Face) {
    let Face {
        id: _,
        foreground,
        background,
        underline_color,
        overline_color,
        strike_through_color,
        box_color,
        font_family,
        font_size,
        font_weight,
        attributes,
        underline_style,
        box_type,
        box_line_width,
        box_vertical_line_width,
        font_ascent,
        font_descent,
        underline_thickness,
        // A name, not a paint.
        lisp_name: _,
        default_resolved_font_id,
        underline_placement,
    } = face;
    hash_color(h, *foreground);
    hash_color(h, *background);
    for color in [underline_color, overline_color, strike_through_color, box_color] {
        hash_some_color(h, *color);
    }
    font_family.hash(h);
    (font_size.to_bits(), font_weight, attributes.bits()).hash(h);
    (*underline_style as u8, *box_type as u8).hash(h);
    let _ = write!(Text(h), "{box_line_width:?}{box_vertical_line_width:?}");
    (font_ascent, font_descent, underline_thickness, default_resolved_font_id).hash(h);
    match underline_placement {
        UnderlinePosition::FontMetric { offset_from_baseline } => (0_u8, offset_from_baseline).hash(h),
        UnderlinePosition::DescentLine { pixels_above } => (1_u8, *pixels_above).hash(h),
    }
}

/// The key of SEGMENT's row of PAINTS' frame drawn from ORIGIN. Not its
/// rows: a row is drawn under clips open top and bottom, and cut only
/// where it crosses them (`clipped_key`).
pub(super) fn row_key(paints: &mut Paints<'_>, segment: &Segment<'_>, origin: f32) -> u64 {
    let key = match &segment.glyphs {
        Glyphs::Placed(placed) if placed.row.id.lasts() => placed_key(paints, placed, origin),
        _ => segment.with_glyphs(|glyphs| glyphs_key(paints, (glyphs, segment.films()), origin)),
    };
    // A cell of the frame's own background paints none.
    let mut h = DefaultHasher::new();
    key.hash(&mut h);
    hash_color(&mut h, paints.frame.background);
    super::super::blocks::key(h.finish(), paints.frame, segment, origin)
}

/// The key of a placed row: its id, where it is from ORIGIN, its clips'
/// columns, and what each face of its palette paints in PAINTS' frame.
fn placed_key(paints: &mut Paints<'_>, placed: &PlacedRow, origin: f32) -> u64 {
    // The window and grid cell place slots, which are not painted.
    let PlacedRow { origin: (x, y), window: _, role, clip, ink_clip, cell: _, palette, row } = placed;
    let mut h = DefaultHasher::new();
    (0_u8, row.id, role, x.to_bits(), (y - origin).to_bits()).hash(&mut h);
    hash_columns(&mut h, *clip);
    hash_columns(&mut h, *ink_clip);
    for &face in palette.iter() {
        paints.of(face).hash(&mut h);
    }
    h.finish()
}

/// The key of a row of GLYPHS showing FILMS: every glyph's content, its y
/// from ORIGIN, its faces' paint, its clips' columns.
fn glyphs_key(paints: &mut Paints<'_>, (glyphs, films): (&[&FrameGlyph], &[RowFilm]), origin: f32) -> u64 {
    let mut h = DefaultHasher::new();
    1_u8.hash(&mut h);
    for RowFilm { glyphs, film, column } in films {
        (glyphs, film.id(), column).hash(&mut h);
    }
    for glyph in glyphs {
        hash_glyph(&mut h, paints, glyph, origin);
    }
    h.finish()
}

/// The key of the row KEY names, SEGMENT's, cut to its clips' rows from ORIGIN.
pub(super) fn clipped_key(key: u64, segment: &Segment<'_>, origin: f32) -> u64 {
    let rows = |clip: Option<Rect>| clip.map(|clip| [clip.y - origin, clip.height].map(f32::to_bits));
    let mut h = DefaultHasher::new();
    key.hash(&mut h);
    match &segment.glyphs {
        Glyphs::Placed(placed) if placed.row.id.lasts() => (rows(placed.clip), rows(placed.ink_clip)).hash(&mut h),
        _ => segment.with_glyphs(|glyphs| {
            for glyph in glyphs {
                let ink = match glyph {
                    FrameGlyph::Char { ink_clip, .. } | FrameGlyph::Shaped { ink_clip, .. } => *ink_clip,
                    _ => None,
                };
                (rows(glyph.clip_rect()), rows(ink)).hash(&mut h);
            }
        }),
    }
    h.finish()
}

/// Hash CLIP's columns: a row's own, drawn under clips open top and bottom.
fn hash_columns(h: &mut DefaultHasher, clip: Option<Rect>) {
    clip.map(|clip| [clip.x, clip.width].map(f32::to_bits)).hash(h);
}

/// Hash the connector TREE draws.
fn hash_tree(h: &mut DefaultHasher, tree: Option<&TreeConnector>) {
    tree.is_some().hash(h);
    let Some(tree) = tree else { return };
    let TreeConnector { step_px, lane, parent, cont, child, rails, active_rails, active_branch, node, rail_color, active_color, node_color } = tree;
    (step_px, lane, parent, cont, child, rails, active_rails, active_branch, node).hash(h);
    for color in [rail_color, active_color, node_color] {
        hash_color(h, *color);
    }
}

/// Hash what GLYPH paints into its row, its y from ORIGIN, its face by
/// what it paints in PAINTS' frame.
fn hash_glyph(h: &mut DefaultHasher, paints: &mut Paints<'_>, glyph: &FrameGlyph, origin: f32) {
    let y = |v: f32| (v - origin).to_bits();
    match glyph {
        FrameGlyph::Char { .. } | FrameGlyph::Shaped { .. } => hash_text(h, paints, glyph, origin),
        FrameGlyph::Stretch {
            window_id: _, slot_id: _,
            tree, rule, ink,
            row_role, clip_rect, x, y: top, width, height, bg, face_id, box_vertical_edges,
        } => {
            (1_u8, row_role, box_vertical_edges, x.to_bits(), y(*top), width.to_bits(), height.to_bits(), rule, ink).hash(h);
            hash_tree(h, tree.as_deref());
            hash_color(h, *bg);
            hash_columns(h, *clip_rect);
            paints.of(*face_id).hash(h);
        }
        FrameGlyph::Image {
            window_id: _, slot_id: _,
            // Told by the cell its box is.
            slot_rect: _,
            image_id, source_rect, x, y: top, width, height,
            row_role, clip_rect, box_rect, face_id, box_vertical_edges,
        } => {
            (2_u8, row_role, box_vertical_edges, box_rect.x.to_bits(), y(box_rect.y)).hash(h);
            [box_rect.width, box_rect.height].map(f32::to_bits).hash(h);
            (image_id, source_rect, x.to_bits(), y(*top), width.to_bits(), height.to_bits()).hash(h);
            hash_columns(h, *clip_rect);
            paints.of(*face_id).hash(h);
        }
        FrameGlyph::Surface {
            window_id: _, slot_id: _,
            surface_id, presentation,
            row_role, clip_rect, x, y: top, width, height, face_id, box_vertical_edges,
        } => {
            (3_u8, surface_id, presentation, row_role, box_vertical_edges, x.to_bits(), y(*top), width.to_bits(), height.to_bits()).hash(h);
            hash_columns(h, *clip_rect);
            paints.of(*face_id).hash(h);
        }
        // Drawn apart from the rows (`segments::direct`).
        FrameGlyph::FringeBitmap { .. } | FrameGlyph::Background { .. } | FrameGlyph::Border { .. } => {}
    }
}

/// The cursor patch reads the frame's window, slot and byte directly.
/// Every other field contributes to the text's paint or placement.
fn hash_text(h: &mut DefaultHasher, paints: &mut Paints<'_>, glyph: &FrameGlyph, origin: f32) {
    match glyph {
        FrameGlyph::Char {
            window_id: _, slot_id: _, byte: _, row_role, clip_rect, ink_clip, char: _, composed: _,
            x, y, baseline, width, height, ascent, face_id, box_vertical_edges,
        } | FrameGlyph::Shaped {
            window_id: _, slot_id: _, byte: _, row_role, clip_rect, ink_clip, span: _,
            x, y, baseline, width, height, ascent, face_id, box_vertical_edges,
        } => {
            (row_role, box_vertical_edges, x.to_bits(), (y - origin).to_bits(), (baseline - origin).to_bits()).hash(h);
            [width, height, ascent].map(|v| v.to_bits()).hash(h);
            hash_columns(h, *clip_rect);
            hash_columns(h, *ink_clip);
            paints.of(*face_id).hash(h);
        }
        _ => return,
    }
    match glyph {
        FrameGlyph::Char { char, composed, face_id, .. } => {
            (0_u8, char, composed).hash(h);
            hash_resolution(h, paints.frame, *face_id, *char, composed.as_deref());
        }
        FrameGlyph::Shaped { span, .. } => {
            (4_u8, span.base).hash(h);
            hash_stream(h, &span.glyphs);
        }
        _ => {}
    }
}

fn hash_stream(h: &mut DefaultHasher, glyphs: &[ResolvedGlyph]) {
    glyphs.len().hash(h);
    for ResolvedGlyph { resolved_font_id, glyph_id, x, y, x_advance, cluster_start, cluster_end } in glyphs {
        (resolved_font_id, glyph_id, cluster_start, cluster_end, [x, y, x_advance].map(|v| v.to_bits())).hash(h);
    }
}

/// Hash the font and glyph FRAME's layout resolved CHAR, or the shaped
/// COMPOSED cluster, to under FACE.
fn hash_resolution(h: &mut DefaultHasher, frame: &FrameGlyphBuffer, face: FaceId, char: char, composed: Option<&str>) {
    if let Some(text) = composed {
        let glyphs = frame.shaped_clusters.get(&face).and_then(|clusters| clusters.get(text));
        hash_stream(h, glyphs.map_or(&[], Vec::as_slice));
    } else {
        let resolved = frame.char_fonts.get(&face).and_then(|chars| chars.get(&char));
        resolved.map(|ResolvedCharGlyph { resolved_font_id, glyph_id, advance_px }| (resolved_font_id, glyph_id, advance_px.to_bits())).hash(h);
    }
}
