//! Exact source ranges and pixel positions for small hand-built runs.
use super::*;
use romacs_display_protocol::font::ResolvedGlyphId;

fn glyph(start: u32, end: u32, x: f32, advance: f32) -> ResolvedGlyph {
    ResolvedGlyph {
        resolved_font_id: ResolvedFontId(1),
        glyph_id: ResolvedGlyphId::new(12),
        x,
        y: 1.5,
        x_advance: advance,
        cluster_start: start,
        cluster_end: end,
    }
}

fn placed(text: &str, rtl: bool, glyphs: &[ResolvedGlyph]) -> ShapedLine {
    let mut line = ShapedLine::default();
    let units: Vec<_> =
        text.grapheme_indices(true).filter_map(|(byte, cluster)| Unit::new(byte, cluster, (14.0, 20.0))).collect();
    line.place(&units, glyphs, rtl);
    line
}

#[test]
fn lam_alef_has_two_carets_and_one_physical_glyph_origin() {
    let line = placed("لاب", true, &[glyph(4, 6, 0.0, 7.25), glyph(0, 4, 7.75, 11.0)]);
    let lam = line.cell(0).unwrap();
    let alef = line.cell(2).unwrap();
    assert_eq!((lam.end, alef.end, lam.cluster_end), (2, 4, 4));
    assert_eq!((lam.span.base, alef.span.base), ('ل', 'ا'));
    assert!(lam.width > 0.0 && alef.width > 0.0);
    assert!((lam.width + alef.width - 11.0).abs() < 0.001);
    let origin = alef.span.glyphs[0].x;
    assert!((origin - 0.75).abs() < 0.001);
    assert!((lam.span.glyphs[0].x + alef.width - origin).abs() < 0.001);
    assert_eq!(line.cell(4).unwrap().end, 6);
}

#[test]
fn niqqud_keeps_mark_offsets_and_no_interior_stop() {
    let line = placed("בּא", true, &[glyph(4, 6, 0.0, 8.0), glyph(2, 4, 10.0, 0.0), glyph(0, 2, 8.0, 9.0)]);
    let bet = line.cell(0).unwrap();
    assert_eq!(bet.end, 4);
    assert!(line.cell(2).is_none());
    assert_eq!(bet.span.glyphs.len(), 2);
    assert!((bet.span.glyphs[0].x - 2.0).abs() < 0.001);
    assert!((bet.span.glyphs[0].y - 1.5).abs() < 0.001);
    assert!((bet.width - 9.0).abs() < 0.001);
}

#[test]
fn ltr_subdivision_rounds_the_pen_once() {
    let line = placed("ffi!", false, &[glyph(0, 3, 0.0, 13.4), glyph(3, 4, 13.4, 3.4)]);
    let mut pen = 0.0;
    for byte in 0..3 {
        let letter = line.cell(byte).unwrap();
        assert!((pen + letter.span.glyphs[0].x).abs() < 0.001);
        pen += letter.width;
    }
    assert!((pen + line.cell(3).unwrap().width - 17.0).abs() < 0.001);
}

fn backend(text: &str, fonts: &mut Fonts<'_>, colored: bool) -> ShapedLine {
    with_objects(text, fonts, colored, &[])
}

fn with_objects(text: &str, fonts: &mut Fonts<'_>, colored: bool, objects: &[std::ops::Range<usize>]) -> ShapedLine {
    let mut faces = Faces::default();
    let mut view = crate::line::LineView::default();
    let mut face = crate::test_fonts::face("sans-serif", 18.0);
    view.faces.push(faces.realize(&face, None, fonts).unwrap());
    if colored {
        face.foreground = [0, 40, 100];
        view.faces.push(faces.realize(&face, None, fonts).unwrap());
        view.runs.push(crate::line::Run { start: 2, end: 4, slot: 1 });
    }
    let levels = Levels::with_objects(text, None, false, objects).unwrap().unwrap();
    ShapedLine::new(&view.own(text).unwrap(), &levels, &mut faces, fonts).unwrap()
}

#[test]
fn foreground_changes_keep_joining_and_editable_letters() {
    let mut resolver = romacs_font::FontResolver::new().unwrap();
    let mut fonts = Fonts::Resolver(&mut resolver);
    let joined = backend("ببب", &mut fonts, false);
    let colored = backend("ببب", &mut fonts, true);
    for byte in [0, 2, 4] {
        let cell = joined.cell(byte).unwrap();
        assert_eq!(cell.span, colored.cell(byte).unwrap().span);
        assert!(cell.width > 0.0);
        assert_eq!(cell.end, byte + 2);
    }
    let ids = |at| joined.cell(at).unwrap().span.glyphs.iter().map(|g| g.glyph_id).collect::<Vec<_>>();
    assert_ne!(ids(0), ids(2));
    assert_ne!(ids(2), ids(4));
}

#[test]
fn native_marks_and_join_controls_stay_with_their_base() {
    let mut resolver = romacs_font::FontResolver::new().unwrap();
    let mut fonts = Fonts::Resolver(&mut resolver);
    for text in ["ب\u{200c}ب", "ب\u{200d}ب", "בּא", "لَا"] {
        let shaped = backend(text, &mut fonts, false);
        let mut starts = text.grapheme_indices(true);
        starts.next();
        let second = starts.next().unwrap().0;
        assert_eq!(shaped.cell(0).unwrap().end, second, "{text}");
        assert!(shaped.cell(2).is_none());
        assert!(shaped.cell(second).unwrap().width > 0.0);
    }
}

#[test]
fn cells_need_no_font_and_keep_controls_out_of_the_advance() {
    let mut fonts = Fonts::Cells { line: 12.0, col: 7.0, columns: &romacs_layout_input::OneColumn };
    let line = backend("בּ\u{2069}\t👩‍💻", &mut fonts, false);
    let bet = line.cell(0).unwrap();
    assert_eq!(bet.end, 4);
    assert!((bet.width - 7.0).abs() < 0.001);
    assert!(bet.span.glyphs.is_empty());
    assert!(line.cell(4).unwrap().width.abs() < 0.001);
    assert!(line.cell(7).is_none());
    assert_eq!(line.cell(8).unwrap().end, 8 + "👩‍💻".len());
}

#[test]
fn lam_alef_wraps_together_even_with_two_separate_advances() {
    let mut resolver = romacs_font::FontResolver::new().unwrap();
    let mut fonts = Fonts::Resolver(&mut resolver);
    for text in ["لا", "لَا", "لأ", "لإ", "لآ"] {
        let line = backend(text, &mut fonts, false);
        let lam = line.cell(0).unwrap();
        let alef = line.cell(lam.end).unwrap();
        assert_eq!(lam.cluster_end, alef.end, "{text}");
        assert_eq!(lam.span.glyphs.len(), alef.span.glyphs.len());
        for (right, left) in lam.span.glyphs.iter().zip(alef.span.glyphs.iter()) {
            assert_eq!(right.glyph_id, left.glyph_id);
            assert!((right.x + alef.width - left.x).abs() < 0.001, "{text}");
        }
        assert!(lam.width > 0.0 && alef.width > 0.0, "{text}");
    }
    let separated = backend("ل\u{200c}ا", &mut fonts, false);
    let lam = separated.cell(0).unwrap();
    assert_eq!(lam.cluster_end, lam.end);
}

#[test]
fn long_joined_runs_keep_their_medial_forms_and_lam_alef() {
    let mut resolver = romacs_font::FontResolver::new().unwrap();
    let mut fonts = Fonts::Resolver(&mut resolver);
    let text = format!("{}لا", "ب".repeat(4095));
    let line = backend(&text, &mut fonts, false);
    let ids = |byte| line.cell(byte).unwrap().span.glyphs.iter().map(|g| g.glyph_id).collect::<Vec<_>>();
    let middle = ids(2);
    for byte in (4..8190).step_by(2) {
        assert_eq!(ids(byte), middle, "at {byte}");
    }
    assert_eq!(line.cell(8190).unwrap().cluster_end, text.len());
}

#[test]
fn replacements_have_independent_graphemes_and_joining_context() {
    let mut resolver = romacs_font::FontResolver::new().unwrap();
    let mut fonts = Fonts::Resolver(&mut resolver);
    let line = with_objects("لا", &mut fonts, false, std::slice::from_ref(&(2..4)));
    for (byte, text) in [(0, "ل"), (2, "ا")] {
        let single = backend(text, &mut fonts, false);
        let cell = line.cell(byte).unwrap();
        assert_eq!((cell.end, cell.cluster_end), (byte + 2, byte + 2));
        assert_eq!(cell.span, single.cell(0).unwrap().span);
    }
    let mut cells = Fonts::Cells { line: 12.0, col: 7.0, columns: &romacs_layout_input::OneColumn };
    let marked = with_objects("בּא", &mut cells, false, std::slice::from_ref(&(2..4)));
    for byte in [0, 2, 4] {
        assert_eq!(marked.cell(byte).unwrap().end, byte + 2);
    }
}

#[test]
fn oversized_grapheme_analysis_and_placement_can_stop_and_retry() {
    use romacs_layout_input::cancel::{STOPPED, with_probe};
    let text = format!("ب{}", "َ".repeat(worker::LARGE / 2));
    let piece = Piece::new(&text, 0..text.len());
    assert_eq!(with_probe(|| true, || piece.clusters().err()).as_deref(), Some(STOPPED));
    assert_eq!(piece.clusters().unwrap().count(), 1);
    let inspect = || Cluster::inspect(&text, 'ب');
    assert_eq!(with_probe(|| true, || inspect().err()).as_deref(), Some(STOPPED));
    assert_eq!(inspect().unwrap().keys, ['ب', 'َ']);
    let mut line = ShapedLine::default();
    let units = [Unit::new(0, &text, (14.0, 20.0)).unwrap()];
    let count = 2 * BATCH + 1;
    let run = || ShapedRun {
        glyphs: vec![glyph(0, u32::try_from(text.len()).unwrap(), 0.0, 0.0); count],
        unsafe_breaks: Vec::new(),
    };
    assert_eq!(with_probe(|| true, || line.position(&units, run(), true, false)).unwrap_err(), STOPPED);
    assert!(line.cell(0).is_none());
    assert_eq!(line.position(&units, run(), true, false).unwrap(), 1);
    assert_eq!(line.cell(0).unwrap().span.glyphs.len(), count);
}

#[test]
fn coverage_stops_inside_one_grapheme_and_retries() {
    use romacs_layout_input::cancel::{STOPPED, with_probe};
    let mut resolver = romacs_font::FontResolver::new().unwrap();
    let mut fonts = Fonts::Resolver(&mut resolver);
    let mut faces = Faces::default();
    let face = faces.realize(&crate::test_fonts::face("sans-serif", 18.0), None, &mut fonts).unwrap();
    let text = format!("ب{}", "\u{64e}\u{64f}".repeat(512));
    let cluster = Cluster::inspect(&text, 'ب').unwrap();
    let mut lookup = || cluster_font(&cluster, &face, &mut faces, &mut fonts);
    let first = std::cell::Cell::new(true);
    assert_eq!(with_probe(move || !first.replace(false), &mut lookup).unwrap_err(), STOPPED);
    assert!(lookup().unwrap().is_some());
}

#[test]
fn standalone_braille_keeps_its_cells_but_combining_marks_stay_joined() {
    let mut fonts = Fonts::Cells { line: 12.0, col: 7.0, columns: &romacs_layout_input::OneColumn };
    let line = backend("⠀⠤⣿⠤\u{301}", &mut fonts, false);
    for byte in [0, 3, 6] {
        assert!(line.cell(byte).is_none());
    }
    assert_eq!(line.cell(9).unwrap().end, 14);
}
