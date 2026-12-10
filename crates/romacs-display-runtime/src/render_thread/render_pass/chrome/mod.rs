//! Everything drawn *over* the composed editor picture, in window
//! coordinates, and the order it goes on in: child frames, then the
//! transient overlays (`transient_overlays`).
//!
//! Must not: decide *whether* the frame is drawn, acquire or present a
//! surface, or choose a composition strategy. This pass draws onto whatever
//! view it is handed.

pub(in crate::render_thread) mod transient_overlays;

use crate::render_thread::frame_windows::{GuiFrameNativeWindowState, GuiFrameRenderState};
use crate::render_thread::state::ChildFrameStyle;
use romacs_renderer_wgpu::WgpuRenderer;

#[allow(clippy::too_many_arguments)]
pub(super) fn render_frame_window_overlays(
    renderer: &mut WgpuRenderer,
    native: &GuiFrameNativeWindowState,
    render: &mut GuiFrameRenderState,
    surface_view: &wgpu::TextureView,
    frame: &romacs_display_protocol::frame_glyphs::FrameGlyphBuffer,
    cursor_visible: bool,
    child_frame_style: &ChildFrameStyle,
) -> Result<(), super::surface::FrameRenderFailure> {
    // Content overlays are the *editor's* picture — child frames — and belong
    // to `scene`, which is where they are drawn. They open this pass rather
    // than closing `scene` because both composition strategies call straight
    // from their glyph pass into this one; moving the call up to them is a
    // change to those two files.
    super::scene::render_frame_content_overlays(
        renderer,
        native.content_size(),
        render,
        surface_view,
        frame,
        cursor_visible,
        child_frame_style,
    )?;

    transient_overlays::draw_panels(
        renderer,
        render,
        surface_view,
        native.content_size().0,
        native.content_size().1,
    );
    Ok(())
}
