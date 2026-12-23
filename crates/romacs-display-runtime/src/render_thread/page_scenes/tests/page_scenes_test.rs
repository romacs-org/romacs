use super::*;
use romacs_display_protocol::face::BoxVerticalEdges;
use romacs_display_protocol::frame_glyphs::DisplaySlotId;
use romacs_display_protocol::types::DisplayWindowId;

/// A frame whose window WINDOW shows ROWS rows of COLS cells, 9 by 22
/// pixels, from (5, 20).
pub(super) fn frame(window: u64, rows: u32, cols: u16) -> FrameGlyphBuffer {
    let mut frame = FrameGlyphBuffer::new();
    frame.char_width = 9.0;
    for row in 0..rows {
        for col in 0..cols {
            let (x, y) = (5.0 + f32::from(col) * 9.0, 20.0 + px::of(row) * 22.0);
            frame.rows.push(FrameGlyph::Char {
                window_id: DisplayWindowId::new(window.cast_signed()),
                row_role: GlyphRowRole::Text,
                clip_rect: None,
                ink_clip: None,
                slot_id: DisplaySlotId { window_id: DisplayWindowId::new(window.cast_signed()), row, col },
                char: ' ',
                composed: None,
                x,
                y,
                baseline: y + 16.0,
                width: 9.0,
                height: 22.0,
                ascent: 16.0,
                face_id: FaceId::new(3),
                box_vertical_edges: BoxVerticalEdges::Both,
                byte: None,
            });
        }
    }
    frame
}

fn logo(window: u64, top: i32) -> TextAnimation {
    TextAnimation { window, top, cols: 10, rows: 4, anchor: None, rise: None, row_byte: None, fps: 25, moving: true, still: false,
                    kind: TextAnimationKind::Logo { cell_aspect: 0.4, epoch: 0, colours: LogoColours::default() } }
}

#[test]
fn a_block_is_placed_from_its_window_s_text_cells() {
    let block = block(&frame(1, 6, 12), &logo(1, 0)).expect("a block");
    assert_eq!(block.origin, kurbo::Point::new(5.0, 20.0));
    assert_eq!(block.cell, Size::new(9.0, 22.0));
    assert_eq!((block.window, block.face), (DisplayWindowId::new(1), FaceId::new(3)));
}

#[test]
fn a_block_scrolled_above_its_window_starts_above_it() {
    let block = block(&frame(1, 6, 12), &logo(1, -2)).expect("its last rows show");
    assert_eq!(block.origin, kurbo::Point::new(5.0, 20.0 - 2.0 * 22.0));
}

#[test]
fn a_block_needs_a_text_cell_of_its_own_window() {
    assert_eq!(block(&frame(2, 6, 12), &logo(1, 0)), None, "another window's text");
    assert_eq!(block(&frame(1, 6, 12), &logo(1, -6)), None, "scrolled out of view");
}

#[test]
fn pointer_tilt_tracks_the_mark_and_holds_while_paused() {
    let mut tilt = Tilt::default();
    let at = Some(Point::new(375.0, 145.0));
    assert!(!tilt.leans(at), "not drawn yet");
    tilt.mark = Some((Rect::new(100.0, 100.0, 400.0, 300.0), None));
    let pose = tilt.sample(0.04, at);
    assert!(pose[0] > 0.0 && pose[0] < 8.0 && pose[1] < 0.0);
    assert_eq!(tilt.sample(0.04, None).map(f32::to_bits), pose.map(f32::to_bits));
    let away = tilt.sample(0.08, Some(Point::new(30.0, 40.0)));
    assert!(away[0] > 0.0 && away[0] < pose[0]);
}

#[test]
fn the_mark_leans_to_the_pointer_and_stands_once_it_is_there() {
    let mark = Rect::new(100.0, 100.0, 400.0, 300.0);
    let mut tilt = Tilt { mark: Some((mark, None)), ..Tilt::default() };
    let at = Some(Point::new(375.0, 145.0));
    assert!(tilt.leans(at) && !tilt.leans(None) && !tilt.leans(Some(Point::new(30.0, 40.0))));
    let mut frames = 0_u8;
    while tilt.leans(at) {
        frames += 1;
        tilt.sample(f64::from(frames) / 60.0, at);
        assert!(frames < 60, "it stands within a second");
    }
    assert!(tilt.leans(None), "and turns back once the pointer leaves");
    tilt.mark = Some((mark, Some(romacs_display_protocol::Rect::new(100.0, 100.0, 50.0, 50.0))));
    assert!(tilt.leans(at), "a pointer over what its window clips away is elsewhere");
}

fn draw_placement(app: &mut crate::render_thread::RenderApp, id: u64, scale: f64) -> (u32, u32) {
    use crate::render_thread::frame_windows::FrameLifecycle;
    let window = app.frame_windows.get_mut(id).unwrap();
    let FrameLifecycle::Pending { scale_factor, .. } = &mut window.lifecycle else { panic!("offscreen") };
    *scale_factor = scale;
    app.prepare_frame_state_for_render(id);
    let compositor = &mut app.frame_windows.get_mut(id).unwrap().render.compositor;
    let mut frame = compositor.current_frame.clone().unwrap();
    compositor.text_animations.paint(&mut frame);
    let placement = frame.glyphs().find_map(|glyph| match glyph {
        FrameGlyph::Surface { window_id, surface_id, .. } if window_id.get().cast_unsigned() == id => Some(surface_id.get()),
        _ => None,
    }).expect("placement on the drawing root");
    let (_, (width, _)) = app.renderer.as_ref().unwrap().surface_geometry(placement).unwrap();
    (placement, width)
}

#[test]
fn a_secondary_root_draws_and_frees_its_own_placements() {
    use crate::render_thread::{render_quality::RenderBackendProfile, runtime_tests::make_test_app};
    use romacs_display_protocol::{Color, DisplayFrameId, PresentationId};
    let mut app = make_test_app();
    app.install_backend_profile(RenderBackendProfile::hardware());
    let renderer = romacs_renderer_wgpu::gpu_policy::test_gpu::renderer(1000, 832).unwrap();
    app.frame_windows.adopt_primary_frame_id(7);
    app.frame_windows.prepare_window(9, 1000, 832, String::new());
    for id in [7, 9] {
        let render = &mut app.frame_windows.get_mut(id).unwrap().render;
        render.populate_glyph_atlas(renderer.device(), 1.0);
        render.set_current_frame(Some(frame(id, 36, 110)));
        let animation = TextAnimation { cols: 110, rows: 36, ..logo(id, 0) };
        render.compositor.text_animations.install(vec![(id, animation)], None);
    }
    app.renderer = Some(renderer);
    let (second, wide) = draw_placement(&mut app, 9, 2.0);
    let (first, normal) = draw_placement(&mut app, 7, 1.0);
    assert_ne!(first, second);
    assert!(wide.abs_diff(2 * normal) <= 1);
    assert_eq!(draw_placement(&mut app, 9, 1.0), (second, normal), "same motion after DPI change");
    app.handle_window_occluded(9, true);
    let mut empty = FrameGlyphBuffer::with_size(1000.0, 832.0);
    empty.presentation_id = PresentationId::new(1);
    crate::render_thread::place_frame(&mut empty, DisplayFrameId::new(9), DisplayFrameId::new(0),
                                     0.0, 0.0, 0, 0.0, Color::BLACK, 1.0);
    app.ingest_paint(empty.into());
    assert!(!app.renderer.as_ref().unwrap().has_surface(second), "retired without drawing");
    assert!(app.renderer.as_ref().unwrap().has_surface(first));
    app.retire_window(9);
    app.retire_window(7);
    assert!(!app.renderer.as_ref().unwrap().has_shader_surfaces(), "running scene and its inputs freed");
}

/// Motion draws from the layout solved for the block; a block of another
/// size, or a new start in it, is solved again.
#[test]
fn a_scene_is_laid_out_when_its_block_changes_not_as_it_moves() {
    let mut gpu = romacs_renderer_wgpu::gpu_policy::test_gpu::renderer(1000, 832).unwrap();
    let mut scene = PageScene::new();
    let fresh = |scene: &PageScene| {
        let size = scene.built.unwrap().geometry.placement.size();
        layout::solve(&scene.scene, size, &BTreeMap::new(), &mut NoImages)
    };
    let mut at = |scene: &mut PageScene, (cols, rows), epoch, moved: f64| {
        let kind = TextAnimationKind::Logo { cell_aspect: 0.4, epoch, colours: LogoColours::default() };
        let animation = TextAnimation { cols, rows, kind, ..logo(7, 0) };
        scene.prepare(&frame(7, 36, 110), &animation, moved, None, 1.0, &mut gpu);
        assert!(!scene.failed && scene.shown.is_some());
    };
    at(&mut scene, (110, 36), 0, 0.1);
    let first = scene.solved.clone();
    assert_eq!(first, fresh(&scene));
    // A layout no scene has stays: nothing was solved over it.
    scene.solved.size = Size::new(1.0, 1.0);
    for step in 2..6 {
        at(&mut scene, (110, 36), 0, f64::from(step) / 10.0);
    }
    assert_eq!(scene.solved.size, Size::new(1.0, 1.0));
    at(&mut scene, (80, 18), 0, 2.0);
    assert_eq!(scene.solved, fresh(&scene), "refitted");
    assert_ne!(scene.solved, first, "a smaller block");
    at(&mut scene, (110, 36), 1, 2.1);
    assert_eq!(scene.solved, first, "a new start");
}

#[test]
fn scene_inputs_survive_peer_rescaling_and_rebuild_after_device_loss() {
    let renderer = || romacs_renderer_wgpu::gpu_policy::test_gpu::renderer(1000, 832).unwrap();
    let mut gpu = renderer();
    let mut scene = PageScene::new();
    let animation = TextAnimation { cols: 110, rows: 36, ..logo(7, 0) };
    let frame = frame(7, 36, 110);
    let Surfaces { field, mark, placement } = scene.surfaces;
    let draw = |scene: &mut PageScene, gpu: &mut WgpuRenderer| {
        let mut atlas = WgpuGlyphAtlas::new(gpu.device());
        scene.prepare(&frame, &animation, 0.1, None, 1.5, gpu);
        gpu.process_shader_surfaces();
        scene.draw(gpu, &mut atlas);
    };
    let sizes = |gpu: &WgpuRenderer| [field, mark, placement].map(|id| gpu.surface_geometry(id).unwrap().1);
    draw(&mut scene, &mut gpu);
    let expected = sizes(&gpu);
    assert_eq!(expected[0].1, landing::field_size().1 * 3 / 2);
    gpu.set_scale_factor(2.0);
    assert_eq!(sizes(&gpu), expected, "another root cannot resize these inputs");
    drop(gpu);
    let mut rebuilt = renderer();
    draw(&mut scene, &mut rebuilt);
    assert_eq!(sizes(&rebuilt), expected);
    scene.free(&mut rebuilt);
    assert!(!rebuilt.has_shader_surfaces());
}
