//! The fractional pen offset a glyph raster is drawn at.

/// A glyph's sub-pixel offset bin. Glyph origins snap to whole physical
/// pixels (`snap_glyph_origin`), so every raster is drawn at offset zero and
/// one bin is all there is; the type keeps the offset explicit in every
/// glyph key and raster request.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum SubpixelBin {
    /// No fractional offset.
    #[default]
    Zero,
}

impl SubpixelBin {
    /// The bin's offset, in fractions of a pixel.
    #[must_use]
    pub fn as_float(self) -> f32 {
        match self {
            Self::Zero => 0.0,
        }
    }
}
