//! Row retention across atlas refusals and repeated frame submissions.

use std::sync::Arc;
use std::time::Duration;

use romacs_display_protocol::call_count;
use romacs_display_protocol::display_rows::{DisplayRow, Look, PlacedRow, RowFilm, RowGlyph, RowInk, RowKind};
use romacs_display_protocol::face::BoxVerticalEdges;
use romacs_display_protocol::frame_glyphs::{FrameGlyphBuffer, GlyphRowRole};
use romacs_display_protocol::types::{Color, DisplayWindowId, FaceId};
use romacs_display_protocol::{
    DeviceScale, GeometrySize, LogicalPixels, PresentMapping, PresentationExtent, SurfaceState,
};
use romacs_motion::{Cell, Film, Frame};

use super::RowCache;
use super::super::glyph_pass::{ChildContent, GlyphPicture};
use crate::WgpuRenderer;
use crate::cost;
use crate::glyph_atlas::WgpuGlyphAtlas;
use crate::gpu_policy::test_gpu;

const SIZE: u32 = 64;

/// One character to a row, each row's at its y, with IDENTITY as the
/// frame's layout identity.
fn frame(rows: &[(char, f32)], identity: u64) -> FrameGlyphBuffer {
    let mut frame = FrameGlyphBuffer::with_size(64.0, 64.0);
    frame.layout_identity = identity;
    frame.set_face_with_font(FaceId::new(0), Color::WHITE, Some(Color::BLACK), "monospace", 400, false, 12.0, 0, None, 0, None, 0, None);
    let mut frame_b = romacs_display_protocol::FrameGlyphBuilder::new(&mut frame);
    frame_b.set_draw_context(DisplayWindowId::new(1), GlyphRowRole::Text, None);
    for &(ch, y) in rows {
        frame_b.add_char(ch, (2.0, y, frame_b.slot_row(y)), (10.0, 14.0, 11.0), FaceId::new(0), BoxVerticalEdges::Both);
    }
    frame
}

/// A new texture to draw on.
fn target(renderer: &WgpuRenderer) -> wgpu::TextureView {
    renderer.device().create_texture(&wgpu::TextureDescriptor {
        label: Some("rows-test-target"),
        size: wgpu::Extent3d { width: SIZE, height: SIZE, depth_or_array_layers: 1 },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Bgra8UnormSrgb,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
        view_formats: &[],
    }).create_view(&wgpu::TextureViewDescriptor::default())
}

/// FRAME drawn through ROWS: rows tessellated and frames replayed.
fn draw(renderer: &mut WgpuRenderer, atlas: &mut WgpuGlyphAtlas, rows: &mut RowCache, frame: &FrameGlyphBuffer) -> (u64, u64) {
    let view = target(renderer);
    let Ok(SurfaceState::Drawable(surface)) = SurfaceState::from_device_size(SIZE, SIZE, DeviceScale::ONE) else {
        unreachable!("a test target is drawable")
    };
    let extent = GeometrySize::<LogicalPixels>::from_px(frame.width, frame.height).expect("a test frame's size");
    let mapping = PresentMapping::top_left_clip(surface, PresentationExtent::new(frame.presentation_id, extent));
    atlas.set_current_frame_fonts(frame.font_bindings());
    let counts = || [cost::ROWS_TESSELLATED, cost::ROOT_REPLAYS].map(call_count::of);
    let before = counts();
    renderer.render_frame_rows(&view, frame, atlas, rows, mapping, false);
    let after = counts();
    (after[0] - before[0], after[1] - before[1])
}

#[test]
fn a_row_refused_a_glyph_is_tessellated_again_and_its_frame_never_replayed() {
    let Ok(mut renderer) = test_gpu::renderer(SIZE, SIZE) else {
        println!("skipped: no GPU");
        return;
    };
    let mut atlas = WgpuGlyphAtlas::new(renderer.device());
    // One page per material, room for one glyph.
    atlas.shrink(12, 1);
    let mut rows = RowCache::default();
    draw(&mut renderer, &mut atlas, &mut rows, &frame(&[('M', 0.0)], 7));
    // The kept row pins the only page: the new row's glyph is refused.
    let both = frame(&[('M', 0.0), ('W', 20.0)], 8);
    let refusals = atlas.refusals();
    assert_eq!(draw(&mut renderer, &mut atlas, &mut rows, &both), (1, 0), "the new row is tessellated");
    assert!(atlas.refusals() > refusals, "the atlas refused the new row's glyph");
    assert_eq!(draw(&mut renderer, &mut atlas, &mut rows, &both), (1, 0), "not replayed: the row lacking its glyph again");
    // Alone, the row's glyph takes the page; then it is kept and replayed.
    let alone = frame(&[('W', 20.0)], 9);
    let refusals = atlas.refusals();
    assert_eq!(draw(&mut renderer, &mut atlas, &mut rows, &alone), (1, 0), "the row is tessellated whole");
    assert_eq!(atlas.refusals(), refusals, "nothing refused");
    assert_eq!(draw(&mut renderer, &mut atlas, &mut rows, &alone), (0, 1), "and its frame replayed");
}

#[test]
fn retained_text_capacity_stays_flat_across_submissions() {
    let Ok(mut renderer) = test_gpu::renderer(SIZE, SIZE) else {
        println!("skipped: no GPU");
        return;
    };
    let mut atlas = WgpuGlyphAtlas::new(renderer.device());
    let mut rows = RowCache::default();
    let glyphs = vec![('M', 0.0); 5000];
    let mut text = frame(&glyphs, 7);
    assert_eq!(rows.picture.text_bytes(), 0);
    draw(&mut renderer, &mut atlas, &mut rows, &text);
    let capacity = rows.picture.text_bytes();
    eprintln!("retained text bytes for 5000 glyphs: {capacity}");
    assert_eq!(capacity, 5000 * size_of::<crate::vertex::CoverageGlyphInstance>() as u64);
    for identity in [7, 8, 8, 9] {
        let replay = text.layout_identity == identity;
        text.layout_identity = identity;
        let before = call_count::of(cost::BYTES_UPLOADED);
        let (_, replayed) = draw(&mut renderer, &mut atlas, &mut rows, &text);
        let uploaded = call_count::of(cost::BYTES_UPLOADED) - before;
        assert_eq!(replayed, u64::from(replay));
        assert_eq!(uploaded == 0, replay);
        assert_eq!(rows.picture.text_bytes(), capacity);
        assert_eq!(renderer.glyph_stats.buffers_created, 0);
    }
}

/// Draw CHILD's content through PICTURE: child frames replayed and glyphs walked.
fn draw_child(renderer: &mut WgpuRenderer, atlas: &mut WgpuGlyphAtlas, picture: &mut GlyphPicture, child: &FrameGlyphBuffer) -> (u64, u64) {
    let target = target(renderer);
    let content = ChildContent { surface: (SIZE, SIZE), offset: (0.0, 0.0), alpha: 1.0, scissor: None, clip: None };
    atlas.set_current_frame_fonts(child.font_bindings());
    let counts = || [cost::CHILD_REPLAYS, cost::GLYPHS_WALKED].map(call_count::of);
    let before = counts();
    renderer.render_child_content(&target, child, atlas, false, &content, Some(picture));
    let after = counts();
    (after[0] - before[0], after[1] - before[1])
}

#[test]
fn a_child_whose_atlas_page_was_evicted_is_walked_again() {
    let Ok(mut renderer) = test_gpu::renderer(SIZE, SIZE) else {
        println!("skipped: no GPU");
        return;
    };
    let mut atlas = WgpuGlyphAtlas::new(renderer.device());
    // One page per material, room for one glyph.
    atlas.shrink(12, 1);
    let (mut rows, mut picture) = (RowCache::default(), GlyphPicture::default());
    let (blank, child) = (frame(&[], 1), frame(&[('M', 0.0)], 7));
    draw(&mut renderer, &mut atlas, &mut rows, &blank);
    assert_eq!(draw_child(&mut renderer, &mut atlas, &mut picture, &child), (0, 1));
    draw(&mut renderer, &mut atlas, &mut rows, &blank);
    assert_eq!(draw_child(&mut renderer, &mut atlas, &mut picture, &child), (1, 0), "its page still holds its glyph");
    // The root's glyph takes the only page and pins it: the child is walked,
    // lacks its glyph, and is not kept.
    draw(&mut renderer, &mut atlas, &mut rows, &frame(&[('W', 20.0)], 2));
    for _ in 0..2 {
        assert_eq!(draw_child(&mut renderer, &mut atlas, &mut picture, &child), (0, 1), "its page went to the root's glyph");
    }
    draw(&mut renderer, &mut atlas, &mut rows, &blank);
    assert_eq!(draw_child(&mut renderer, &mut atlas, &mut picture, &child), (0, 1), "walked whole");
    assert_eq!(draw_child(&mut renderer, &mut atlas, &mut picture, &child), (1, 0), "and kept again");
}

/// A film's block goes with its page and is made again, holding its
/// picture, when the film is next drawn.
#[test]
fn a_film_whose_atlas_page_was_evicted_is_drawn_again() {
    let mut renderer = test_gpu::renderer(SIZE, SIZE).expect("films need a GPU adapter");
    let mut atlas = WgpuGlyphAtlas::new(renderer.device());
    // One page per material, room for one film.
    atlas.shrink(16, 1);
    let mut rows = RowCache::default();
    let mut draw = |frame: &FrameGlyphBuffer| {
        let (before, refusals) = (call_count::of(cost::FILM_WRITES), atlas.refusals());
        let (_, replayed) = draw(&mut renderer, &mut atlas, &mut rows, frame);
        assert_eq!(atlas.refusals(), refusals, "the page is free to take");
        (call_count::of(cost::FILM_WRITES) - before, replayed)
    };
    let (film, other) = (film_frame(7, 255), film_frame(8, 99));
    assert_eq!(draw(&film), (1, 0));
    assert_eq!(draw(&film), (0, 1), "its block holds the picture");
    for _ in 0..2 {
        assert_eq!(draw(&other), (1, 0), "another film takes the page");
        assert_eq!(draw(&film), (1, 0), "and this one takes it back");
        assert_eq!(draw(&film), (0, 1));
    }
}

/// A frame of one character that shows a film of INK.
fn film_frame(identity: u64, ink: u8) -> FrameGlyphBuffer {
    let mut frame = frame(&[], identity);
    let glyph = RowGlyph { x: 0.0, y: 0.0, dy: 0.0, width: 10.0, height: 14.0, ascent: 11.0, ch: 'x' as u32, byte: 0, slot: 0,
                           kind: RowKind::Char, look: Look::new(BoxVerticalEdges::Both, RowInk::Face) };
    let cell = Cell { width: 1, height: 1 };
    let film = Film::new(1, cell, &[Frame { hold: Duration::from_millis(40), samples: vec![ink] }], 0).unwrap();
    let shows = RowFilm { glyphs: 0..1, film: Arc::new(film), column: 0 };
    frame.rows.place(PlacedRow {
        origin: (2.0, 0.0), window: DisplayWindowId::new(1), role: GlyphRowRole::Text, clip: None, ink_clip: None, cell: (10.0, 14.0),
        palette: Arc::from([FaceId::new(0); 3]), row: Arc::new(DisplayRow::new(vec![glyph], vec![]).showing(vec![shows]).lasting()),
    });
    frame
}
