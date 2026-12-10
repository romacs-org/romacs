//! The emergency font path: semantic selection through cosmic-text.
//!
//! Normal GUI text never comes here. Layout resolves every font, and text
//! layout did not shape is shaped in its exact face (`exact.rs`). What is
//! left is text with no exact face to draw in: faceless renderer text before
//! a frame named a default face, a face layout published no font for, a
//! font that does not open, or a cluster the exact face lacks a glyph for.
//! Those are drawn by family name through cosmic-text's own database, and
//! counted (design §10 "emergency fallback").

mod font_match;
mod system;

use std::collections::HashMap;

use cosmic_text::{Attrs, AttrsOwned, Buffer, CacheKey, CacheKeyFlags, Family, FontSystem, Metrics, Style, SubpixelBin, Weight};
use romacs_display_protocol::face::{Face, FaceAttributes};
use romacs_display_protocol::font::{FontFileAsset, FontOutlineAsset, FontSlantKind, GlyphSampling, ResolvedFont};
use rustc_hash::FxHashMap;

use super::exact::ExactGlyph;
use super::outline::{OutlineRequest, render_outline};
use super::variations::variation_settings;
use super::{RasterGlyphImage, RasterizeResult, SubGlyph, WgpuGlyphAtlas, effective_font_size};
use crate::font_materializer::read_outline_source;

/// cosmic-text's font database and what the emergency path keeps beside it.
pub(super) struct EmergencyFonts {
    pub(super) font_system: FontSystem,
    /// Font files loaded into the database, and whether they loaded.
    primed: HashMap<String, bool>,
    /// The color source behind a database face, derived from the file it was
    /// loaded from; `None` for a face with no file.
    color_assets: FxHashMap<fontdb::ID, Option<FontOutlineAsset>>,
}

impl EmergencyFonts {
    /// An empty database: system-font discovery is expensive, so the atlas
    /// adopts the shared native discovery at its first frame instead.
    pub(super) fn empty() -> Self {
        Self::with(FontSystem::new_with_locale_and_db("en-US".to_owned(), fontdb::Database::new()))
    }

    /// The platform catalog; REPLACING rereads it after a catalog change.
    pub(super) fn from_catalog(replacing: bool) -> Self {
        Self::with(if replacing {
            system::reload_font_system()
        } else {
            system::new_font_system()
        })
    }

    fn with(font_system: FontSystem) -> Self {
        Self { font_system, primed: HashMap::new(), color_assets: FxHashMap::default() }
    }

    /// Load every face of the font file PATH into the database, once, so a
    /// family name can reach the file layout chose.
    fn prime_file(&mut self, path: &str) -> bool {
        if let Some(&loaded) = self.primed.get(path) {
            return loaded;
        }
        let loaded = match read_outline_source(path, 0) {
            Ok(source) => {
                let source = fontdb::Source::SharedFile(path.into(), source.bytes);
                !self.font_system.db_mut().load_font_source(source).is_empty()
            }
            Err(error) => {
                tracing::debug!(target: "font_boundary", %error, "emergency font file not loaded");
                false
            }
        };
        self.primed.insert(path.to_owned(), loaded);
        loaded
    }

    /// The layered color source of database face ID: the file it was loaded
    /// from, read once.
    pub(super) fn color_asset(&mut self, id: fontdb::ID) -> Option<FontOutlineAsset> {
        if let Some(asset) = self.color_assets.get(&id) {
            return asset.clone();
        }
        let asset = self.font_system.db().face(id).and_then(|face| match &face.source {
            fontdb::Source::File(path) | fontdb::Source::SharedFile(path, _) => {
                FontFileAsset::new(path.to_string_lossy().into_owned(), face.index).map(FontOutlineAsset::File)
            }
            // A binary face has no durable source.
            fontdb::Source::Binary(_) => None,
        });
        self.color_assets.insert(id, asset.clone());
        asset
    }

    /// Forget derived color sources, at a font-generation boundary.
    pub(super) fn forget_color_assets(&mut self) {
        self.color_assets.clear();
    }
}

fn slant_style(slant: FontSlantKind) -> Option<Style> {
    match slant {
        FontSlantKind::Normal => None,
        FontSlantKind::Italic => Some(Style::Italic),
        FontSlantKind::Oblique => Some(Style::Oblique),
    }
}

impl WgpuGlyphAtlas {
    /// Shape and rasterize TEXT through cosmic-text, compositing its glyphs
    /// into one raster.
    pub(super) fn rasterize_text(
        &mut self,
        text: &str,
        face: Option<&Face>,
        x_bin: SubpixelBin,
        y_bin: SubpixelBin,
        enable_subpixel: bool,
    ) -> Option<RasterizeResult> {
        let font_size = effective_font_size(face.map(|f| f.font_size), self.default_font_size);
        let attrs = self.emergency_attrs(text, face);
        // Lay the cluster out on a single unbounded line. A finite width here
        // makes cosmic-text apply line alignment, and the default alignment for
        // an RTL run is to the RIGHT edge of that width, which shoves a shaped
        // Arabic/Hebrew word to the right of its own texture. No width bound:
        // glyphs start at the origin regardless of direction.
        let font_system = &mut self.emergency.font_system;
        let mut buffer = Buffer::new(font_system, Metrics::new(font_size, font_size * 1.3));
        buffer.set_size(font_system, None, None);
        buffer.set_text(font_system, text, &attrs.as_attrs(), cosmic_text::Shaping::Advanced, None);
        buffer.shape_until_scroll(font_system, false);
        let placed: Vec<_> = buffer
            .layout_runs()
            .flat_map(|run| run.glyphs.iter())
            .map(|glyph| (glyph.w * self.scale_factor, glyph.physical((0.0, 0.0), self.scale_factor)))
            .collect();
        let mut sub_glyphs = Vec::with_capacity(placed.len());
        for (advance_width, physical) in placed {
            let mut cache_key = physical.cache_key;
            cache_key.x_bin = x_bin;
            cache_key.y_bin = y_bin;
            tracing::debug!(target: "font_boundary", text, glyph_id = cache_key.glyph_id, font_id = ?cache_key.font_id, "emergency glyph");
            let Some(image) = self.emergency_glyph_image(cache_key, face, font_size, enable_subpixel) else {
                continue;
            };
            if image.width == 0 || image.height == 0 {
                continue;
            }
            // Position the bitmap at the glyph's PEN position within the run
            // plus its bitmap left-bearing: using only the bearing stacks every
            // glyph of a multi-glyph composite at the origin.
            let (pixel_data, pixel_kind) =
                self.image_sub_glyph_payload(&image, image.width, image.height, enable_subpixel);
            #[expect(clippy::cast_precision_loss, reason = "pen positions are far below 2^24")]
            let bearing_x = physical.x as f32 + image.left as f32;
            #[expect(clippy::cast_precision_loss, reason = "bearings are far below 2^24")]
            let bearing_y = image.top as f32;
            sub_glyphs.push(SubGlyph {
                bearing_x,
                bearing_y,
                width: image.width,
                height: image.height,
                pixel_data,
                pixel_kind,
                advance_width,
            });
        }
        Self::composite_sub_glyphs(sub_glyphs, GlyphSampling::Linear)
    }

    /// Rasterize one glyph cosmic-text placed: the layered color source of
    /// its file first, then the Swash chain.
    fn emergency_glyph_image(
        &mut self,
        cache_key: CacheKey,
        face: Option<&Face>,
        font_size: f32,
        enable_subpixel: bool,
    ) -> Option<RasterGlyphImage> {
        let glyph = ExactGlyph { glyph_id: cache_key.glyph_id, font_size, x_bin: cache_key.x_bin, y_bin: cache_key.y_bin, enable_subpixel };
        let variations = variation_settings(&[], cache_key.font_weight.0);
        if let Some(asset) = self.emergency.color_asset(cache_key.font_id)
            && let Ok(exact) = self.exact_faces.load(&asset).cloned()
            && let Some(image) = self.color_glyph_image(&exact, glyph, face, &variations)
        {
            return Some(image);
        }
        let font_system = &mut self.emergency.font_system;
        let font = font_system.get_font(cache_key.font_id, cache_key.font_weight)?;
        let face_weight = font_system.db().face(cache_key.font_id).map_or(cache_key.font_weight.0, |info| info.weight.0);
        let request = OutlineRequest {
            glyph_id: cache_key.glyph_id,
            px_size: f32::from_bits(cache_key.font_size_bits),
            x_bin: cache_key.x_bin,
            y_bin: cache_key.y_bin,
            variations: &variations,
            requested_weight: face.map_or(cache_key.font_weight.0, |face| face.font_weight),
            face_weight,
            fake_italic: cache_key.flags.contains(CacheKeyFlags::FAKE_ITALIC),
            hint: !cache_key.flags.contains(CacheKeyFlags::DISABLE_HINTING),
            pixel_font: cache_key.flags.contains(CacheKeyFlags::PIXEL_FONT),
            format: self.outline_format(enable_subpixel),
        };
        render_outline(&mut self.scale_context, font.as_swash(), &request)
    }

    /// The attributes cosmic-text selects TEXT's font by: the family, weight
    /// and slant of the font layout resolved for it when there is one, else
    /// the face's own request.
    fn emergency_attrs(&mut self, text: &str, face: Option<&Face>) -> AttrsOwned {
        let Some(face) = face else {
            // Faceless text before any frame gave a default face: cosmic's
            // generic family is a selection over the whole catalog, which
            // opens every font in it the first time (design §10).
            self.unresolved_face_text_total += 1;
            return AttrsOwned::new(&Attrs::new().family(Family::Monospace));
        };
        let primary = self.face_resolved_font(face).cloned();
        // Load the face's exact file so its family name reaches the file
        // Fontconfig chose; TTC collections then stay stable.
        if let Some(asset) = primary.as_ref().and_then(|font| font.replay.file_asset()) {
            let path = asset.path().to_owned();
            self.emergency.prime_file(&path);
        }
        let (family, weight, style) = match self.exact_font_for_text(text, face).cloned() {
            Some(font) => {
                self.record_unopenable_exact_font(face, &font, text);
                (font.family, font.weight, slant_style(font.slant))
            }
            None => {
                tracing::trace!(target: "font_boundary", face_id = face.id.get(), text, "render-side exact font missing");
                let italic = face.attributes.contains(FaceAttributes::ITALIC);
                (face.font_family.clone(), face.font_weight, italic.then_some(Style::Italic))
            }
        };
        if primary.is_none() {
            self.record_emergency_font_fallback(face, "layout published no font identity");
        }
        self.semantic_attrs(&family, weight, style)
    }

    /// Count FONT as an emergency when its exact face does not open: text
    /// whose exact face opens comes here only for a glyph it lacks.
    fn record_unopenable_exact_font(&mut self, face: &Face, font: &ResolvedFont, text: &str) {
        if self.exact_face(font).is_some() {
            return;
        }
        let reason = if romacs_font::cluster::representative_char_for_cluster(text).is_some() {
            "exact char font is not openable"
        } else {
            "exact primary font is not openable"
        };
        self.record_emergency_font_fallback(face, reason);
    }

    /// Attributes selecting FAMILY at WEIGHT and STYLE, the weight clamped to
    /// the closest the family has, so a missing weight stays in the family
    /// instead of jumping to an unrelated fallback.
    fn semantic_attrs(&self, family: &str, weight: u16, style: Option<Style>) -> AttrsOwned {
        use font_match::{CosmicFamilySelection, resolve_weight_in_family, select_cosmic_family};
        let font_system = &self.emergency.font_system;
        let mut attrs = Attrs::new().family(match select_cosmic_family(font_system, family) {
            CosmicFamilySelection::Name(name) => Family::Name(name),
            CosmicFamilySelection::Monospace => Family::Monospace,
            CosmicFamilySelection::Serif => Family::Serif,
            CosmicFamilySelection::SansSerif => Family::SansSerif,
        });
        attrs = attrs.weight(Weight(resolve_weight_in_family(font_system, family, weight, style.is_some())));
        if let Some(style) = style {
            attrs = attrs.style(style);
        }
        AttrsOwned::new(&attrs)
    }

    fn record_emergency_font_fallback(&mut self, face: &Face, reason: &'static str) {
        self.unresolved_face_text_total += 1;
        if self.unresolved_face_warned.insert(face.id) {
            tracing::warn!(
                target: "font_boundary",
                face_id = face.id.get(),
                family = %face.font_family,
                weight = face.font_weight,
                lisp_name = face.lisp_name.as_deref().unwrap_or(""),
                reason,
                "resolved GUI font could not be replayed; using emergency font fallback"
            );
        }
    }
}

#[cfg(test)]
#[path = "emergency/tests.rs"]
mod tests;
