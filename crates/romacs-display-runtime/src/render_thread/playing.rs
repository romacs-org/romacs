//! What a window plays by itself, on its clock's grid: whether it moves, and
//! when the next frame for it is due. The renderer knows what that is: today
//! the films in its text (`romacs_motion`).
//!
//! The renderer draws it at the time given before a frame
//! ([`RenderApp::set_play_time`]) and says when what it drew next changes
//! ([`RenderApp::note_play_change`]). Until then the window sleeps, and a frame
//! drawn for anything else shows it at its own time. Where it may not move
//! its still shows and it asks for nothing; what it would ask is kept, so it
//! goes on at once when it may.

use romacs_display_protocol::frame_time::EventTime;
use romacs_motion::Change;
use romacs_renderer_wgpu::renderer::PlayTime;

use super::RenderApp;
use super::frame_sched::{FramePlan, NativeWindowId};
use super::motion_clock::Motion;

#[derive(Default)]
pub(crate) struct Playing {
    /// When what the last frame drew changes: none if nothing does.
    change: Option<Change<EventTime>>,
    unfocused: bool,
    occluded: bool,
}

impl Playing {
    pub(super) fn focus(&mut self, focused: bool) { self.unfocused = !focused; }

    pub(super) fn occlude(&mut self, occluded: bool) { self.occluded = occluded; }

    /// Whether it moves here, where the display ALLOWS it.
    fn moves(&self, allows: bool) -> bool { allows && !self.unfocused && !self.occluded }

    /// What it asks of the window's clock, where the display ALLOWS motion.
    pub(super) fn motion(&self, allows: bool) -> Motion {
        self.change.filter(|_| self.moves(allows)).map_or_else(Motion::default, Motion::changing)
    }
}

#[cfg(test)]
mod tests;

impl RenderApp {
    /// Have the frame PLAN draws in window ID show what plays at its time.
    pub(super) fn set_play_time(&mut self, id: NativeWindowId, plan: &FramePlan) {
        let Some((renderer, window)) = self.renderer.as_mut().zip(self.frame_windows.get(id.0)) else { return };
        let (grid, at) = self.frame_coordinator.grid_at(id, plan.tick, Self::window_max_rate(window));
        let moving = window.render.compositor.playing.moves(self.render_policy.plays_move());
        renderer.set_play_time(PlayTime { grid, at, moving });
    }

    /// Keep when what that frame drew next changes.
    pub(super) fn note_play_change(&mut self, id: NativeWindowId, plan: &FramePlan) {
        let Some((renderer, window)) = self.renderer.as_mut().zip(self.frame_windows.get_mut(id.0)) else { return };
        window.render.compositor.playing.change = renderer.take_play_wait().map(|change| change.map(|wait| plan.tick.frame_time.plus(wait)));
    }
}
