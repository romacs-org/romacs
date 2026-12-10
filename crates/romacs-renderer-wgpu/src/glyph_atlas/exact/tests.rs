//! Webfont files in the color stage: the face the atlas draws from is the
//! decoded one, so a color table inside a webfont paints as it does in SFNT.

use super::super::RasterContent;
use super::super::tests::{exact_glyph, first_exact_glyph, try_test_atlas};
use romacs_display_protocol::font::{
    FontFileAsset, FontOutlineAsset, FontReplay, FontSlantKind, ResolvedFont, ResolvedFontId,
    ResolvedFontIdentity, ResolvedFontTable,
};

/// SFNT in an uncompressed WOFF 1.0 container: the same tables, each stored
/// at its original length.
fn woff_from_sfnt(sfnt: &[u8]) -> Vec<u8> {
    let be32 = |at: usize| u32::from_be_bytes(sfnt[at..at + 4].try_into().expect("u32 field"));
    let word = |value: usize| u32::try_from(value).expect("fits the WOFF header");
    let align = |length: usize| (length + 3) & !3;
    let count = usize::from(u16::from_be_bytes([sfnt[4], sfnt[5]]));
    let mut out = vec![0u8; 44 + 20 * count];
    let mut sfnt_size = 12 + 16 * count;
    for index in 0..count {
        let record = 12 + 16 * index;
        let (tag, checksum, offset, length) = (be32(record), be32(record + 4), be32(record + 8) as usize, be32(record + 12));
        let at = align(out.len());
        out.resize(at, 0);
        let entry = 44 + 20 * index;
        for (field, value) in [tag, word(at), length, length, checksum].into_iter().enumerate() {
            out[entry + 4 * field..entry + 4 * field + 4].copy_from_slice(&value.to_be_bytes());
        }
        out.extend_from_slice(&sfnt[offset..offset + length as usize]);
        sfnt_size += align(length as usize);
    }
    out.resize(align(out.len()), 0);
    let total = word(out.len());
    out[0..4].copy_from_slice(b"wOFF");
    out[4..8].copy_from_slice(&sfnt[0..4]);
    out[8..12].copy_from_slice(&total.to_be_bytes());
    out[12..14].copy_from_slice(&u16::try_from(count).expect("table count").to_be_bytes());
    out[16..20].copy_from_slice(&word(sfnt_size).to_be_bytes());
    out[20..22].copy_from_slice(&1u16.to_be_bytes());
    out
}

#[test]
fn a_color_webfont_file_paints_from_its_decoded_tables() {
    let Some(mut atlas) = try_test_atlas() else {
        return;
    };
    let sfnt = std::fs::read(romacs_test_fonts::nabla_color_colrv1()).expect("Nabla fixture");
    let file = std::env::temp_dir().join(format!("romacs-nabla-{}.woff", std::process::id()));
    std::fs::write(&file, woff_from_sfnt(&sfnt)).expect("write the WOFF fixture");
    let path = file.to_string_lossy().into_owned();
    let identity = ResolvedFontIdentity::from_file(&path, 0, None);
    let asset = FontOutlineAsset::File(FontFileAsset::from_identity(&identity).expect("file asset"));
    let font = ResolvedFont {
        underline: Default::default(),
        id: ResolvedFontId(560),
        identity,
        replay: FontReplay::Swash { asset },
        family: "Nabla".to_owned(),
        full_name: None,
        postscript_name: None,
        weight: 400,
        slant: FontSlantKind::Normal,
        width: 5,
        pixel_size: 32.0,
        ascent_px: 24.0,
        descent_px: 8.0,
        space_advance_px: 16.0,
        glyph_advance: Default::default(),
    };
    let mut fonts = ResolvedFontTable::default();
    fonts.insert(font.id, font.clone());
    atlas.install_frame_fonts(&Default::default(), &fonts, &Default::default(), &Default::default());

    assert!(atlas.color_font_ids.contains(&font.id), "the WOFF face is classified as color");
    let glyph = first_exact_glyph(&mut atlas, &font, "A");
    let image = atlas.exact_glyph_image(&font, exact_glyph(glyph, 32.0), None).expect("A paints");
    std::fs::remove_file(&file).expect("remove the WOFF fixture");
    assert_eq!(image.content, RasterContent::Color, "the color stage painted it");
}
