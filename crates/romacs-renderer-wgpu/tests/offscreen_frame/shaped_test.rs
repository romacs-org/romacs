//! Exercise exact glyph ids independently of shaping. Split a known wide
//! raster over two editable cells as layout does for a shared ligature.

use super::*;
use super::row_cache_test::{rows_equal_whole, whole};
use romacs_display_protocol::font::{
    FontFileAsset, FontOutlineAsset, FontReplay, FontSlantKind, FontUnderline, ResolvedFont, ResolvedFontAdvance,
    ResolvedFontId, ResolvedFontIdentity, ResolvedGlyph, ShapedSpan,
};
use romacs_display_protocol::{CharCell, FrameGlyphBuilder, Rect};
use romacs_renderer_wgpu::RowCache;

fn fixture(ch: char) -> (ResolvedFont, ResolvedGlyph) {
    let path = romacs_test_fonts::jetbrains_mono_nerd_font_regular_3_4_0();
    let data = std::fs::read(path).expect("fixture font");
    let face = ttf_parser::Face::parse(&data, 0).expect("font face");
    let identity = ResolvedFontIdentity::from_file(&path.to_string_lossy(), 0, None);
    let asset = FontFileAsset::from_identity(&identity).expect("file font");
    let font = ResolvedFont {
        id: ResolvedFontId(17), identity, family: "JetBrains Mono".into(), full_name: None,
        postscript_name: None, replay: FontReplay::Swash { asset: FontOutlineAsset::File(asset) },
        weight: 400, slant: FontSlantKind::Normal, width: 5, pixel_size: 32.0,
        ascent_px: 30.0, descent_px: 10.0, space_advance_px: 19.0,
        glyph_advance: ResolvedFontAdvance::default(), underline: FontUnderline::default(),
    };
    let glyph = ResolvedGlyph {
        resolved_font_id: font.id, glyph_id: face.glyph_index(ch).expect("fixture glyph").0.into(),
        x: 0.0, y: 1.0, x_advance: 19.0, cluster_start: 0, cluster_end: 4,
    };
    (font, glyph)
}

fn split(ch: char, top: f32) -> FrameGlyphBuffer {
    two_cells(ch, top, None)
}

fn two_cells(ch: char, top: f32, ordinary_blank: Option<usize>) -> FrameGlyphBuffer {
    let (font, glyph) = fixture(ch);
    let mut frame = blank_frame();
    frame.fonts.insert(font.id, font);
    frame.background = Color::BLACK;
    (frame.char_width, frame.char_height) = (10.0, 40.0);
    let mut builder = FrameGlyphBuilder::new(&mut frame);
    builder.set_draw_context(DisplayWindowId::new(1), GlyphRowRole::Text, None);
    for (index, (pos, color)) in [(0.0, Color::RED), (10.0, Color::BLUE)].into_iter().enumerate() {
        let id = FaceId::new(u32::from(pos > 0.0));
        builder.set_face_with_font(id, color, Some(Color::BLACK), "monospace", 400, false, 32.0, 0, None, 0, None, 0, None);
        let at = (10.0 + pos, top, builder.slot_row(top));
        let metrics = (10.0, 40.0, 30.0);
        if ordinary_blank == Some(index) {
            builder.add_char(' ', at, metrics, id, BoxVerticalEdges::Unboxed);
        } else {
            let glyphs = [ResolvedGlyph { x: -pos, ..glyph.clone() }].into();
            let span = ShapedSpan { base: ['ا', 'ل'][index], glyphs };
            builder.add_shaped(span, at, metrics, id, BoxVerticalEdges::Unboxed);
        }
        builder.set_char_bytes(index, Some([2, 0][index]));
    }
    frame
}

#[test]
fn shared_raster_has_separate_ink_and_cursor_owners_after_scroll() {
    let Some(mut h) = try_harness() else {
        eprintln!("SKIP: no GPU adapter");
        return;
    };
    let mut rows = RowCache::default();
    let frame = split('M', 0.0);
    rows_equal_whole(&mut h, &mut rows, &frame, 1.0, false, "shared glyph");
    let image = whole(&mut h, &frame, 1.0, false);
    let mut ink = [false; 2];
    for y in 0..40 {
        for x in 10..30 {
            let [red, _, blue, _] = px(&image, x, y);
            let side = usize::from(x >= 20);
            assert_eq!([blue, red][side], 0, "neighbor ink at {x},{y}");
            ink[side] |= [red, blue][side] > 128;
        }
    }
    assert_eq!(ink, [true; 2], "both halves of the glyph must be visible");
    // A joining stroke extending into a neighbor's blank cell must
    // survive the same color boundary even without a shared ligature.
    let mut overlap = frame.clone();
    let (_, space) = fixture(' ');
    overlap.edit_last_glyph(|glyph| {
        if let FrameGlyph::Shaped { span, .. } = glyph {
            *span = ShapedSpan { base: ' ', glyphs: [space].into() };
        }
    });
    assert!(whole(&mut h, &overlap, 1.0, false) == image, "lost overhang at the color boundary");
    let mut moved = split('M', 8.0);
    moved.window_cursors.push(WindowCursor {
        window_id: DisplayWindowId::new(1), x: 20.0, y: 8.0, width: 10.0, height: 40.0,
        style: CursorStyle::FilledBox, color: Color::WHITE, cursor_fg: Color::BLACK, active: true,
        char_cell: Some(CharCell { x: 20.0, width: 10.0, byte: Some(0) }),
    });
    h.renderer.cursor_focused = true;
    assert_eq!(rows_equal_whole(&mut h, &mut rows, &moved, 1.0, true, "inverse after scroll").reused, 1);
    let changed = split('I', 8.0);
    assert_eq!(rows_equal_whole(&mut h, &mut rows, &changed, 1.0, false, "new contextual form").tessellated, 1);
    assert!(whole(&mut h, &moved, 1.0, false) != whole(&mut h, &changed, 1.0, false));
}

#[test]
fn shaped_ink_crosses_an_ordinary_blank_but_stops_at_the_row_ink_clip() {
    let Some(mut h) = try_harness() else {
        eprintln!("SKIP: no GPU adapter");
        return;
    };
    let mut rows = RowCache::default();
    let reference = split('M', 0.0);
    h.atlas.set_current_frame_fonts(reference.font_bindings());
    let image = whole(&mut h, &reference, 1.0, false);
    for blank in [0, 1] {
        let mut frame = two_cells('M', 0.0, Some(blank));
        rows_equal_whole(&mut h, &mut rows, &frame, 1.0, false, "ordinary receiving blank");
        assert!(whole(&mut h, &frame, 1.0, false) == image, "missing ink on side {blank}");
        // Remove the blank. The same stroke may now enter the fringe
        // in its own color, only as far as the row's widened ink clip.
        frame.retain_glyphs(|glyph| matches!(glyph, FrameGlyph::Shaped { .. }));
        let (left, right) = if blank == 0 { (15, 30) } else { (10, 25) };
        frame.edit_last_glyph(|glyph| {
            if let FrameGlyph::Shaped { x, width, clip_rect, ink_clip, .. } = glyph {
                *clip_rect = Some(Rect::new(*x, 0.0, *width, 40.0));
                *ink_clip = Some(Rect::new(px::of(left), 0.0, px::of(right - left), 40.0));
            }
        });
        rows_equal_whole(&mut h, &mut rows, &frame, 1.0, false, "shaped row edge");
        let edge = whole(&mut h, &frame, 1.0, false);
        let (mut seen, mut cut) = (false, false);
        for y in 0..40 {
            for x in 10..30 {
                let [r, g, b, _] = px(&edge, x, y);
                if !(left..right).contains(&x) {
                    cut |= px(&image, x, y)[..3] != [0; 3];
                    assert_eq!([r, g, b], [0; 3], "ink escaped at {x},{y}");
                } else if usize::from(x >= 20) == blank {
                    seen |= [b, r][blank] > 0;
                }
            }
        }
        assert!(cut, "reference must ink beyond edge {blank}");
        assert!(seen, "missing shaped overhang on side {blank}");
    }
}
