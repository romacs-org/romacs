use super::*;
use crate::{FontRequest, FontResolver};
use romacs_display_protocol::font::{FontMemoryAsset, FontVariationCoord, FontVariationSet};

fn font_for(ch: char) -> ResolvedFont {
    FontResolver::new()
        .expect("font catalog")
        .resolve_char(&FontRequest::new("sans-serif", 18.0), ch)
        .expect("installed script font")
        .font
}

#[test]
fn adjacent_runs_keep_the_joining_forms_of_a_whole_arabic_word() {
    let font = font_for('ب');
    let mut shaper = Shaper::default();
    let run = shaper
        .shape_with_context(&font, "ببب", 18.0, true, "", "")
        .expect("joined");
    assert_eq!(run.unsafe_breaks, [2, 4]);
    let clusters: Vec<_> = run
        .glyphs
        .chunk_by(|a, b| a.cluster_start == b.cluster_start)
        .collect();
    assert_eq!(clusters.len(), 3);
    let ids = |glyphs: &[ResolvedGlyph]| glyphs.iter().map(|g| g.glyph_id).collect::<Vec<_>>();
    assert_ne!(ids(clusters[0]), ids(clusters[1]));
    for (cluster, (before, after)) in clusters.iter().zip([("بب", ""), ("ب", "ب"), ("", "بب")])
    {
        let single = shaper
            .shape_with_context(&font, "ب", 18.0, true, before, after)
            .expect("one letter");
        assert_eq!(ids(&single.glyphs), ids(cluster));
        for glyph in single.glyphs {
            assert_eq!(glyph.resolved_font_id, font.id);
            assert_eq!((glyph.cluster_start, glyph.cluster_end), (0, 2));
        }
    }
}

#[test]
fn lam_alef_cannot_break_without_reshaping() {
    let font = font_for('ل');
    let run = Shaper::default()
        .shape_with_context(&font, "لا", 18.0, true, "", "")
        .expect("lam alef");
    let merged = run
        .glyphs
        .iter()
        .all(|g| (g.cluster_start, g.cluster_end) == (0, 4));
    assert!(!run.glyphs.is_empty());
    assert!(merged || run.unsafe_breaks.contains(&2), "{run:?}");
}

#[test]
fn join_controls_change_the_same_letter_at_a_run_boundary() {
    let font = font_for('ب');
    let mut shaper = Shaper::default();
    let mut after = |prefix| {
        shaper
            .shape_with_context(&font, "ب", 18.0, true, prefix, "")
            .expect("letter")
            .glyphs
    };
    assert_eq!(after("ب\u{200c}"), after(""));
    assert_eq!(after("\u{200d}"), after("ب"));
    assert_ne!(after("ب"), after(""));
}

#[test]
fn niqqud_and_its_base_share_a_logical_range_in_visual_order() {
    let font = font_for('א');
    let glyphs = Shaper::default()
        .shape(&font, "אב\u{05b8}", 18.0, true)
        .expect("Hebrew");
    let ranges: Vec<_> = glyphs
        .iter()
        .map(|g| (g.cluster_start, g.cluster_end))
        .collect();
    assert_eq!(ranges, [(2, 6), (2, 6), (0, 2)]);
    assert!(glyphs[..2].iter().any(|g| g.x_advance == 0.0));
}

#[test]
fn rtl_bracket_uses_its_mirror_in_the_same_font() {
    let font = font_for('(');
    let mut shaper = Shaper::default();
    let mut first = |text, rtl| shaper.shape(&font, text, 18.0, rtl).expect("bracket")[0].glyph_id;
    assert_eq!(first("(", true), first(")", false));
    assert_ne!(first("(", true), first("(", false));
}

#[test]
fn replay_assets_cache_tables_independently_of_instance_and_frame_id() {
    let mut font = font_for('A');
    let bytes =
        Arc::new(std::fs::read(romacs_test_fonts::noto_sans_mono_variable()).expect("fixture"));
    let asset = FontMemoryAsset::new("variable", bytes, 0).expect("memory");
    let mut shaper = Shaper::default();
    assert!(shaper.shape(&font, "M", 16.0, false).is_some());
    font.replay = FontReplay::Swash {
        asset: FontOutlineAsset::Memory(asset),
    };
    let wide = shaper.shape(&font, "M", 16.0, false).expect("normal width");
    font.id = ResolvedFontId(70);
    let width = FontVariationCoord::try_new(u32::from_be_bytes(*b"wdth"), 62.5).expect("width");
    font.identity.variation_coords = FontVariationSet::new(vec![width]);
    let narrow = shaper.shape(&font, "M", 16.0, false).expect("narrow width");
    assert_eq!(narrow[0].resolved_font_id, font.id);
    assert!(narrow[0].x_advance < wide[0].x_advance);
    assert_eq!(shaper.tables.len(), 2);
    assert_eq!(shaper.files.len(), 1);
}

#[test]
fn catalog_change_forgets_both_source_and_tables() {
    let mut resolver = FontResolver::new().expect("catalog");
    let font = resolver
        .resolve_char(&FontRequest::new("sans-serif", 18.0), 'A')
        .expect("Latin")
        .font;
    assert!(resolver.shaper().shape(&font, "A", 18.0, false).is_some());
    assert_eq!(resolver.shaper().files.len(), 1);
    assert_eq!(resolver.shaper().tables.len(), 1);
    resolver.forget_catalog();
    assert!(resolver.shaper().tables.is_empty());
    assert!(resolver.shaper().files.is_empty());
}
