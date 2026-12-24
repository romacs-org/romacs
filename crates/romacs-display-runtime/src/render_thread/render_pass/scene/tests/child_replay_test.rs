//! A root redrawn under a child frame that stayed the same draws the child
//! from its last picture, though Lisp presented it again; a changed child
//! is walked; the picture goes with the child.
use super::*;
use romacs_display_protocol::{PresentationId, call_count};
use romacs_renderer_wgpu::cost;

/// The child frame, laid out as IDENTITY, sent with PRESENTATION.
fn sent(identity: u64, presentation: u64) -> FrameGlyphBuffer {
    let mut child = picture(43, 42, 64.0);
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
