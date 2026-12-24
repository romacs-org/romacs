//! Text taken out under a covering animation: while the animation moves
//! over frames that stay the same, the root and the child it covers are
//! drawn from their last pictures, and any change of what is covered draws
//! them anew, as a pass that keeps nothing draws them.
use super::motion_overlays::marked_card;
use super::*;
use crate::render_thread::text_animations::Drawn;
use romacs_display_protocol::{FrameGlyph, call_count};
use romacs_display_protocol::frame_time::{FrameSample, observe_platform_now};
use romacs_display_protocol::text_animation::{MarkStyle, TextAnimation, TextAnimationKind};
use romacs_renderer_wgpu::cost;
use std::sync::Arc;
use std::time::Duration;

/// A frame window whose passes keep their pictures, or whose frames have
/// no identity and keep nothing.
struct World {
    render: GuiFrameRenderState,
    keeps: bool,
}

impl World {
    /// FRAME as this world is sent it.
    fn sent(&self, mut frame: FrameGlyphBuffer) -> FrameGlyphBuffer {
        if !self.keeps { frame.layout_identity = 0; }
        frame
    }

    /// ROOT with CHILD over it under COVERS at SAMPLE: the pixels, and
    /// whether the root and the child replayed.
    fn pass(&mut self, renderer: &mut WgpuRenderer, (root, child): (&FrameGlyphBuffer, &FrameGlyphBuffer), covers: &[TextAnimation], sample: FrameSample)
            -> (Vec<u8>, [u64; 2]) {
        let mut root = Arc::new(self.sent(root.clone()));
        self.render.set_current_frame(Some((*root).clone()));
        self.render.update_child_frame(self.sent(child.clone()));
        let animations = &mut self.render.compositor.text_animations;
        animations.replace((1..).zip(covers.iter().cloned()).collect());
        animations.prepare_scenes(&root, true, None, 1.0, renderer);
        animations.advance(sample);
        animations.paint(&mut root);
        renderer.set_frame_sample(sample);
        if !self.keeps { self.render.compositor.root_picture = None; }
        let counts = || [cost::ROOT_REPLAYS, cost::CHILD_REPLAYS].map(call_count::of);
        let before = counts();
        let target = target(renderer);
        let view = target.create_view(&wgpu::TextureViewDescriptor::default());
        render_frame_root_glyphs(renderer, &mut self.render, &view, &root, mapping(&root, W, H), false);
        let style = ChildFrameStyle { corner_radius: 0.0, shadow_enabled: false, shadow_layers: 0, shadow_offset: 0.0, shadow_opacity: 0.0 };
        render_frame_content_overlays(renderer, (W, H), &mut self.render, &view, &root, false, &style).unwrap();
        let after = counts();
        (pixels(renderer, &target), [after[0] - before[0], after[1] - before[1]])
    }
}

/// The card's text as frame ID's, a child of PARENT, in WINDOW, on the rows
/// at 16 and 40, laid out as IDENTITY.
fn text(id: u64, parent: u64, window: i64, identity: u64) -> FrameGlyphBuffer {
    let mut frame = marked_card();
    let mut glyphs = frame.glyph_list().clone();
    let lower = glyphs.iter().filter(|glyph| matches!(glyph, FrameGlyph::Char { .. })).cloned().map(|mut glyph| {
        if let FrameGlyph::Char { y, baseline, slot_id, .. } = &mut glyph { *y += 24.0; *baseline += 24.0; slot_id.row += 1; }
        glyph
    });
    glyphs.extend(lower.collect::<Vec<_>>());
    frame.rows = romacs_display_protocol::display_rows::FrameRows::default();
    for mut glyph in glyphs {
        if let FrameGlyph::Char { window_id, slot_id, face_id, .. } = &mut glyph {
            // The card's own background: such a cell goes, any other is blanked.
            *face_id = FaceId::new(1);
            *window_id = DisplayWindowId::new(window);
            slot_id.window_id = DisplayWindowId::new(window);
        }
        frame.rows.push(glyph);
    }
    frame.layout_identity = identity;
    // A root as wide as the target, so a child's mark is in view.
    if parent == 0 { (frame.width, frame.height) = (px::of(W), px::of(H)); }
    crate::render_thread::place_frame(&mut frame, DisplayFrameId::new(id), DisplayFrameId::new(parent), 0.0, 0.0, i32::from(parent != 0), 0.0, Color::BLACK, 1.0);
    frame.background = Color::GREEN;
    frame
}

/// A turning mark over two columns of WINDOW from byte 3 of the row at TOP.
fn mark(window: u64, top: f32) -> TextAnimation {
    let kind = TextAnimationKind::Mark { style: MarkStyle::Spin, epoch: 1, colour: [255; 3], accent: [0; 3] };
    TextAnimation { window, top: 0, cols: 2, rows: 1, anchor: Some(3), rise: Some((top, 16.0)), row_byte: Some(3),
                    fps: 30, moving: true, still: false, kind }
}

/// The root of two windows with no line between them, meeting at y 32: the
/// last row of window 1 and the first of window 2, scrolled by pixels, are
/// both laid at 24, one cut off below there and the other above.
fn stacked() -> FrameGlyphBuffer {
    let mut frame = text(42, 0, 1, 5);
    let row: Vec<_> = text(42, 0, 1, 5).glyph_list().iter()
        .filter(|glyph| matches!(glyph, FrameGlyph::Char { y, .. } if *y < 24.0)).cloned().collect();
    frame.rows = romacs_display_protocol::display_rows::FrameRows::default();
    for (window, top) in [(1, 0.0), (2, 32.0)] {
        for mut glyph in row.clone() {
            if let FrameGlyph::Char { window_id, slot_id, y, baseline, clip_rect, .. } = &mut glyph {
                *window_id = DisplayWindowId::new(window);
                slot_id.window_id = DisplayWindowId::new(window);
                (*y, *baseline) = (*y + 8.0, *baseline + 8.0);
                *clip_rect = Some(romacs_display_protocol::Rect::new(0.0, top, px::of(W), 32.0));
            }
            frame.rows.push(glyph);
        }
    }
    frame
}

/// Whether A and B differ in COLUMNS.
fn changed(a: &[u8], b: &[u8], columns: std::ops::Range<u32>) -> bool {
    (0..H).any(|y| columns.clone().any(|x| px(a, x, y) != px(b, x, y)))
}

#[test]
fn a_moving_cover_replays_what_it_covers_until_the_cover_changes() {
    let mut renderer = romacs_renderer_wgpu::gpu_policy::test_gpu::renderer(W, H).expect("GPU required for a covered frame's replay");
    let [mut kept, mut fresh] = [true, false].map(|keeps| World { render: GuiFrameRenderState::new(42, renderer.device(), 1.0), keeps });
    let root = text(42, 0, 1, 5);
    let mut child = text(43, 42, 7, 6);
    crate::render_thread::place_frame(&mut child, DisplayFrameId::new(43), DisplayFrameId::new(42), 48.0, 0.0, 1, 0.0, Color::BLACK, 1.0);
    child.background = Color::GREEN;
    let mut recoloured = child.clone();
    recoloured.background = Color::RED;
    let (upper, lower, over_child) = (mark(1, 16.0), mark(1, 40.0), mark(7, 16.0));
    let flash = TextAnimation { kind: TextAnimationKind::Flash { epoch: 1, colour: [255; 3], duration_ms: 60_000 }, ..lower.clone() };
    // What covers the frames, the child, and whether each of the two replays.
    let steps: [(&str, Vec<TextAnimation>, &FrameGlyphBuffer, [u64; 2]); 15] = [
        ("plain", vec![], &child, [0, 0]),
        ("plain again", vec![], &child, [1, 1]),
        ("a cover starts", vec![upper.clone()], &child, [0, 1]),
        ("it turns", vec![upper.clone()], &child, [1, 1]),
        ("a flash beside it", vec![upper.clone(), flash], &child, [1, 1]),
        ("the flash ends", vec![upper.clone()], &child, [1, 1]),
        ("a second in its window", vec![upper.clone(), lower.clone()], &child, [0, 1]),
        ("both turn", vec![upper.clone(), lower.clone()], &child, [1, 1]),
        ("the first ends", vec![lower.clone()], &child, [0, 1]),
        ("it moves up", vec![upper.clone()], &child, [0, 1]),
        ("one over the child", vec![upper.clone(), over_child.clone()], &child, [1, 0]),
        ("both turn over their frames", vec![upper.clone(), over_child.clone()], &child, [1, 1]),
        ("the child on another background", vec![upper, over_child], &recoloured, [1, 0]),
        ("all end", vec![], &recoloured, [0, 0]),
        ("plain at last", vec![], &recoloured, [1, 1]),
    ];
    let (start, mut last) = (observe_platform_now(), Vec::new());
    for (at, (label, covers, child, replays)) in (0..).zip(steps) {
        let sample = FrameSample::new(start.plus(Duration::from_millis(30 * at)), Duration::ZERO);
        let (expected, _) = fresh.pass(&mut renderer, (&root, child), &covers, sample);
        let (drawn, replayed) = kept.pass(&mut renderer, (&root, child), &covers, sample);
        assert!(drawn == expected, "{label}: the pixels of a pass that keeps nothing");
        assert_eq!(replayed, replays, "{label}: what the root and the child replay");
        assert!(!label.contains("child") || changed(&drawn, &last, 72..88), "{label}: its mark is in view");
        assert_eq!(drawn == last, covers.is_empty() && replays == [1, 1], "{label}: whether it looks as before");
        last = drawn;
    }
}

/// Two windows' rows laid at the same place are two covers: a mark that
/// goes from one window to the other there, with no new layout, uncovers
/// the first's text and covers the second's.
#[test]
fn a_cover_moves_between_windows_whose_rows_share_a_place() {
    let mut renderer = romacs_renderer_wgpu::gpu_policy::test_gpu::renderer(W, H).expect("GPU required for a covered frame's replay");
    let [mut kept, mut fresh] = [true, false].map(|keeps| World { render: GuiFrameRenderState::new(42, renderer.device(), 1.0), keeps });
    let (root, mut child) = (stacked(), text(43, 42, 7, 6));
    // Beside the marks, so the root's pixels under them are in view.
    crate::render_thread::place_frame(&mut child, DisplayFrameId::new(43), DisplayFrameId::new(42), 48.0, 0.0, 1, 0.0, Color::BLACK, 1.0);
    let start = observe_platform_now();
    for (at, (window, replays)) in (0..).zip([(1, 0), (1, 1), (2, 0), (2, 1), (1, 0)]) {
        let sample = FrameSample::new(start.plus(Duration::from_millis(30 * at)), Duration::ZERO);
        let covers = [mark(window, 24.0)];
        let (expected, _) = fresh.pass(&mut renderer, (&root, &child), &covers, sample);
        let (drawn, replayed) = kept.pass(&mut renderer, (&root, &child), &covers, sample);
        assert!(drawn == expected, "step {at}, over window {window}: the pixels of a pass that keeps nothing");
        assert!(matches!(kept.render.compositor.text_animations.drawn(1), Some(Drawn::Overlay(_))), "step {at}: the mark is in view");
        assert_eq!(replayed[0], replays, "step {at}, over window {window}: whether the root replays");
    }
}
