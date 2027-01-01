//! Child-frame presentations owned by the compositor.

use romacs_display_protocol::frame_glyphs::FrameGlyphBuffer;
use crate::render_thread::frame_windows::GuiFrameRenderState;

impl GuiFrameRenderState {
    pub(in crate::render_thread) fn remove_child_frame(&mut self, frame_id: u64) -> bool {
        let removed_ids = self.compositor.child_frames.subtree_frame_ids(frame_id);
        for &id in &removed_ids { self.compositor.afterglow.forget(id); }
        let removed = self.compositor.child_frames.remove_frame(frame_id);
        tracing::info!(frame_id, removed, "child_frame_lifecycle: compositor_remove");
        if removed {
            self.note_child_scene_change();
            self.compositor
                .pending_child_frame_removals_to_present
                .push(frame_id);
        }
        if self
            .cursor
            .target_cloned()
            .is_some_and(|target| removed_ids.contains(&target.frame_id))
        {
            self.cursor.clear_target();
            self.input_method.clear();
            self.compositor.dirty = true;
            return true;
        }
        removed
    }

    /// The child frames shown changed without an ingest (a frame removed,
    /// motion turned off): bump the scene generation and draw again.
    pub(in crate::render_thread) fn note_child_scene_change(&mut self) {
        self.compositor.current_scene_generation =
            crate::render_thread::frame_state::next_scene_generation();
        self.compositor.dirty = true;
    }

    #[cfg(test)]
    pub(in crate::render_thread) fn child_presentation(&self, frame_id: u64) -> Option<u64> {
        self.compositor
            .child_frames
            .frames
            .get(&frame_id)
            .map(|entry| entry.frame.presentation_id.get())
            .filter(|presentation| *presentation != 0)
    }

    pub(in crate::render_thread) fn update_child_frame(&mut self, frame: FrameGlyphBuffer) -> bool {
        let changed = self.compositor.child_frames.update_frame(frame);
        if changed {
            self.compositor.dirty = true;
        }
        changed
    }
}
