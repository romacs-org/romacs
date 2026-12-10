use super::*;
use crate::font_materializer::{ExactFaceCache, read_outline_source};
use romacs_display_protocol::font::{
    FontBackendKind, FontMemoryAsset, FontOutlineAsset, FontReplay, FontSlantKind, ResolvedFontId,
    ResolvedFontIdentity,
};
use std::sync::Arc;

fn memory_font(bytes: Arc<Vec<u8>>, key: &str) -> (ExactFace, ResolvedFont) {
    let identity = ResolvedFontIdentity::from_memory(FontBackendKind::Fontconfig, key.to_owned(), 0, None);
    let asset = FontOutlineAsset::Memory(FontMemoryAsset::new(key, bytes, 0).expect("fixture"));
    let face = ExactFaceCache::new().load(&asset).expect("open fixture").clone();
    let font = ResolvedFont {
        underline: Default::default(),
        id: ResolvedFontId(1),
        identity,
        replay: FontReplay::Swash { asset },
        family: "Fixture".to_owned(),
        full_name: None,
        postscript_name: None,
        weight: 400,
        slant: FontSlantKind::Normal,
        width: 5,
        pixel_size: 16.0,
        ascent_px: 12.0,
        descent_px: 4.0,
        space_advance_px: 8.0,
        glyph_advance: Default::default(),
    };
    (face, font)
}

fn spleen() -> (ExactFace, ResolvedFont) {
    let path = romacs_test_fonts::spleen_2_2_0().woff();
    let bytes = read_outline_source(&path.to_string_lossy(), 0).expect("decode").bytes;
    memory_font(bytes, "test:spleen")
}

#[test]
fn shaped_glyphs_advance_along_the_run_in_logical_pixels() {
    let (face, font) = spleen();
    let glyphs = shape_in_exact_face(&face, &font, "AB", 16.0).expect("shape");
    assert_eq!(glyphs.len(), 2);
    assert_eq!(glyphs[0].x, 0.0);
    assert_eq!(glyphs[1].x, glyphs[0].x_advance, "the pen moves by the advance");
    assert_eq!((glyphs[0].cluster_start, glyphs[0].cluster_end), (0, 1));
    assert_eq!((glyphs[1].cluster_start, glyphs[1].cluster_end), (1, 2));
    assert_eq!(
        glyphs[0].glyph_id.as_u16(),
        Some(face.swash().charmap().map('A')),
        "an isolated letter shapes to its cmap glyph"
    );
}

#[test]
fn a_cluster_the_face_cannot_cover_is_left_to_the_emergency_path() {
    let (face, font) = spleen();
    assert!(shape_in_exact_face(&face, &font, "\u{1F347}", 16.0).is_none());
}

#[test]
fn a_zwj_sequence_shapes_to_the_emoji_face_ligature() {
    let bytes = Arc::new(std::fs::read(romacs_test_fonts::noto_color_emoji_colrv1()).expect("fixture"));
    let (face, font) = memory_font(bytes, "test:emoji");
    // WOMAN, ZWJ, PERSONAL COMPUTER: one technologist glyph.
    let glyphs = shape_in_exact_face(&face, &font, "\u{1F469}\u{200D}\u{1F4BB}", 16.0).expect("shape");
    assert_eq!(glyphs.len(), 1, "the sequence ligates");
    assert_eq!((glyphs[0].cluster_start, glyphs[0].cluster_end), (0, 11));
}
