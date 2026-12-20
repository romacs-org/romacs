use romacs_display_protocol::px;
use super::frame_windows::GuiFrameWindowState;
use super::{ImeCursorArea, RenderApp};
use crate::render_thread::cursor::CursorTarget;

impl RenderApp {
    pub(super) fn ime_cursor_area_for_window_target(
        window_state: &GuiFrameWindowState,
        target: &CursorTarget,
    ) -> ImeCursorArea {
        let render = &window_state.render;
        let (dx, dy) = render.compositor.child_frames.ime_offset(render.emacs_frame_id, target.frame_id);
        let x = render.input_method.painted_caret_x.unwrap_or(target.x + dx);
        let point = (x, target.y + dy);
        let (x, y) = render.surface_point_from_frame(point.0, point.1).unwrap_or(point);
        let scale = window_state.scale_factor();
        let position = |v| px::position((f64::from(v) * scale).round());
        let extent = |v| px::extent64((f64::from(v) * scale).max(1.0).round());
        ImeCursorArea {
            x: position(x),
            y: position(y),
            width: extent(target.cell),
            height: extent(target.height),
        }
    }
}

impl GuiFrameWindowState {
    pub(super) fn sync_ime_cursor_area(&mut self) {
        if (self.ime_enabled() || self.render.has_ime_preedit())
            && let Some(target) = self.render.cursor.target_cloned()
        {
            let area = RenderApp::ime_cursor_area_for_window_target(self, &target);
            self.update_ime_cursor_area(area);
        }
    }
}
