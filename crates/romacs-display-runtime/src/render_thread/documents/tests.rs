//! Which windows a document's change redraws.
use std::collections::HashSet;

use romacs_display_protocol::document::DocumentChange;
use romacs_renderer_wgpu::gpu_policy::test_gpu;

use crate::render_thread::RenderApp;
use crate::thread_comm::{AssetCommand, RenderCommand, ThreadComms};

mod clock_test;

const DOCUMENT: u32 = 40;
const OTHER: u32 = 41;

/// The two frames' ids still marked to draw again, the marks cleared.
fn take_dirty(app: &mut RenderApp) -> Vec<u64> {
    [1, 2].into_iter()
        .filter(|&id| std::mem::take(&mut app.frame_windows.get_mut(id).expect("the frame").render.compositor.dirty))
        .collect()
}

/// Two top-level windows, each showing a document of its own: Lisp changing
/// the first's and the wheel over it draw the first again, a click only what
/// it changes, and the second keeps its picture throughout.
#[test]
fn a_document_change_redraws_only_the_window_showing_it() {
    let Ok(renderer) = test_gpu::renderer(64, 32) else {
        eprintln!("skipped: no GPU adapter");
        return;
    };
    let (emacs, render) = ThreadComms::new().split();
    let mut app = RenderApp::new(render, 800, 600, "test".to_string());
    app.renderer = Some(renderer);
    app.frame_windows.prepare_window(1, 800, 600, "first".into());
    app.frame_windows.prepare_window(2, 800, 600, "second".into());
    for (frame, shown) in [(1, DOCUMENT), (2, OTHER)] {
        app.frame_windows.get_mut(frame).expect("the frame").render.compositor.note_shown_surfaces(HashSet::from([shown]));
    }
    app.documents.create(DOCUMENT, (64, 32));
    app.documents.create(OTHER, (64, 32));
    app.redraw_updated_documents();
    take_dirty(&mut app);

    let change = DocumentChange::Background([0.0, 0.0, 0.0]);
    emacs.cmd_tx.try_send(RenderCommand::Asset(AssetCommand::DocumentUpdate { id: DOCUMENT, change })).expect("sent");
    app.process_commands();
    assert_eq!(take_dirty(&mut app), [1], "Lisp's change");

    app.documents.wheel(DOCUMENT, 40.0);
    app.service_surfaces(romacs_display_protocol::frame_time::observe_platform_now());
    assert_eq!(take_dirty(&mut app), [1], "the wheel");

    app.route_document_button(winit::event::ElementState::Pressed, None);
    app.route_document_button(winit::event::ElementState::Released, None);
    assert!(take_dirty(&mut app).is_empty(), "a click elsewhere");
}
