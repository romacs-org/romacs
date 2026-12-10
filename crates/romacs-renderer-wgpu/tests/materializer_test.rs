#![cfg(any(windows, target_os = "linux"))]

use romacs_display_protocol::font::FontOutlineAsset;
use romacs_renderer_wgpu::font_materializer::{
    BitmapStrikeKey, ExactFaceCache, FixedFontSpacing, FontFileAsset, FontMaterializationError,
    FontMaterializer, FontReplay, FontSourceError, GlyphSampling, LegacyBitmapFormat,
    RasterPixels,
};

fn bitmap_fixture() -> String {
    romacs_test_fonts::spleen_2_2_0()
        .bdf()
        .to_string_lossy()
        .into_owned()
}

fn fixture(extension: &str) -> String {
    let fixtures = romacs_test_fonts::spleen_2_2_0();
    let path = match extension {
        "pcf" => fixtures.pcf(),
        "pcf.gz" => fixtures.pcf_gz(),
        "otb" => fixtures.otb(),
        "woff" => fixtures.woff(),
        "woff2" => fixtures.woff2(),
        other => panic!("unknown downloaded font fixture extension: {other}"),
    };
    path.to_string_lossy().into_owned()
}

/// The replay layout records for PATH's strike INDEX at PPEM pixels.
fn bitmap_replay(path: String, index: u32, ppem: i64) -> FontReplay {
    FontReplay::FreeTypeBitmap {
        asset: FontFileAsset::new(path, 0).expect("fixture asset"),
        strike: BitmapStrikeKey { index, x_ppem_26_6: ppem << 6, y_ppem_26_6: ppem << 6 },
        sampling: GlyphSampling::Nearest,
        spacing: FixedFontSpacing::MonospaceOrCharacterCell,
    }
}

#[test]
fn rasterizes_bitmap_glyphs_to_a_normalized_eight_bit_mask() {
    let materializer = FontMaterializer::new().expect("FreeType materializer");
    let opened = materializer
        .reopen(&bitmap_replay(bitmap_fixture(), 0, 16))
        .expect("exact BDF strike");

    let glyph = opened.glyph_for_char('A').expect("fixture A glyph");
    let raster = opened.rasterize(glyph).expect("normalized raster");

    assert_eq!((raster.width_px, raster.height_px), (8, 16));
    assert_eq!(raster.left_px, 0);
    assert_eq!(raster.advance_px, 8.0);
    let RasterPixels::Mask8(mask) = raster.pixels else {
        panic!("monochrome BDF must become an alpha mask");
    };
    assert_eq!(mask.len(), 128);
    assert!(mask.contains(&0));
    assert!(mask.contains(&255));
}

#[test]
fn replays_the_recorded_strike_for_pcf_gzip_and_otb() {
    let materializer = FontMaterializer::new().expect("FreeType materializer");
    for extension in ["pcf", "pcf.gz", "otb"] {
        let reopened = materializer
            .reopen(&bitmap_replay(fixture(extension), 0, 16))
            .expect("renderer reopens exact strike");
        let glyph = reopened.glyph_for_char('A').expect("fixture A glyph");
        let raster = reopened.rasterize(glyph).expect("physical bitmap");
        assert_eq!((raster.width_px, raster.height_px), (8, 16), "{extension}");
        assert_eq!(raster.advance_px, 8.0, "{extension}");
    }
}

#[test]
fn bitmap_replay_rejects_a_strike_the_face_does_not_list() {
    let materializer = FontMaterializer::new().expect("FreeType materializer");
    for (index, ppem) in [(0, 99), (7, 16)] {
        assert_eq!(
            materializer
                .reopen(&bitmap_replay(fixture("otb"), index, ppem))
                .expect_err("replay names a strike, not a nearest-size hint"),
            FontMaterializationError::ReplayStrikeMismatch,
            "strike {index} at {ppem}px"
        );
    }
}

#[test]
fn bitmap_reopen_rejects_an_outline_replay() {
    let asset = file_asset(&fixture("otb"), 0);
    assert_eq!(
        FontMaterializer::new()
            .expect("FreeType materializer")
            .reopen(&FontReplay::Swash { asset })
            .expect_err("an outline replay is not a bitmap strike"),
        FontMaterializationError::ReplayMethodMismatch
    );
}

fn file_asset(path: &str, face_index: u32) -> FontOutlineAsset {
    FontOutlineAsset::File(FontFileAsset::new(path, face_index).expect("fixture path"))
}

#[test]
fn exact_face_boundary_distinguishes_bitmap_capability_from_io_failure() {
    let mut cache = ExactFaceCache::new();
    assert_eq!(
        cache.load(&file_asset(&bitmap_fixture(), 0)).map(|face| face.index()),
        Err(FontSourceError::Unsupported {
            format: LegacyBitmapFormat::Bdf,
        })
    );
    assert!(matches!(
        cache.load(&file_asset("/romacs/missing/font.ttf", 0)),
        Err(FontSourceError::Read { .. })
    ));
}

#[test]
fn exact_face_opens_a_deterministic_woff_fixture() {
    let path = fixture("woff");
    let mut cache = ExactFaceCache::new();
    let face = cache.load(&file_asset(&path, 0)).expect("decoded WOFF source");
    let parsed = ttf_parser::Face::parse(face.bytes(), face.index()).expect("standalone SFNT");
    assert!(parsed.names().into_iter().any(|name| {
        name.to_string().is_some_and(|name| name.contains("Spleen"))
    }));
}

#[test]
fn decoded_woff2_collection_preserves_a_nonzero_source_selector() {
    let path = romacs_test_fonts::woff2_collection().to_string_lossy().into_owned();
    let mut cache = ExactFaceCache::new();
    let first = cache.load(&file_asset(&path, 0)).expect("decode source face 0").bytes().to_vec();
    let selected = cache
        .load(&file_asset(&path, 1))
        .expect("decode source face 1 as standalone SFNT face 0");
    assert_eq!(selected.index(), 0);
    assert_ne!(selected.bytes(), first.as_slice(), "face 1 is not face 0");
}

#[test]
fn failed_exact_faces_retry_only_after_an_explicit_generation_boundary() {
    let source = romacs_test_fonts::spleen_2_2_0().woff();
    let unique = format!(
        "romacs-retry-exact-face-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .expect("test clock after Unix epoch")
            .as_nanos()
    );
    let initially_missing = source.with_file_name(unique);
    let asset = file_asset(&initially_missing.to_string_lossy(), 0);
    let mut cache = ExactFaceCache::new();

    assert!(matches!(cache.load(&asset), Err(FontSourceError::Read { .. })));
    std::fs::copy(&source, &initially_missing).expect("make the exact face available");
    assert!(
        cache.load(&asset).is_err(),
        "the same generation must keep its observed failure"
    );

    cache.retry_failed();
    assert!(
        cache.load(&asset).is_ok(),
        "the next generation must retry a transient source failure"
    );
    std::fs::remove_file(initially_missing).expect("remove the derived cached fixture");
}

#[test]
fn exact_face_detects_webfonts_by_magic_without_an_extension() {
    let source = romacs_test_fonts::spleen_2_2_0().woff();
    let extensionless = source.with_file_name("spleen-8x16-extensionless-webfont");
    std::fs::copy(&source, &extensionless).expect("derive extensionless cached fixture");

    let mut cache = ExactFaceCache::new();
    assert!(
        cache.load(&file_asset(&extensionless.to_string_lossy(), 0)).is_ok(),
        "WOFF magic is authoritative"
    );
}

#[test]
fn exact_face_magic_overrides_a_misleading_bitmap_suffix() {
    let source = romacs_test_fonts::spleen_2_2_0().woff();
    let mislabeled = source.with_file_name("spleen-8x16-webfont.pcf");
    std::fs::copy(&source, &mislabeled).expect("derive mislabeled cached fixture");

    let mut cache = ExactFaceCache::new();
    assert!(
        cache.load(&file_asset(&mislabeled.to_string_lossy(), 0)).is_ok(),
        "container magic must win over the path hint"
    );
}

#[test]
fn exact_face_detects_bitmap_only_sfnt_without_an_otb_suffix() {
    let source = romacs_test_fonts::spleen_2_2_0().otb();
    let extensionless = source.with_file_name("spleen-8x16-extensionless-bitmap-sfnt");
    std::fs::copy(&source, &extensionless).expect("derive extensionless cached fixture");

    let mut cache = ExactFaceCache::new();
    assert_eq!(
        cache.load(&file_asset(&extensionless.to_string_lossy(), 0)).map(|face| face.index()),
        Err(FontSourceError::Unsupported {
            format: LegacyBitmapFormat::OpenTypeMonochromeBitmap,
        })
    );
}

#[test]
fn exact_face_accepts_scalable_color_bitmap_sfnt() {
    let path = romacs_test_fonts::noto_color_emoji_2_051().to_string_lossy().into_owned();
    let mut cache = ExactFaceCache::new();

    let face = cache
        .load(&file_asset(&path, 0))
        .expect("Swash owns scalable CBDT/CBLC color bitmap faces");

    let parsed = ttf_parser::Face::parse(face.bytes(), face.index()).expect("parse face");
    assert!(parsed.names().into_iter().any(|name| {
        name.name_id == ttf_parser::name_id::POST_SCRIPT_NAME
            && name.to_string().as_deref() == Some("NotoColorEmoji")
    }));
}
