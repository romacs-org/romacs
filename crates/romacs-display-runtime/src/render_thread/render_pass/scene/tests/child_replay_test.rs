//! A root redrawn under a child frame that stayed the same draws the child
//! from its last picture, though Lisp presented it again; a changed child
//! is walked; the picture goes with the child.
use super::*;
use romacs_display_protocol::{PresentationId, call_count};
use romacs_renderer_wgpu::cost;

/// The child frame, laid out as IDENTITY, sent with PRESENTATION: its one
/// cell in another colour than the frame's, which would leave it unpainted.
fn sent(identity: u64, presentation: u64) -> FrameGlyphBuffer {
    let mut child = picture(43, 42, 64.0);
    child.background = Color::BLACK;
    (child.layout_identity, child.presentation_id) = (identity, PresentationId::new(presentation));
    crate::render_thread::place_frame(&mut child, DisplayFrameId::new(43), DisplayFrameId::new(42), 8.0, 8.0, 1, 0.0, Color::BLACK, 1.0);
    child
}

/// ROOT and its child frames drawn: the child pass's glyphs walked and
/// bytes uploaded, and the pixels.
fn drawn(renderer: &mut WgpuRenderer, render: &mut GuiFrameRenderState, root: &FrameGlyphBuffer) -> ([u64; 2], Vec<u8>) {
    let target = target(renderer);
    let view = target.create_view(&wgpu::TextureViewDescriptor::default());
    draw_root(renderer, render, &view, root);
    let style = ChildFrameStyle { corner_radius: 0.0, shadow_enabled: false, shadow_layers: 0, shadow_offset: 0.0, shadow_opacity: 0.0 };
    let counts = || [cost::GLYPHS_WALKED, cost::BYTES_UPLOADED].map(call_count::of);
    let before = counts();
    render_frame_content_overlays(renderer, (W, H), render, &view, root, false, &style).unwrap();
    let after = counts();
    ([after[0] - before[0], after[1] - before[1]], pixels(renderer, &target))
}

#[test]
fn an_unchanged_child_under_a_changed_root_is_neither_walked_nor_uploaded() {
    let mut renderer = romacs_renderer_wgpu::gpu_policy::test_gpu::renderer(W, H).expect("GPU required for a child frame's replay");
    let mut render = GuiFrameRenderState::new(42, renderer.device(), 1.0);
    let mut root = pane_frame();
    render.set_current_frame(Some(root.clone()));
    assert!(render.update_child_frame(sent(7, 1)));
    let ([walked, first], _) = drawn(&mut renderer, &mut render, &root);
    assert!(walked > 0, "the first draw walks it");
    // The bytes its box takes, with no glyph in it.
    let mut empty = sent(0, 1);
    empty.rows = romacs_display_protocol::display_rows::FrameRows::default();
    let mut bare = GuiFrameRenderState::new(42, renderer.device(), 1.0);
    bare.set_current_frame(Some(root.clone()));
    assert!(bare.update_child_frame(empty));
    let ([_, boxed], _) = drawn(&mut renderer, &mut bare, &root);
    assert!(boxed < first);
    for (presentation, background) in [(2, Color::BLUE), (3, Color::RED)] {
        root.background = background;
        assert!(render.update_child_frame(sent(7, presentation)), "presented again");
        let (cost, image) = drawn(&mut renderer, &mut render, &root);
        assert_eq!(cost, [0, boxed], "neither walked nor its glyphs uploaded");
        let mut fresh = GuiFrameRenderState::new(42, renderer.device(), 1.0);
        fresh.set_current_frame(Some(root.clone()));
        assert!(fresh.update_child_frame(sent(7, presentation)));
        assert!(image == drawn(&mut renderer, &mut fresh, &root).1, "the pixels of a fresh draw");
    }
    assert!(render.update_child_frame(sent(8, 4)));
    let ([walked, _], _) = drawn(&mut renderer, &mut render, &root);
    assert!(walked > 0, "another layout is walked");
    assert_eq!(render.compositor.child_pictures.len(), 1);
    assert!(render.remove_child_frame(43));
    drawn(&mut renderer, &mut render, &root);
    assert!(render.compositor.child_pictures.is_empty(), "its picture went with it");
}

/// A child warmed, its text taken out under a covering animation, dismissed
/// into a ghost that keeps that picture, then shown again plain: each draws
/// what a pass with no picture kept draws.
#[test]
fn a_covered_dismissed_and_reopened_child_never_draws_a_stale_picture() {
    use super::motion_overlays::{drawer, marked_card};
    use romacs_display_protocol::frame_time::observe_platform_now;
    use romacs_display_protocol::text_animation::{MarkStyle, TextAnimation, TextAnimationKind};
    use std::time::Duration;
    let mut renderer = romacs_renderer_wgpu::gpu_policy::test_gpu::renderer(W, H).expect("GPU required for a child frame's replay");
    let mut render = GuiFrameRenderState::new(42, renderer.device(), 1.0);
    let mut root = FrameGlyphBuffer::with_size(96.0, 64.0);
    crate::render_thread::place_frame(&mut root, DisplayFrameId::new(42), DisplayFrameId::new(0), 0.0, 0.0, 0, 0.0, Color::BLACK, 1.0);
    render.set_current_frame(Some(root.clone()));
    render.compositor.child_frames.set_motion(true);
    let card = || { let mut card = marked_card(); card.layout_identity = 7; card };
    let start = observe_platform_now();
    let at = |ms| start.plus(Duration::from_millis(ms));
    let draw_at = drawer(root.clone());
    // The pixels at MS, those of a pass with no picture kept, and whether
    // the child replayed.
    let stage = |renderer: &mut WgpuRenderer, render: &mut GuiFrameRenderState, ms, label: &str| {
        render.compositor.child_frames.advance_reveals(at(ms));
        let kept = std::mem::take(&mut render.compositor.child_pictures);
        let fresh = draw_at(renderer, render, at(ms));
        render.compositor.child_pictures = kept;
        let before = call_count::of(cost::CHILD_REPLAYS);
        let drawn = draw_at(renderer, render, at(ms));
        assert!(drawn == fresh, "{label}: the pixels of a fresh draw");
        (drawn, call_count::of(cost::CHILD_REPLAYS) - before)
    };
    assert!(render.update_child_frame(card()));
    render.compositor.child_frames.advance_reveals(start);
    let (plain, _) = stage(&mut renderer, &mut render, 200, "warm");
    assert_eq!(stage(&mut renderer, &mut render, 201, "again").1, 1, "the warm child replays");
    let kind = TextAnimationKind::Mark { style: MarkStyle::Spin, epoch: 1, colour: [255; 3], accent: [0; 3] };
    let mark = TextAnimation { window: 7, top: 0, cols: 2, rows: 1, anchor: Some(3), rise: Some((16.0, 16.0)), row_byte: Some(3),
                               fps: 30, moving: true, still: false, kind };
    render.compositor.text_animations.replace(vec![(1, mark)]);
    render.compositor.text_animations.prepare_scenes(&root, true, None, 1.0, &mut renderer);
    let (covered, _) = stage(&mut renderer, &mut render, 210, "covered");
    assert!(covered != plain, "the mark shows");
    render.compositor.text_animations.replace(Vec::new());
    assert!(render.remove_child_frame(43));
    for ms in [220, 230, 250] {
        assert!(stage(&mut renderer, &mut render, ms, "its ghost").0 != plain);
    }
    render.show_child_frame(43);
    assert!(render.update_child_frame(card()));
    stage(&mut renderer, &mut render, 260, "reopened");
    let (settled, _) = stage(&mut renderer, &mut render, 600, "settled");
    assert!(settled == plain, "the card as it was");
    assert_eq!(stage(&mut renderer, &mut render, 601, "settled again").1, 1, "and it replays");
}
