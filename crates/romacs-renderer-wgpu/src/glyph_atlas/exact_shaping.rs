//! Adapter for the renderer's decoded outline fonts and cached tables.

use romacs_display_protocol::font::{ResolvedFont, ResolvedGlyph};
use romacs_font::shaping::shape_face;

use crate::font_materializer::ExactFace;

/// Shape TEXT at `FONT_SIZE` logical pixels in FACE, the exact face of FONT,
/// in DIRECTION, else the direction its script reads in.
///
/// `None` when the face cannot be shaped or lacks a glyph the text needs:
/// a cluster drawn half in `.notdef` is left to the fallback resolver, which can
/// still find a covering font.
pub(super) fn shape_in_exact_face(
    face: &ExactFace,
    font: &ResolvedFont,
    text: &str,
    font_size: f32,
    direction: Option<harfrust::Direction>,
) -> Option<Vec<ResolvedGlyph>> {
    Some(shape_face(face.shaper_font()?, font, text, font_size, direction, ("", ""))?.glyphs)
}

#[cfg(test)]
#[path = "exact_shaping/tests.rs"]
mod tests;
