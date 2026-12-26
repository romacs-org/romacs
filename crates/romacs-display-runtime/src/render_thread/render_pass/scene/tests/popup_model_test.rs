//! A model in a popup, loaded and turned: the popup's root is asked for the
//! frames, through the real load, renderer and child frame pass, and another
//! window is not.
use super::*;
use crate::render_thread::RenderApp;
use crate::render_thread::frame_sched::{DemandReason, NativeWindowId};
use crate::render_thread::models::{frame_rate, picture_of};
use romacs_display_protocol::call_count;
use romacs_display_protocol::model::{ModelChange, ModelMeshSpec, ModelView};
use romacs_display_protocol::types::SurfaceId;
use romacs_renderer_wgpu::cost;
use romacs_renderer_wgpu::gpu_policy::test_gpu;
use romacs_renderer_wgpu::model::ModelStatus;
use std::time::Instant;

const MODEL: u32 = 5;
const ROOT: u64 = 42;
const OTHER: u64 = 9;

/// The root ROOT under a popup whose one glyph is the model.
fn popup_app(renderer: WgpuRenderer) -> RenderApp {
    let mut app = crate::render_thread::tests::make_test_app();
    for id in [ROOT, OTHER] {
        app.frame_windows.prepare_window(id, W, H, "window".into());
        let window = app.frame_windows.get_mut(id).unwrap();
        window.render = GuiFrameRenderState::new(id, renderer.device(), 1.0);
        window.render.set_dirty(false);
    }
    let mut popup = picture(43, ROOT, 64.0);
    popup.layout_identity = 7;
    let mut glyphs = romacs_display_protocol::FrameGlyphBuilder::new(&mut popup);
    glyphs.set_draw_context(DisplayWindowId::new(1), GlyphRowRole::Text, None);
    glyphs.add_surface((SurfaceId::new(MODEL), romacs_display_protocol::SurfacePresentation::default()),
                       (8.0, 8.0, glyphs.slot_row(8.0)), (32.0, 32.0), FaceId::new(1));
    let render = &mut app.frame_windows.get_mut(ROOT).unwrap().render;
    render.set_current_frame(Some(pane_frame()));
    assert!(render.update_child_frame(popup));
    render.set_dirty(false);
    app.renderer = Some(renderer);
    app
}

/// ROOT and its popup drawn and presented, as `render_frame_window_impl` does.
fn draw(app: &mut RenderApp) {
    app.render_dirty_models();
    let current = app.model_picture();
    let mut renderer = app.renderer.take().unwrap();
    let texture = target(&renderer);
    let view = texture.create_view(&wgpu::TextureViewDescriptor::default());
    renderer.take_drawn_surfaces();
    renderer.collect_referenced_surfaces();
    let render = &mut app.frame_windows.get_mut(ROOT).unwrap().render;
    draw_root_with_children(&mut renderer, render, &view, &pane_frame());
    render.compositor.note_shown_surfaces(renderer.take_referenced_surfaces());
    let picture = picture_of(renderer.take_drawn_surfaces(), &current);
    app.renderer = Some(renderer);
    app.note_models_presented(ROOT, picture);
}

fn load(app: &mut RenderApp) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("quad.obj");
    std::fs::write(&path, b"v -1 -1 0\nv 1 -1 0\nv 1 1 0\nv -1 1 0\nf 1 2 3 4\n").unwrap();
    app.handle_model_create(MODEL, vec![ModelMeshSpec { path, sha256: None }], ModelView::default(), [0.0, 0.0, 0.0, 1.0], (32, 32));
    draw(app);
    let deadline = Instant::now() + Duration::from_secs(20);
    while app.models.status(MODEL) == Some(ModelStatus::Loading) {
        assert!(Instant::now() < deadline, "the load never finished");
        std::thread::sleep(Duration::from_millis(2));
        app.service_models(romacs_display_protocol::frame_time::observe_platform_now());
    }
    assert_eq!(app.models.status(MODEL), Some(ModelStatus::Ready));
}

fn turn(app: &mut RenderApp, step: u32) {
    let view = ModelView { yaw: f64::from(step) * 10.0, ..ModelView::default() };
    app.handle_model_update(MODEL, u64::from(step), ModelChange::View(view));
}

/// Whether the model asks a frame of window ID.
fn asks(app: &RenderApp, id: u64) -> bool {
    frame_rate(&app.models, app.frame_windows.get(id).unwrap(), false).is_some()
}

#[test]
fn a_model_in_a_popup_asks_its_root_once_loaded_and_at_each_turn() {
    let renderer = test_gpu::renderer(W, H).expect("GPU required for a model in a popup");
    if !test_gpu::draws_models() { return }
    let mut app = popup_app(renderer);
    load(&mut app);
    app.redraw_written_surfaces(None);
    let dirty = [ROOT, OTHER].map(|id| app.frame_windows.get(id).unwrap().render.compositor.dirty);
    assert_eq!(dirty, [true, false], "the load asks the root alone");
    // Each turn draws over a popup replayed from its kept picture.
    for step in 1..=2 {
        let replays = call_count::of(cost::CHILD_REPLAYS);
        draw(&mut app);
        assert_eq!(call_count::of(cost::CHILD_REPLAYS), replays + 1);
        assert!(!asks(&app, ROOT), "the root shows it");
        turn(&mut app, step);
        assert_eq!([ROOT, OTHER].map(|id| asks(&app, id)), [true, false]);
    }
    // A draw that fails is the coordinator's to retry, after its backoff.
    app.draw_frame(ROOT);
    assert!(!asks(&app, ROOT));
    assert!(app.frame_coordinator.has_deadline(NativeWindowId(ROOT), DemandReason::Expose));
}
