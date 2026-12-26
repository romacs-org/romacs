//! Native models on the render thread (design §4–§6): the glue between the
//! renderer-independent [`ModelStore`], the renderer that implements its GPU
//! host, the frame loop and the ordered input channel.
//!
//! The store survives renderer loss. Every event it produces goes out on
//! the channel keys and mouse events use, after the state change it
//! reports, in order behind the surface pointer events before it and
//! never waiting on a full queue (`send_in_order`).

use std::collections::HashSet;
use std::time::Instant;

use romacs_display_protocol::frame_time::EventTime;

use romacs_renderer_wgpu::WgpuRenderer;
use romacs_renderer_wgpu::model::store::{ModelGpuHost, ModelStore};
use romacs_renderer_wgpu::shader_surface_cache::ShaderRate;

use super::RenderApp;
use super::frame_windows::GuiFrameWindowState;

/// The models a picture holds, each with the snapshot its pixels show.
pub(super) type ModelPicture =
    std::collections::BTreeMap<u32, romacs_renderer_wgpu::model::store::Snapshot>;

/// The models among the composited surfaces `drawn`, each at the snapshot
/// `current` says its texture shows (other surfaces are not models).
pub(super) fn picture_of(drawn: Option<HashSet<u32>>, current: &ModelPicture) -> ModelPicture {
    drawn
        .unwrap_or_default()
        .into_iter()
        .filter_map(|id| Some((id, *current.get(&id)?)))
        .collect()
}

/// The rate at which WINDOW needs frames for its models: its display's, while
/// its last picture holds one that has changed since. Nothing once a redraw
/// is ASKED: every draw takes all models as they are by then, and a deadline
/// beside it would wake the loop for a window the platform draws no more.
pub(super) fn frame_rate(models: &ModelStore, window: &GuiFrameWindowState, asked: bool) -> Option<ShaderRate> {
    (!asked && models.outdates(&window.render.compositor.shown_models)).then_some(ShaderRate::Display)
}

/// RENDERER as the store's GPU, borrowed apart from the store.
fn host(renderer: &mut Option<WgpuRenderer>) -> Option<&mut dyn ModelGpuHost> {
    renderer.as_mut().map(|renderer| renderer as &mut dyn ModelGpuHost)
}

impl RenderApp {
    /// Send every pending model event to the evaluator, in order.
    pub(super) fn flush_model_events(&mut self) {
        let events: Vec<_> = self.models.take_events().into_iter()
            .map(|(id, event)| self.comms.prepared_input(crate::thread_comm::InputEvent::Model { id, event }))
            .collect();
        self.send_in_order(events);
    }

    /// Finished loads, uploads a renderer lacks, wheel deadlines and picks,
    /// as of the loop's wake `now`. Runs on every loop wake, so an idle
    /// editor still completes a load and delivers a pick with no further
    /// input.
    pub(super) fn service_models(&mut self, now: EventTime) {
        // An empty store may still owe a load result (a model freed while
        // loading): drain it, or the loop polls for it forever.
        if self.models.is_empty() && !self.models.has_pending_loads() {
            return;
        }
        self.models.poll_loads(host(&mut self.renderer));
        if let Some(host) = host(&mut self.renderer) {
            self.models.upload_pending(host);
        }
        self.models.tick(now.into_instant(), host(&mut self.renderer));
        self.flush_model_events();
    }

    /// Before a frame composites: follow the device scale, then draw every
    /// dirty model into its texture.
    pub(super) fn render_dirty_models(&mut self) {
        if self.models.is_empty() {
            return;
        }
        let scale = self.frame_windows.max_scale();
        if let Some(host) = host(&mut self.renderer) {
            if scale > 0.0 {
                self.models.set_scale(scale, host);
            }
            self.models.render_dirty(host);
        }
        self.flush_model_events();
    }

    /// What every model's texture shows now: taken once a frame has drawn
    /// its dirty models and before it composites them.
    pub(super) fn model_picture(&self) -> ModelPicture {
        self.models.rendered_snapshots()
    }

    /// Top-level window `emacs_frame_id` presented a frame whose whole
    /// picture (root and child frames, fresh or retained) holds `picture`.
    pub(super) fn note_models_presented(&mut self, emacs_frame_id: u64, picture: ModelPicture) {
        if !self.models.is_empty() {
            self.models.presented(emacs_frame_id, &picture);
        }
        if let Some(window) = self.frame_windows.get_mut(emacs_frame_id) {
            window.render.compositor.shown_models = picture;
        }
        self.flush_model_events();
    }

    /// Window `emacs_frame_id` is gone, or showed nothing in its last
    /// attempt: it shows no model. Runs on an empty store too, so a hidden
    /// mark set while no model existed does not outlive the window.
    pub(super) fn note_models_window_gone(&mut self, emacs_frame_id: u64) {
        self.models.window_gone(emacs_frame_id);
        self.flush_model_events();
    }

    /// Window `emacs_frame_id` was deleted: it shows no model, and its
    /// wheel fraction is gone.
    pub(super) fn note_models_window_destroyed(&mut self, emacs_frame_id: u64) {
        self.models.window_gone(emacs_frame_id);
        self.model_wheel.reset();
        self.flush_model_events();
    }

    /// Window `emacs_frame_id` is hidden, iconified or occluded: it leaves
    /// now (its capture ends) and stays out until shown and presented.
    pub(super) fn note_models_window_hidden(&mut self, emacs_frame_id: u64) {
        self.models.window_hidden(emacs_frame_id);
        // A wheel fraction left over a model in a window that stopped
        // showing does not carry into a gesture after it returns, even
        // without a leave or focus event (SOL-REVIEW-3 SHOULD 2).
        self.model_wheel.reset();
        self.flush_model_events();
    }

    /// Window `emacs_frame_id` is shown again: its next presentation
    /// rejoins the showing sets.
    pub(super) fn note_models_window_shown(&mut self, emacs_frame_id: u64) {
        self.models.window_shown(emacs_frame_id);
    }

    /// The renderer went away (device loss or teardown). The invalidation
    /// (a settling `View`, then `Readiness{current: nil}`) goes out on the
    /// ordered input channel now, ahead of any later key.
    pub(super) fn note_models_renderer_lost(&mut self) {
        self.comms.tell(crate::thread_comm::Fact::ModelRenderer { live: false });
        self.models.renderer_lost();
        self.flush_model_events();
    }

    /// A renderer is live: publish it and upload what it lacks.
    pub(super) fn note_models_renderer_ready(&mut self) {
        self.comms.tell(crate::thread_comm::Fact::ModelRenderer { live: true });
        self.service_models(romacs_display_protocol::frame_time::observe_platform_now());
    }

    /// The next instant the loop must wake for model work.
    pub(super) fn model_deadline(&self, now: Instant) -> Option<Instant> {
        self.models.next_deadline(now)
    }

    pub(super) fn handle_model_create(
        &mut self,
        id: u32,
        meshes: Vec<romacs_display_protocol::model::ModelMeshSpec>,
        view: romacs_display_protocol::model::ModelView,
        background: [f32; 4],
        logical: (u32, u32),
    ) {
        self.models.create(id, meshes, view, background, logical);
        self.flush_model_events();
    }

    pub(super) fn handle_model_update(
        &mut self,
        id: u32,
        req: u64,
        change: romacs_display_protocol::model::ModelChange,
    ) {
        self.models.update(id, req, change, host(&mut self.renderer));
        self.flush_model_events();
    }

    /// Free model `id`; nothing when no model has that id.
    pub(super) fn handle_model_free(&mut self, id: u32) {
        self.models.free(id, host(&mut self.renderer));
    }
}

#[cfg(test)]
mod tests;
