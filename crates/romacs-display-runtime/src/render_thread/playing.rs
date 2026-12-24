//! The films a window plays (`romacs_motion`): whether they move, and when
//! its next frame for them is due.
//!
//! The renderer draws them at the time given before a frame
//! ([`RenderApp::set_play_time`]) and says when a picture shown next changes
//! ([`RenderApp::note_play_change`]). Until then the window sleeps, and a frame
//! drawn for anything else shows them at its own time. Where they may not
//! move they show their stills and ask for nothing; what they would ask is
//! kept, so they go on at once when they may.

use romacs_display_protocol::frame_time::EventTime;
use romacs_renderer_wgpu::renderer::PlayTime;

use super::RenderApp;
use super::frame_sched::{FramePlan, NativeWindowId};
use super::motion_clock::Motion;

#[derive(Default)]
pub(crate) struct Playing {
    /// When a film the last frame drew changes: none if none does.
    change: Option<EventTime>,
    unfocused: bool,
    occluded: bool,
}

impl Playing {
    pub(super) fn focus(&mut self, focused: bool) { self.unfocused = !focused; }

    pub(super) fn occlude(&mut self, occluded: bool) { self.occluded = occluded; }

    /// Whether films move here, where the display ALLOWS it.
    fn moves(&self, allows: bool) -> bool { allows && !self.unfocused && !self.occluded }

    /// What they ask of the window's clock, where the display ALLOWS motion.
    pub(super) fn motion(&self, allows: bool) -> Motion {
        self.change.filter(|_| self.moves(allows)).map_or_else(Motion::default, Motion::changing)
    }
}

#[cfg(test)]
mod tests;

impl RenderApp {
    /// Have the frame PLAN draws in window ID show its films at its time.
    pub(super) fn set_play_time(&mut self, id: NativeWindowId, plan: &FramePlan) {
        let Some((renderer, window)) = self.renderer.as_mut().zip(self.frame_windows.get(id.0)) else { return };
        let (grid, at) = self.frame_coordinator.grid_at(id, plan.tick, Self::window_max_rate(window));
        let moving = window.render.compositor.films.moves(self.render_policy.plays_move());
        renderer.set_play_time(PlayTime { grid, at, moving });
    }

    /// Keep when the films that frame drew next change.
    pub(super) fn note_play_change(&mut self, id: NativeWindowId, plan: &FramePlan) {
        let Some((renderer, window)) = self.renderer.as_mut().zip(self.frame_windows.get_mut(id.0)) else { return };
        window.render.compositor.films.change = renderer.take_play_wait().map(|wait| plan.tick.frame_time.plus(wait));
    }
}
