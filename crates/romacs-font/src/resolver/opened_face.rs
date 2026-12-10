//! One exact face opened at one pixel size, as the resolver measures it.

use romacs_display_protocol::font::ResolvedGlyphId;

/// One opened exact face at one pixel size: glyph lookup and advance from
/// the same file face the metrics came from.
pub(super) enum OpenedFace {
    /// Scalable outlines: FreeType's hinted advance, as GNU's Cairo backend.
    FreeType(freetype::Face),
    /// Faces FreeType cannot size freely (colour bitmap strikes such as
    /// Noto Color Emoji's CBDT): design-unit advances scaled to the size.
    Sfnt {
        data: std::sync::Arc<Vec<u8>>,
        index: u32,
        pixel_size: f32,
    },
}

impl OpenedFace {
    pub(super) fn glyph(&self, ch: char) -> Option<(ResolvedGlyphId, f32)> {
        match self {
            Self::FreeType(face) => {
                let glyph = face
                    .get_char_index(ch as usize)
                    .filter(|&glyph| glyph != 0)?;
                // TARGET_LIGHT: Cairo under hintslight, as the metrics probe.
                face.load_glyph(glyph, freetype::face::LoadFlag::TARGET_LIGHT).ok()?;
                // GNU's Cairo/FreeType backend rounds the hinted 26.6 advance
                // to whole pixels (`ftcrfont_glyph_extents`, lround).
                let advance = (face.glyph().metrics().horiAdvance + 32) >> 6;
                Some((ResolvedGlyphId::new(glyph), advance as f32))
            }
            Self::Sfnt {
                data,
                index,
                pixel_size,
            } => {
                let face = ttf_parser::Face::parse(data, *index).ok()?;
                let glyph = face.glyph_index(ch).filter(|glyph| glyph.0 != 0)?;
                let units = f32::from(face.glyph_hor_advance(glyph)?);
                let advance = (units * pixel_size / f32::from(face.units_per_em())).round();
                Some((ResolvedGlyphId::from(glyph.0), advance))
            }
        }
    }

    /// CH's left and right bearings, in whole pixels.
    pub(super) fn bearings(&self, ch: char) -> Option<(f32, f32)> {
        let (_, advance) = self.glyph(ch)?;
        match self {
            Self::FreeType(face) => {
                let metrics = face.glyph().metrics();
                let left = metrics.horiBearingX as f32 / 64.0;
                Some((left.floor(), (left + metrics.width as f32 / 64.0).ceil()))
            }
            Self::Sfnt { data, index, pixel_size } => {
                let face = ttf_parser::Face::parse(data, *index).ok()?;
                let scale = pixel_size / f32::from(face.units_per_em());
                let bounds = face.glyph_index(ch).and_then(|glyph| face.glyph_bounding_box(glyph));
                Some(bounds.map_or((0.0, advance), |b| ((f32::from(b.x_min) * scale).floor(), (f32::from(b.x_max) * scale).ceil())))
            }
        }
    }

    /// CH's advance and how far its ink rises above and falls below the
    /// baseline, in whole pixels (ftcrfont_glyph_extents: the ascent
    /// floored up from the bearing, the descent ceiled).
    pub(super) fn ink(&self, ch: char) -> Option<(f32, f32, f32)> {
        let (_, advance) = self.glyph(ch)?;
        match self {
            Self::FreeType(face) => {
                let metrics = face.glyph().metrics();
                let (top, height) = (metrics.horiBearingY as f32 / 64.0, metrics.height as f32 / 64.0);
                Some((advance, top.ceil(), (height - top).ceil()))
            }
            Self::Sfnt { data, index, pixel_size } => {
                let face = ttf_parser::Face::parse(data, *index).ok()?;
                let scale = pixel_size / f32::from(face.units_per_em());
                let bounds = face.glyph_index(ch).and_then(|glyph| face.glyph_bounding_box(glyph));
                Some(bounds.map_or((advance, 0.0, 0.0), |b| (advance, (f32::from(b.y_max) * scale).ceil(), (-f32::from(b.y_min) * scale).ceil())))
            }
        }
    }
}

/// Vertical metrics and space advance from the sfnt tables, for faces
/// FreeType cannot size at an arbitrary pixel size.
pub(super) fn sfnt_metrics(data: &[u8], index: u32, pixel_size: f32) -> Option<crate::probe::FontPxMetrics> {
    let face = ttf_parser::Face::parse(data, index).ok()?;
    let scale = pixel_size / f32::from(face.units_per_em());
    let px = |units: f32| (units * scale).round() as i32;
    let ascent = px(f32::from(face.ascender())).max(0);
    let descent = px(-f32::from(face.descender())).max(0);
    let space = face
        .glyph_index(' ')
        .and_then(|glyph| face.glyph_hor_advance(glyph))
        .map_or(0, |units| px(f32::from(units)));
    Some(crate::probe::FontPxMetrics {
        pixel_size: pixel_size.round().max(1.0) as u32,
        height: (ascent + descent).max(1),
        ascent,
        descent,
        max_width: space,
        space_width: space,
        average_width: space,
        underline: face.underline_metrics().map_or_else(Default::default, |line| {
            romacs_display_protocol::font::FontUnderline::scaled(px(-f32::from(line.position)), px(f32::from(line.thickness)))
        }),
    })
}
