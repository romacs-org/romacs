//! Exact faces, as the renderer materializes them.
//!
//! Layout names every font by its durable identity. Outline faces are read
//! as bytes ([`ExactFaceCache`], from [`sources`]) and their layered color
//! sources painted by [`color_glyph`]; a fixed bitmap face is reopened at the
//! exact strike layout recorded ([`FontMaterializer::reopen`]). File
//! containers, FreeType handles and pixel-format normalization stay inside.

pub mod color_glyph;
mod exact_face;
pub mod raster_sources;
mod sources;

pub use color_glyph::{
    ColorGlyphError, ColorGlyphRaster, ColorGlyphRasterizer, ColorGlyphRequest, Tag,
};
pub use exact_face::{ExactFace, ExactFaceCache};
pub use raster_sources::{
    ColorGlyphSource, SfntFaceRasterSources, classify_sfnt_face, classify_table_directory,
};
pub use sources::{
    FontSourceError, LegacyBitmapFormat, OutlineSource, outline_source, read_outline_source,
    standalone_sfnt_from_tables,
};

use romacs_display_protocol::font::ResolvedGlyphId;

pub use romacs_display_protocol::font::{
    BitmapStrikeKey, FixedFontSpacing, FontFileAsset, FontReplay, GlyphSampling,
};

use freetype::Library;
use freetype::face::LoadFlag;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RasterPixels {
    Mask8(Vec<u8>),
    Bgra8(Vec<u8>),
}

/// One glyph of a reopened strike, in device pixels.
#[derive(Clone, Debug, PartialEq)]
pub struct RasterizedGlyph {
    pub width_px: u32,
    pub height_px: u32,
    pub left_px: i32,
    pub top_px: i32,
    pub advance_px: f32,
    pub pixels: RasterPixels,
}

#[derive(Clone, Debug, thiserror::Error, PartialEq, Eq)]
pub enum FontMaterializationError {
    #[error("FreeType initialization failed: {0}")]
    BackendInitialization(String),
    #[error("failed opening exact font face {path}: {reason}")]
    OpenFace { path: String, reason: String },
    #[error("exact font face is not a fixed-size bitmap face")]
    NotBitmapFace,
    #[error("opened bitmap face has no active size metrics")]
    MissingSizeMetrics,
    #[error("FreeType rejected recorded bitmap strike {index}: {reason}")]
    SelectStrike { index: u32, reason: String },
    #[error("recorded bitmap strike no longer matches the exact font identity")]
    ReplayStrikeMismatch,
    #[error("FreeType failed loading glyph {glyph_id}: {reason}")]
    LoadGlyph { glyph_id: u32, reason: String },
    #[error("FreeType returned unsupported bitmap pixel mode {0}")]
    UnsupportedPixelMode(String),
    #[error("FreeType returned a malformed bitmap row: expected {expected} bytes, got {actual}")]
    MalformedBitmapBuffer { expected: usize, actual: usize },
    #[error("font replay method does not belong to this materializer")]
    ReplayMethodMismatch,
}

/// A fixed bitmap face, sized to its recorded strike.
#[derive(Clone)]
pub struct OpenedFont {
    face: freetype::Face,
}

impl std::fmt::Debug for OpenedFont {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.debug_struct("OpenedFont").finish_non_exhaustive()
    }
}

impl OpenedFont {
    pub fn glyph_for_char(&self, ch: char) -> Option<ResolvedGlyphId> {
        self.face
            .get_char_index(ch as usize)
            .map(ResolvedGlyphId::new)
    }

    pub fn rasterize(
        &self,
        glyph: ResolvedGlyphId,
    ) -> Result<RasterizedGlyph, FontMaterializationError> {
        self.face
            .load_glyph(glyph.get(), LoadFlag::RENDER | LoadFlag::COLOR)
            .map_err(|error| FontMaterializationError::LoadGlyph {
                glyph_id: glyph.get(),
                reason: error.to_string(),
            })?;
        let slot = self.face.glyph();
        let bitmap = slot.bitmap();
        let pixels = normalize_bitmap_pixels(&bitmap)?;
        Ok(RasterizedGlyph {
            width_px: bitmap.width() as u32,
            height_px: bitmap.rows() as u32,
            left_px: slot.bitmap_left(),
            top_px: slot.bitmap_top(),
            advance_px: (slot.metrics().horiAdvance >> 6) as f32,
            pixels,
        })
    }
}

pub struct FontMaterializer {
    library: Library,
}

impl std::fmt::Debug for FontMaterializer {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.debug_struct("FontMaterializer").finish()
    }
}

impl FontMaterializer {
    pub fn new() -> Result<Self, FontMaterializationError> {
        let library = Library::init().map_err(|error| {
            FontMaterializationError::BackendInitialization(error.to_string())
        })?;
        Ok(Self { library })
    }

    /// Reopen the fixed strike REPLAY recorded, without selecting a size:
    /// the strike must still be the one the exact face lists at its index.
    pub fn reopen(&self, replay: &FontReplay) -> Result<OpenedFont, FontMaterializationError> {
        let FontReplay::FreeTypeBitmap { asset, strike, .. } = replay else {
            return Err(FontMaterializationError::ReplayMethodMismatch);
        };
        let face = self.open_bitmap_face(asset)?;
        let recorded = strike_at(&face, strike.index)
            .ok_or(FontMaterializationError::ReplayStrikeMismatch)?;
        if ft_pos_i64(recorded.x_ppem) != strike.x_ppem_26_6
            || ft_pos_i64(recorded.y_ppem) != strike.y_ppem_26_6
        {
            return Err(FontMaterializationError::ReplayStrikeMismatch);
        }
        face.select_size(strike.index as i32).map_err(|error| {
            FontMaterializationError::SelectStrike {
                index: strike.index,
                reason: error.to_string(),
            }
        })?;
        let size = face
            .size_metrics()
            .ok_or(FontMaterializationError::MissingSizeMetrics)?;
        if i64::from(size.x_ppem) << 6 != strike.x_ppem_26_6
            || i64::from(size.y_ppem) << 6 != strike.y_ppem_26_6
        {
            return Err(FontMaterializationError::ReplayStrikeMismatch);
        }
        Ok(OpenedFont { face })
    }

    fn open_bitmap_face(
        &self,
        asset: &FontFileAsset,
    ) -> Result<freetype::Face, FontMaterializationError> {
        let path = asset.path();
        let face = self
            .library
            .new_face(path, asset.face_index() as isize)
            .map_err(|error| FontMaterializationError::OpenFace {
                path: path.to_owned(),
                reason: error.to_string(),
            })?;
        if face.is_scalable() || !face.has_fixed_sizes() {
            return Err(FontMaterializationError::NotBitmapFace);
        }
        Ok(face)
    }
}

fn normalize_mono_bitmap(
    bitmap: &freetype::Bitmap,
    width: u32,
    height: u32,
) -> Result<Vec<u8>, FontMaterializationError> {
    let mut mask = vec![0; width as usize * height as usize];
    let required_row_len = width.div_ceil(8) as usize;
    for y in 0..height as usize {
        let row = bitmap_row(bitmap, y, required_row_len)?;
        let output = &mut mask[y * width as usize..(y + 1) * width as usize];
        for (x, alpha) in output.iter_mut().enumerate() {
            let bit = 0x80 >> (x & 7);
            *alpha = if row[x >> 3] & bit != 0 { 255 } else { 0 };
        }
    }
    Ok(mask)
}

fn normalize_gray_bitmap(
    bitmap: &freetype::Bitmap,
    width: u32,
    height: u32,
) -> Result<Vec<u8>, FontMaterializationError> {
    let mut mask = vec![0; width as usize * height as usize];
    let max_gray = bitmap.raw().num_grays.saturating_sub(1).max(1) as u32;
    for y in 0..height as usize {
        let row = bitmap_row(bitmap, y, width as usize)?;
        let output = &mut mask[y * width as usize..(y + 1) * width as usize];
        for (alpha, value) in output.iter_mut().zip(row.iter().copied()) {
            *alpha = (u32::from(value) * 255 / max_gray) as u8;
        }
    }
    Ok(mask)
}

fn normalize_packed_gray_bitmap(
    bitmap: &freetype::Bitmap,
    width: u32,
    height: u32,
    bits_per_pixel: u8,
) -> Result<Vec<u8>, FontMaterializationError> {
    let mut mask = vec![0; width as usize * height as usize];
    let pixels_per_byte = 8 / usize::from(bits_per_pixel);
    let required_row_len = (width as usize).div_ceil(pixels_per_byte);
    let value_mask = (1u8 << bits_per_pixel) - 1;
    for y in 0..height as usize {
        let row = bitmap_row(bitmap, y, required_row_len)?;
        let output = &mut mask[y * width as usize..(y + 1) * width as usize];
        for (x, alpha) in output.iter_mut().enumerate() {
            let shift = 8 - usize::from(bits_per_pixel) * (x % pixels_per_byte + 1);
            let value = (row[x / pixels_per_byte] >> shift) & value_mask;
            *alpha = (u16::from(value) * 255 / u16::from(value_mask)) as u8;
        }
    }
    Ok(mask)
}

fn normalize_bgra_bitmap(
    bitmap: &freetype::Bitmap,
    width: u32,
    height: u32,
) -> Result<Vec<u8>, FontMaterializationError> {
    let row_len = width as usize * 4;
    let mut pixels = vec![0; row_len * height as usize];
    for y in 0..height as usize {
        pixels[y * row_len..(y + 1) * row_len].copy_from_slice(bitmap_row(bitmap, y, row_len)?);
    }
    Ok(pixels)
}

fn normalize_bitmap_pixels(
    bitmap: &freetype::Bitmap,
) -> Result<RasterPixels, FontMaterializationError> {
    let mode = bitmap
        .pixel_mode()
        .map_err(|error| FontMaterializationError::UnsupportedPixelMode(error.to_string()))?;
    let width = bitmap.width() as u32;
    let height = bitmap.rows() as u32;
    match mode {
        freetype::bitmap::PixelMode::Mono => {
            Ok(RasterPixels::Mask8(normalize_mono_bitmap(bitmap, width, height)?))
        }
        freetype::bitmap::PixelMode::Gray => {
            Ok(RasterPixels::Mask8(normalize_gray_bitmap(bitmap, width, height)?))
        }
        freetype::bitmap::PixelMode::Gray2 => Ok(RasterPixels::Mask8(
            normalize_packed_gray_bitmap(bitmap, width, height, 2)?,
        )),
        freetype::bitmap::PixelMode::Gray4 => Ok(RasterPixels::Mask8(
            normalize_packed_gray_bitmap(bitmap, width, height, 4)?,
        )),
        freetype::bitmap::PixelMode::Bgra => {
            Ok(RasterPixels::Bgra8(normalize_bgra_bitmap(bitmap, width, height)?))
        }
        other => Err(FontMaterializationError::UnsupportedPixelMode(format!(
            "{other:?}"
        ))),
    }
}

#[expect(unsafe_code, reason = "FreeType bitmap row slice: see the SAFETY comment")]
fn bitmap_row(
    bitmap: &freetype::Bitmap,
    y: usize,
    required_len: usize,
) -> Result<&[u8], FontMaterializationError> {
    let pitch = bitmap.pitch();
    let row_bytes = pitch.unsigned_abs() as usize;
    let rows = usize::try_from(bitmap.rows()).unwrap_or(0);
    let buffer = bitmap.raw().buffer;
    if buffer.is_null() || row_bytes < required_len || y >= rows {
        return Err(FontMaterializationError::MalformedBitmapBuffer {
            expected: required_len,
            actual: row_bytes,
        });
    }
    // FreeType's buffer holds `rows` rows of |pitch| bytes; a negative pitch
    // stores them bottom row first (ftbitmap.c's flow handling).
    let row_start = if pitch >= 0 { y } else { rows - 1 - y } * row_bytes;
    // UNSAFE(freetype-rs 0.38 exposes raw bitmap buffers without negative-pitch row slicing)
    // SAFETY: `y < rows` and `required_len <= row_bytes`, so the slice lies
    // inside the `rows * row_bytes` block FreeType owns for this bitmap, which
    // stays valid and unwritten while `bitmap` borrows its face's slot.
    Ok(unsafe { std::slice::from_raw_parts(buffer.add(row_start), required_len) })
}

/// The face's fixed strikes: FreeType's `available_sizes` array.
#[expect(unsafe_code, reason = "FreeType available_sizes slice: see the SAFETY comment")]
fn strikes(face: &freetype::Face) -> &[freetype::ffi::FT_Bitmap_Size] {
    let raw = face.raw();
    let Ok(count) = usize::try_from(raw.num_fixed_sizes) else {
        return &[];
    };
    if count == 0 || raw.available_sizes.is_null() {
        return &[];
    }
    // UNSAFE(freetype-rs 0.38 exposes fixed strikes only via the raw FT_FaceRec::available_sizes pointer)
    // SAFETY: FreeType sets `available_sizes` to an array of
    // `num_fixed_sizes` entries that lives, unchanged, as long as the face.
    unsafe { std::slice::from_raw_parts(raw.available_sizes, count) }
}

fn ft_pos_i64(value: freetype::ffi::FT_Pos) -> i64 {
    std::cfg_select! {
        target_pointer_width = "32" => i64::from(value),
        _ => value,
    }
}

fn strike_at(face: &freetype::Face, index: u32) -> Option<freetype::ffi::FT_Bitmap_Size> {
    strikes(face).get(index as usize).copied()
}
