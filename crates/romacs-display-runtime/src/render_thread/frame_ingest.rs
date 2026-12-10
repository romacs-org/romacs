//! Frame ingestion and cursor target extraction.

use super::RenderApp;
use super::frame_windows::{
    GuiFrameRenderState, newly_active_presentation,
};
use crate::render_thread::cursor::CursorTarget;

struct CursorSyncOutcome {
    target: CursorTarget,
}

impl RenderApp {
    pub(super) fn ingest_paint(&mut self, scene: crate::thread_comm::PaintScene) {
        let crate::thread_comm::PaintScene { root: mut frame, children, text_animations, input } = scene;
        if self.frame_windows.primary_window().and_then(|window| window.lifecycle.native())
            .is_some_and(|native| !native.composites_alpha())
        {
            frame.background_alpha = 1.0;
        }
        let current = self.frame_windows.primary_window().and_then(|window| {
            window.render.compositor.current_frame.as_ref()
        });
        if crate::paint_host::validate_frame(&frame).is_err()
            || crate::paint_host::validate_children(&frame, &children).is_err()
            || current.is_some_and(|current| {
                current.presentation_id.get() >= frame.presentation_id.get()
            })
        {
            return;
        }
        // Seam P already owns its font projection: no matrix materialization
        // or Lisp is needed for this full paint.
        super::frame_stats::note_scene_commit(
            romacs_display_protocol::frame_time::observe_platform_now(),
        );
        // The frame names the animations drawn over it: the last frame's
        // are gone with it.
        if let Some(window) = self.frame_windows.primary_window_mut() {
            window.render.compositor.text_animations.replace(text_animations);
        }
        self.ingest_primary_paint(frame);
        // The scene's children replace the last scene's: one gone is removed.
        let shown: Vec<u64> = children.iter().map(|c| c.frame_placement.frame().get()).collect();
        for gone in std::mem::take(&mut self.scene_children) {
            if !shown.contains(&gone) {
                self.remove_child_frame(gone);
            }
        }
        for child in children {
            // A child removed by an earlier scene is marked hidden; this
            // scene shows it again.
            self.frame_windows.show_child_frame_in_top_level_windows(child.frame_placement.frame().get());
            self.update_primary_child(child);
        }
        self.scene_children = shown;
        // A key's effect stays in every newer scene until one draws.
        let carried = matches!(self.scene, super::state::SceneDraw::Arrived { input: true });
        self.scene = super::state::SceneDraw::Arrived { input: input || carried };
    }

    fn ingest_primary_paint(&mut self, frame: romacs_display_protocol::frame_glyphs::FrameGlyphBuffer) {
        let frame_id = frame.frame_placement.frame();
        let face_transition = self.face_transition_duration();
        if let Some(primary_frame) = self
            .frame_windows
            .primary_window_mut()
            .map(|ws| &mut ws.render)
        {
            let now = romacs_display_protocol::frame_time::observe_platform_now().into_instant();
            primary_frame.compositor.face_transitions.observe(&frame, now, face_transition);
            let presentation = Self::ingest_top_level_render_frame(primary_frame, frame);
            if let Some(activated) = presentation {
                self.comms.send_input(
                    crate::thread_comm::InputEvent::PresentationActivated {
                        presentation: activated.get(),
                        emacs_frame_id: frame_id.get(),
                    },
                );
            }
        }
    }

    /// How long text that changes face takes to settle: None where motion
    /// is reduced or the renderer draws no dynamic effects (unless
    /// ROMACS_LAYER_ANIMATION forces them, as for layers).
    fn face_transition_duration(&self) -> Option<std::time::Duration> {
        let motion = &self.render_policy.effective_visual_config().motion;
        let dynamic = self.render_policy.allows_dynamic_effects() || forced_layer_animation();
        (dynamic && !motion.reduced)
            .then(|| std::time::Duration::from_millis(u64::from(motion.face_transition_ms)))
    }

    /// Install or update FRAME, a child of the primary frame, in the
    /// primary window: its open, resize and drift animations, and the
    /// presentation events its activation or discard owes the producer.
    fn update_primary_child(&mut self, frame: romacs_display_protocol::frame_glyphs::FrameGlyphBuffer) {
        let frame_id = frame.frame_placement.frame();
        if let Some(ws) = self.frame_windows.primary_window_mut() {
            let old_presentation = ws
                .render
                .compositor
                .child_frames
                .frames
                .get(&frame_id.get())
                .map(|entry| entry.frame.presentation_id);
            let new_presentation = frame.presentation_id;
            if ws.render.update_child_frame(frame)
                && let Some(activated) =
                    newly_active_presentation(old_presentation, new_presentation)
            {
                self.comms.send_input(
                    crate::thread_comm::InputEvent::PresentationActivated {
                        presentation: activated.get(),
                        emacs_frame_id: frame_id.get(),
                    },
                );
            }
        }
    }

    fn ingest_top_level_render_frame(
        render: &mut GuiFrameRenderState,
        frame: romacs_display_protocol::frame_glyphs::FrameGlyphBuffer,
    ) -> Option<romacs_display_protocol::PresentationId> {
        let presentation = render.set_current_frame(Some(frame));
        Self::sync_render_cursor(render);
        render.mark_dirty();
        presentation
    }

    fn sync_render_cursor(render: &mut GuiFrameRenderState) -> Option<CursorSyncOutcome> {
        let mut active_cursor = render.compositor.current_frame.as_ref().and_then(|frame| {
            crate::render_thread::frame_windows::GuiFrameWindowManager::cursor_target_for_frame(
                render.emacs_frame_id,
                frame,
            )
        });

        if active_cursor.is_none() {
            for entry in render.compositor.child_frames.frames.values() {
                if let Some(cursor) = entry.frame.active_cursor() {
                    active_cursor = Some(CursorTarget::new(
                        cursor.window_id.get(),
                        cursor.rect(),
                        entry.frame_id,
                    ));
                    break;
                }
            }
        }

        if let Some(new_target) = active_cursor {
            if render.cursor.set_target(new_target.clone()) {
                render.mark_dirty();
            }
            Some(CursorSyncOutcome { target: new_target })
        } else if Self::cursor_blinked_off(render) {
            // The cursor's paint is off; its target stays the IME's anchor.
            None
        } else {
            render.cursor.clear_target();
            render.clear_ime_preedit();
            None
        }
    }

    /// RENDER's frame has its active cursor blinked off, not gone: IME
    /// state stands (`FrameGlyphBuffer::cursor_blinked_off`).
    pub(super) fn cursor_blinked_off(render: &GuiFrameRenderState) -> bool {
        render.compositor.current_frame.as_ref().is_some_and(|frame| frame.cursor_blinked_off)
    }

    /// Tick the child frames' liveness counter and resync the primary frame's cursor
    /// and IME anchor, once per loop wake. Frames arrive through
    /// [`Self::ingest_paint`].
    pub(super) fn refresh_frame_state(&mut self) {
        self.frame_windows.tick_top_level_child_frames();
        if let Some(primary_frame) = self
            .frame_windows
            .primary_window_mut()
            .map(|ws| &mut ws.render)
        {
            let cursor_sync = Self::sync_render_cursor(primary_frame);
            let blinked_off = Self::cursor_blinked_off(primary_frame);
            if let Some(cursor_sync) = cursor_sync {
                self.update_ime_cursor_area_if_needed(&cursor_sync.target);
            } else if !blinked_off {
                if let Some(window_state) = self.frame_windows.primary_window_mut() {
                    window_state.reset_ime_cursor_area()
                };
                if let Some(ws) = self.frame_windows.primary_window_mut() {
                    ws.render.clear_ime_preedit()
                };
            }
        }
    }
}

/// Whether ROMACS_LAYER_ANIMATION is 1 or more: motion on a renderer that
/// would otherwise draw none (a software adapter, a headless harness).
fn forced_layer_animation() -> bool {
    static FORCED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *FORCED.get_or_init(|| {
        std::env::var("ROMACS_LAYER_ANIMATION").ok().and_then(|v| v.parse::<f32>().ok()).is_some_and(|n| n >= 1.0)
    })
}
