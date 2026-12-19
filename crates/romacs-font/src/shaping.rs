//! Shape one logical, single-script run in its exact resolved font.
//! Buffer layout supplies the direction and joining context. Standalone
//! renderer text can use an already decoded face with the same conversion.

use std::sync::Arc;

use harfrust::{Direction, FontRef, ShaperData};
use romacs_display_protocol::font::{
    FontOutlineAsset, FontReplay, ResolvedFont, ResolvedFontId, ResolvedGlyph, ResolvedGlyphId,
};
use romacs_display_protocol::px;
use rustc_hash::FxHashMap;

use crate::variations::variation_settings;

/// Left-to-right glyph stream and the logical breaks that need reshaping.
#[derive(Debug)]
pub struct ShapedRun {
    /// Positions from the visual left in logical pixels, y positive up.
    /// Cluster ranges are UTF-8 bytes within the supplied text.
    pub glyphs: Vec<ResolvedGlyph>,
    /// Cluster starts in logical byte order marked unsafe to break by
    /// `HarfRust`. Interiors of clusters are implicitly unsafe.
    pub unsafe_breaks: Vec<u32>,
}

/// One catalog generation's immutable SFNT sources and shaping tables.
/// Collection faces share bytes. Sizes and axis settings share tables but
/// are applied anew on each call. Font ids alone are frame-local.
#[derive(Default)]
pub struct Shaper {
    files: FxHashMap<String, Option<Arc<Vec<u8>>>>,
    tables: FxHashMap<FontOutlineAsset, ShaperData>,
}

impl std::fmt::Debug for Shaper {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("Shaper")
            .field("files", &self.files.len())
            .field("faces", &self.tables.len())
            .finish()
    }
}

impl Shaper {
    pub(crate) fn file_paths(&self) -> impl Iterator<Item = &String> {
        self.files.keys()
    }

    pub(crate) fn file_bytes(&mut self, file: &str) -> Option<Arc<Vec<u8>>> {
        if let Some(bytes) = self.files.get(file) {
            return bytes.clone();
        }
        let bytes = std::fs::read(file).ok().map(Arc::new);
        self.files.insert(file.to_owned(), bytes.clone());
        bytes
    }

    /// Shape a complete run, or return `None` if its font cannot cover it.
    pub fn shape(
        &mut self,
        font: &ResolvedFont,
        text: &str,
        size: f32,
        rtl: bool,
    ) -> Option<Vec<ResolvedGlyph>> {
        Some(
            self.shape_with_context(font, text, size, rtl, "", "")?
                .glyphs,
        )
    }

    /// Shape TEXT between the adjacent logical slices BEFORE and AFTER.
    /// Only TEXT produces glyphs. Context keeps joining forms across face
    /// boundaries. Returns `None` on unreadable fonts or missing glyphs.
    pub fn shape_with_context(
        &mut self,
        font: &ResolvedFont,
        text: &str,
        size: f32,
        rtl: bool,
        before: &str,
        after: &str,
    ) -> Option<ShapedRun> {
        let FontReplay::Swash { asset } = &font.replay;
        let bytes = match asset {
            FontOutlineAsset::File(file) => self.file_bytes(file.path())?,
            FontOutlineAsset::Memory(memory) => memory.shared_bytes(),
        };
        let face = FontRef::from_index(&bytes, asset.face_index()).ok()?;
        let data = self
            .tables
            .entry(asset.clone())
            .or_insert_with(|| ShaperData::new(&face));
        let direction = if rtl {
            Direction::RightToLeft
        } else {
            Direction::LeftToRight
        };
        shape_face(
            (face, data),
            font,
            text,
            size,
            Some(direction),
            (before, after),
        )
    }
}

/// Shape with an already opened face and the tables read from that face.
/// Standalone text may omit DIRECTION to infer it from the script. Missing
/// glyphs reject the run as a whole so fallback can choose a covering face.
#[must_use]
pub fn shape_face(
    (face, data): (FontRef<'_>, &ShaperData),
    font: &ResolvedFont,
    text: &str,
    size: f32,
    direction: Option<Direction>,
    (before, after): (&str, &str),
) -> Option<ShapedRun> {
    let end = u32::try_from(text.len()).ok()?;
    let settings = variation_settings(&font.identity.variation_coords, font.weight);
    let instance = harfrust::ShaperInstance::from_variations(
        &face,
        settings
            .into_iter()
            .map(|(tag, value)| harfrust::Variation {
                tag: harfrust::Tag::from_u32(tag.0),
                value,
            }),
    );
    let shaper = data.shaper(&face).instance(Some(&instance)).build();
    let units = shaper.units_per_em();
    if units <= 0 || !size.is_finite() || size <= 0.0 {
        return None;
    }
    let mut buffer = harfrust::UnicodeBuffer::new();
    buffer.push_str(text);
    buffer.set_pre_context(before);
    buffer.set_post_context(after);
    if let Some(direction) = direction {
        buffer.set_direction(direction);
    }
    buffer.guess_segment_properties();
    let rtl = matches!(
        buffer.direction(),
        Direction::RightToLeft | Direction::BottomToTop
    );
    let run = shaper.shape(buffer, &[]);
    positioned(&run, font.id, size / px::signed(i64::from(units)), end, rtl)
}

fn positioned(
    run: &harfrust::GlyphBuffer,
    resolved_font_id: ResolvedFontId,
    scale: f32,
    end: u32,
    rtl: bool,
) -> Option<ShapedRun> {
    let mut glyphs = Vec::with_capacity(run.len());
    let mut unsafe_breaks = Vec::new();
    let mut pen = 0.0;
    for (info, pos) in run.glyph_infos().iter().zip(run.glyph_positions()) {
        if info.glyph_id == 0 {
            return None;
        }
        if info.unsafe_to_break() && unsafe_breaks.last() != Some(&info.cluster) {
            unsafe_breaks.push(info.cluster);
        }
        let x_advance = px::signed(i64::from(pos.x_advance)) * scale;
        glyphs.push(ResolvedGlyph {
            resolved_font_id,
            glyph_id: ResolvedGlyphId::new(info.glyph_id),
            x: pen + px::signed(i64::from(pos.x_offset)) * scale,
            y: px::signed(i64::from(pos.y_offset)) * scale,
            x_advance,
            cluster_start: info.cluster,
            cluster_end: end,
        });
        pen += x_advance;
    }
    if rtl {
        unsafe_breaks.reverse();
    }
    close_clusters(&mut glyphs, end, rtl);
    Some(ShapedRun {
        glyphs,
        unsafe_breaks,
    })
}

/// The default monotone grapheme clustering lets us visit clusters from
/// last to first in logical order without sorting or reversing glyphs.
fn close_clusters(glyphs: &mut [ResolvedGlyph], mut end: u32, rtl: bool) {
    let clusters = glyphs.chunk_by_mut(|a, b| a.cluster_start == b.cluster_start);
    let close = |cluster: &mut [ResolvedGlyph]| {
        for glyph in &mut *cluster {
            glyph.cluster_end = end;
        }
        end = cluster[0].cluster_start;
    };
    if rtl {
        clusters.for_each(close);
    } else {
        clusters.rev().for_each(close);
    }
}

#[cfg(test)]
mod tests;
