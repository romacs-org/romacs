use super::RenderApp;
use super::frame_sched::{FrameCoordinator, NativeWindowId, PacingAction};
use super::frame_windows::{FrameLifecycle, enable_text_input};
use super::gpu_startup::{GpuStartup, PendingGpu};
use super::state::RenderGpuContext;
use romacs_display_protocol::frame_time::EventTime;
use romacs_renderer_wgpu::shader_surface_cache::ShaderRate;
use std::num::NonZeroU16;
use std::sync::Arc;
use winit::event_loop::{ActiveEventLoop, ControlFlow};
use winit::window::Window;

/// All top-level windows use the platform's identity and editor pixel policy.
pub(super) fn create_native_window(
    pixels: super::PixelPolicy,
    event_loop: &dyn ActiveEventLoop,
    title: &str,
    (width, height): (u32, u32),
    maximized: bool,
) -> Result<Arc<dyn Window>, String> {
    let attrs = winit::window::WindowAttributes::default()
        .with_title(title)
        .with_surface_size(pixels.window_size(width, height))
        .with_maximized(maximized)
        .with_transparent(super::frame_windows::SHOWS_BEHIND);
    let attrs = crate::window_identity::apply_platform_window_identity(attrs, event_loop);
    event_loop.create_window(attrs).map(Arc::from).map_err(|error| error.to_string())
}

impl RenderApp {
    /// Log the primary window's state the first time surfaces may be made.
    fn note_first_resume(&mut self) {
        if self.lifecycle_flags.resumed_seen {
            return;
        }
        let primary = self.frame_windows.primary_window();
        let (width, height) = primary.map_or((0, 0), super::frame_windows::GuiFrameWindowState::native_size);
        tracing::info!(
            "Render thread resumed: primary_window_exists={} size={}x{} title={:?}",
            primary.and_then(|ws| ws.window()).is_some(),
            width,
            height,
            primary.and_then(|primary| primary.lifecycle.pending_title())
        );
        self.lifecycle_flags.resumed_seen = true;
    }

    pub(super) fn handle_resumed(&mut self, event_loop: &dyn ActiveEventLoop) {
        self.note_first_resume();
        // Once the GPU is up, `realize_pending` creates any new primary on it.
        if self.gpu.is_some() || self.gpu_startup.is_some() {
            return;
        }
        let Some(primary) = self.frame_windows.primary_window_mut() else { return };
        let FrameLifecycle::Pending { width, height, scale_factor, title } = &mut primary.lifecycle else { return };
        tracing::info!("Render thread creating primary window: emacs_pixels={width}x{height} title={title:?}");
        let window = match create_native_window(
            self.comms.pixel_policy, event_loop, title, (*width, *height), self.comms.maximize_primary,
        ) {
            Ok(window) => window,
            Err(error) => {
                tracing::error!("Failed to create window: {error:?}");
                self.startup_error = Some(error);
                return;
            }
        };
        enable_text_input(window.as_ref());
        if self.clipboard.is_err() {
            self.clipboard = crate::clipboard::ClipboardService::for_display(
                event_loop.owned_display_handle(), self.comms.facts_tx.clone(),
            );
            if let Err(err) = &self.clipboard {
                tracing::error!("Failed to initialize clipboard service: {err}");
            }
        }

        let raw = window.scale_factor();
        *scale_factor = self.comms.pixel_policy.effective_scale(raw);
        tracing::info!("Display scale factor: raw={raw} effective={scale_factor}");
        let phys = window.surface_size();
        *width = phys.width;
        *height = phys.height;
        tracing::info!("Render thread: window created (physical {width}x{height})");
        self.start_primary_gpu(event_loop, &window, phys);
    }

    fn start_primary_gpu(
        &mut self,
        event_loop: &dyn ActiveEventLoop,
        window: &Arc<dyn Window>,
        phys: winit::dpi::PhysicalSize<u32>,
    ) {
        let descriptor = crate::wgpu_instance_descriptor_with_display(event_loop.owned_display_handle());
        let proxy = event_loop.create_proxy();
        match PendingGpu::start(Arc::clone(window), descriptor, proxy, &mut self.gpu_workers) {
            Ok(pending) => {
                self.gpu_startup = Some(pending.into());
                self.observe_pending_content(phys);
            }
            Err(error) => self.startup_error = Some(error),
        }
        if let Some(primary) = self.frame_windows.primary_window() {
            primary.replay_pending_native_state(self.comms.pixel_policy, window.as_ref());
        }
        #[cfg(target_os = "macos")]
        self.apply_option_key_policy(window.as_ref());
        self.window_icon.apply(window.as_ref(), &event_loop.owned_display_handle());
    }

    /// The loop wake's work for the surfaces other threads feed: models,
    /// documents and the browser's frames; then a frame for each window
    /// showing a surface they wrote.
    pub(super) fn service_surfaces(&mut self, now: romacs_display_protocol::frame_time::EventTime) {
        self.service_models(now);
        self.serve_documents(now);
        self.service_external_frames();
        self.redraw_written_surfaces(None);
    }

    /// Mark dirty and redraw each top-level window whose last picture
    /// showed a surface installed, written or freed since the last call;
    /// the rest keep their scene and their retained raster. So does the one
    /// DRAWING now, whose frame shows them already. A document that scrolls is
    /// on the clock of its windows. The frame is the scheduler's, under
    /// `DemandReason::ExternalSurface`, declared before the redraw is asked.
    pub(super) fn redraw_written_surfaces(&mut self, drawing: Option<u64>) {
        use super::frame_sched::{Cadence, DemandReason, FrameDemand, Invalidation};
        let Some(renderer) = self.renderer.as_mut() else { return };
        let written = &renderer.take_written_surfaces() - &self.documents.gliding();
        if written.is_empty() {
            return;
        }
        let now = romacs_display_protocol::frame_time::observe_platform_now();
        let demand = FrameDemand {
            invalidation: Invalidation::Repaint,
            cadence: Cadence::NextPresentation,
            reason: DemandReason::ExternalSurface,
        };
        for (key, window) in &mut self.frame_windows.windows {
            if drawing == Some(window.render.emacs_frame_id) || !window.render.compositor.shows_any(&written) { continue; }
            window.render.mark_dirty();
            // Nothing for one asked already. A covered one draws once shown.
            if self.frame_coordinator.submit_demand(key.native_id(), demand, now) == PacingAction::RequestRedraw {
                window.request_redraw();
            }
        }
    }

    pub(super) fn handle_about_to_wait(&mut self, event_loop: &dyn ActiveEventLoop) {
        // One observation for the whole pass. Everything this pass ages,
        // schedules or services is dated to the same instant, so two windows
        // cannot disagree about what time it is and a deadline cannot be
        // serviced against a clock read taken after the work it gates.
        let now = romacs_display_protocol::frame_time::observe_platform_now();
        super::frame_stats::count(&super::frame_stats::EVENT_LOOP_WAKEUPS);
        if !self.lifecycle_flags.about_to_wait_seen {
            tracing::info!(
                "Render thread entered about_to_wait: primary_window_exists={} frame_windows={}",
                self.frame_windows
                    .primary_window()
                    .and_then(|ws| ws.window())
                    .is_some(),
                self.frame_windows.count()
            );
            self.lifecycle_flags.about_to_wait_seen = true;
        }
        if self.lifecycle_flags.is_shutting_down() || (self.gpu.is_none() && self.process_startup_commands()) {
            self.exit_render_loop(event_loop);
            return;
        }
        if !self.poll_gpu_startup(event_loop) || !self.recover_gpu_if_needed(event_loop, now) {
            return;
        }
        // A newly seen validation error may have spoiled a frame: draw
        // every window again from its kept CPU frame.
        if self.device_lost.take_repaint() {
            self.frame_windows.mark_top_level_dirty();
            self.frame_windows
                .for_each_top_level_window(super::frame_windows::GuiFrameWindowState::request_redraw);
        }
        if self.gpu.is_none() {
            if self.process_startup_commands() {
                self.exit_render_loop(event_loop);
                return;
            }
            event_loop.set_control_flow(self.startup_control_flow());
            return;
        }
        self.service_surfaces(now);
        self.complete_pending_scale_changes();
        self.presentation_observer.dispatch_pending();
        if self.process_commands_with_waker(Some(&event_loop.create_proxy())) {
            self.exit_render_loop(event_loop);
            return;
        }
        self.realize_pending(event_loop);
        self.frame_windows.settle_ready();
        self.refresh_frame_state();

        // Frame ingestion is the ownership edge for image textures. Publish
        // the newest accepted/queued presentation fence before decode uploads,
        // explicit retirements, or LRU pressure may physically release them.
        self.synchronize_image_residency();
        self.evict_images();
        self.update_overlay_motion(now);

        self.schedule_frames(event_loop, now);
    }

    fn exit_render_loop(&mut self, event_loop: &dyn ActiveEventLoop) {
        self.handle_exiting();
        event_loop.exit();
    }

    /// False if startup failed or the evaluator shut down, and this pass
    /// must stop. A pending result
    /// still lets the loop service CPU commands.
    fn poll_gpu_startup(&mut self, event_loop: &dyn ActiveEventLoop) -> bool {
        if let Some(GpuStartup { pending, input }) = self.gpu_startup.take() {
            match pending.poll(&event_loop.create_proxy(), &mut self.gpu_workers) {
                Ok(super::gpu_startup::GpuPoll::Pending(pending)) => {
                    self.gpu_startup = Some(GpuStartup { pending, input });
                }
                Ok(super::gpu_startup::GpuPoll::Ready(prepared)) => {
                    let (window, focused) = (prepared.window.id(), prepared.window.has_focus());
                    self.install_wgpu(prepared);
                    // Before the loop dispatches anything newer.
                    if self.finish_startup(window, focused, input, Some(&event_loop.create_proxy())) {
                        self.exit_render_loop(event_loop);
                        return false;
                    }
                }
                Err(error) => {
                    self.startup_error = Some(error);
                    if !self.comms.keep_alive_without_frames {
                        event_loop.exit();
                    }
                    return false;
                }
            }
        }
        true
    }

    /// Suspend frame work during retry backoff or a failed recovery.
    fn recover_gpu_if_needed(&mut self, event_loop: &dyn ActiveEventLoop, now: EventTime) -> bool {
        // Device-loss recovery (user shader hang → TDR):
        // latched by the wgpu device-lost callback, by a streak of
        // consecutive surface-Lost acquisitions, or by the debug simulation
        // command. Rebuild the whole GPU stack before doing anything else
        // with it.
        if let Some(at) = self.device_lost.retry_wait(now) {
            event_loop.set_control_flow(ControlFlow::WaitUntil(at.into_instant()));
            return false;
        }
        if self.device_lost.take() {
            if self.process_startup_commands() {
                self.exit_render_loop(event_loop);
                return false;
            }
            let recovered = self.recover_from_device_loss(event_loop);
            // A rebuild can take a while: observe again.
            let now = romacs_display_protocol::frame_time::observe_platform_now();
            if self.device_lost.record_recovery(recovered, now) {
                tracing::error!(
                    "GPU device unrecoverable: {} rebuilds in a row failed",
                    super::device_loss::MAX_FAILED_RECOVERIES
                );
                self.lifecycle_flags
                    .request_shutdown(super::state::RenderShutdownReason::GpuLost);
                self.exit_render_loop(event_loop);
                return false;
            }
            if !recovered {
                // Retry in a second even if nothing else wakes the loop;
                // retry_wait holds earlier wakes off.
                event_loop.set_control_flow(ControlFlow::WaitUntil(
                    now.plus(std::time::Duration::from_secs(1)).into_instant(),
                ));
                return false;
            }
        }
        true
    }

    fn schedule_frames(&mut self, event_loop: &dyn ActiveEventLoop, now: EventTime) {
        // Stage 2 of the frame scheduling plan: legacy activity latches are
        // reconciled into the persistent frame coordinator, which owns
        // one-shot redraw requests (coalesced per window) and the loop's
        // wake deadline. Continuous activity is paced at the estimated
        // display cadence instead of a 4 ms poll; new-content demand fires
        // immediately on its first frame after idle.
        self.draw_fresh_scene(now);
        self.declare_frame_demands(now);
        // Service the schedule before arming the wait. A deadline that has
        // come due is work, not a timeout: GNU's timer_check runs every ripe
        // timer and only then yields the pselect wait
        // (keyboard.c:4911-4945 -> process.c:5490). Demands whose producer
        // does not re-declare them every pass -- the bounded Expose retry
        // finish_frame arms after a present produces nothing -- have no other
        // path from deadline to frame, and arming an elapsed WaitUntil returns
        // immediately, so the loop would spin at zero wait forever.
        let service = self.frame_coordinator.service_deadlines(now);
        for id in &service.redraw {
            super::frame_stats::count(&super::frame_stats::DEADLINE_SERVICED_REDRAWS);
            if let Some(window_state) = self.frame_windows.get(id.0) {
                window_state.request_redraw();
            }
        }
        match self.next_wake_deadline(service.wake, now) {
            Some(deadline) => event_loop.set_control_flow(ControlFlow::WaitUntil(deadline)),
            None => event_loop.set_control_flow(ControlFlow::Wait),
        }
    }

    fn next_wake_deadline(
        &mut self,
        wake: super::frame_sched::LoopWake,
        now: EventTime,
    ) -> Option<std::time::Instant> {
        let frame = match wake {
            super::frame_sched::LoopWake::At(at) => Some(at.instant()),
            super::frame_sched::LoopWake::Idle => None,
        };
        let instant = now.into_instant();
        [
            frame,
            // Foreign Wayland feedback can arrive without a winit event.
            // Poll for receipts without manufacturing a redraw.
            self.presentation_observer.dispatch_deadline(now).map(EventTime::into_instant),
            self.model_deadline(instant),
            self.documents_deadline(now),
            self.surface_pointers.deadline().map(EventTime::into_instant),
            self.busy_toast_deadline().map(EventTime::into_instant),
            // Last, so the line counts this pass's requests.
            self.stats_lines.service(now).map(EventTime::into_instant),
        ]
        .into_iter()
        .flatten()
        .min()
    }

    /// Draw a scene the evaluator just sent, now. The platform holds a redraw
    /// until the last frame's callback. A commit before the compositor's
    /// next frame can replace the queued image. A key's scene draws when the surface
    /// replaces queued images; any other, with the display's slot spent,
    /// takes the platform's pace (`FrameCoordinator::scene_slot_open`). A
    /// redraw already asked for still brings its tick, which this draw has
    /// served (`FrameCoordinator::tick_served_ahead`).
    fn draw_fresh_scene(&mut self, now: EventTime) {
        let mut arrived = self.frame_windows.windows.values()
            .filter(|ws| matches!(ws.scene, super::state::SceneDraw::Arrived { .. }))
            .map(|ws| ws.render.emacs_frame_id);
        let Some(first) = arrived.next() else { return };
        // No allocation when only one root has changed.
        let others: Vec<_> = arrived.collect();
        self.draw_arrival(first, now);
        for id in others { self.draw_arrival(id, now); }
    }

    fn draw_arrival(&mut self, frame: u64, now: EventTime) {
        use super::frame_sched::{Cadence, DemandReason, FrameDemand, Invalidation, NativeWindowId, SceneArrival};
        use super::state::SceneDraw;
        let Some(window_state) = self.frame_windows.get_mut(frame) else { return };
        let SceneDraw::Arrived { input } = window_state.scene else { return };
        let Some(window_id) = window_state.window().map(|window| window.id()) else {
            return;
        };
        let replaces_queued = window_state.lifecycle.native()
            .is_some_and(super::frame_windows::GuiFrameNativeWindowState::replaces_queued_images);
        let id = NativeWindowId(frame);
        if !self.frame_coordinator.scene_slot_open(id, now, SceneArrival { input, replaces_queued }) {
            window_state.scene = SceneDraw::Waiting;
            window_state.request_redraw();
            return;
        }
        let requested = self.frame_coordinator.request_pending(id);
        self.frame_coordinator.submit_demand(
            id,
            FrameDemand {
                invalidation: Invalidation::Repaint,
                cadence: Cadence::NextPresentation,
                reason: DemandReason::Redisplay,
            },
            now,
        );
        self.draw_window(window_id);
        if requested && self.frame_windows.get(frame).is_some_and(|ws| ws.scene == SceneDraw::Drawn) {
            self.frame_coordinator.tick_served_ahead(id);
        }
    }

    fn declare_frame_demands(&mut self, now: EventTime) {
        let shader = self
            .renderer
            .as_ref()
            .and_then(romacs_renderer_wgpu::WgpuRenderer::shader_surface_demand);
        self.frame_coordinator
            .prune_windows(|id| self.frame_windows.contains_native_id(id));

        let plays_move = self.render_policy.plays_move();
        let gliding = self.documents.gliding();
        for (key, window) in &mut self.frame_windows.windows {
            let id = key.native_id();
            if window.window().is_none() {
                // No outstanding request or deadline may survive to activation.
                self.frame_coordinator.remove_window(id);
                continue;
            }
            // A model that changed leaves any animation cap intact.
            let asked = self.frame_coordinator.request_pending(id);
            let surfaces = shader.or_else(|| super::models::frame_rate(&self.models, window, asked));
            let action = reconcile_window_demands(
                &mut self.frame_coordinator,
                id,
                now,
                window.has_presentable_dirty_content(),
                surfaces,
                || Self::window_max_rate(window),
            );
            let motion = window.render.motion(plays_move, &gliding);
            let holds = window.lifecycle.native().is_some_and(|native| native.holds_redraws);
            let paced = self.frame_coordinator.pace_motion(id, motion, holds, || Self::window_max_rate(window), now);
            if [action, paced].contains(&PacingAction::RequestRedraw) {
                window.request_redraw();
            }
        }
    }

    /// Convert a monitor-reported refresh rate into the scheduler's display
    /// limit. A real, low refresh rate is preserved: the limit must never make
    /// an effect run faster than the display can present. Missing or zero
    /// reports fall back to 60 Hz, and implausibly high reports are bounded.
    pub(super) fn display_rate_limit(refresh_rate_millihertz: Option<u32>) -> std::num::NonZeroU16 {
        let hz = refresh_rate_millihertz
            .filter(|millihertz| *millihertz != 0)
            .map_or(60, |millihertz| {
                (u64::from(millihertz) / 1_000)
                    .clamp(1, 240)
                    .try_into()
                    .expect("the display-rate bound fits u16")
            });
        std::num::NonZeroU16::new(hz).expect("the display-rate limit is non-zero")
    }

    /// Estimated maximum presentation cadence for a window, derived from the
    /// current monitor and defaulting to 60 Hz when it is unavailable.
    pub(super) fn window_max_rate(
        window_state: &super::frame_windows::GuiFrameWindowState,
    ) -> std::num::NonZeroU16 {
        let reported_millihertz = window_state
            .window()
            .and_then(|window| window.current_monitor())
            .and_then(|monitor| monitor.current_video_mode())
            .and_then(|mode| mode.refresh_rate_millihertz().map(std::num::NonZero::get));
        Self::display_rate_limit(reported_millihertz)
    }

    pub(super) fn observe_pending_content(&mut self, surface: winit::dpi::PhysicalSize<u32>) {
        if let Some(startup) = &self.gpu_startup {
            let window = startup.pending.window();
            let (width, height) = super::state::emacs_pixels_from_window_size(
                surface.width,
                surface.height,
                self.comms.pixel_policy.effective_scale(window.scale_factor()),
            );
            self.pending_content_size.observe_content(width, height);
        }
    }

    pub(super) fn cancel_gpu_startup(&mut self) {
        if let Some(pending) = self.gpu_startup.take() {
            // While a native window exists these fields track its observed
            // surface. A new creation consumes editor dimensions instead;
            // restore the last usable observation before dropping the window
            // so retries add the next safe area only once. The native window
            // may already be destroyed; do not query its size during teardown.
            if let Some(primary) = self.frame_windows.primary_window_mut()
                && let FrameLifecycle::Pending { width, height, .. } = &mut primary.lifecycle
            {
                *width = self.pending_content_size.width;
                *height = self.pending_content_size.height;
            }
            // The run reports its GPU startup as cancelled.  Only the reply
            // is dropped: the worker's thread stays in `gpu_workers`, joined
            // when the app ends, never left inside a driver at exit.
            self.gpu_startup_cancelled
                .store(true, std::sync::atomic::Ordering::Relaxed);
            drop(pending);
        }
    }

    pub(super) fn handle_exiting(&mut self) {
        // Release pending native surfaces before any display teardown. Workers
        // retain only GPU objects; wgpu-core owns the descriptor's independent
        // OwnedDisplayHandle until its backend instances have been destroyed.
        self.cancel_gpu_startup();
        self.gpu_workers.join_all();
        self.startup_commands.clear();
        // Explicitly drop wgpu resources while the Wayland connection is still alive.
        // Without this, RenderApp's implicit drop happens AFTER the event loop's
        // Wayland display is torn down, causing SEGV in eglTerminate → dri2_teardown_wayland.
        //
        // wgpu uses internal Arc reference counting: the Adapter holds Arc<Instance>,
        // and Device/Surface/Texture objects hold indirect Arc references back to it.
        // Even after .take()'ing all Option fields, other RenderApp fields (transition
        // textures, child frames, etc.) may still hold transitive Arc references that
        // keep the EGL Instance alive until the final implicit drop of RenderApp —
        // at which point the Wayland connection is already torn down.
        //
        // Solution: leak the adapter to prevent eglTerminate from ever running.
        // The OS reclaims all GPU resources on process exit anyway.
        tracing::info!("Event loop exiting, cleaning up GPU resources");

        self.window_icon.shutdown();
        self.presentation_observer.shutdown();

        // The Wayland clipboard borrows Winit's wl_display. Stop its worker
        // before dropping any native windows or the event-loop connection.
        drop(std::mem::replace(
            &mut self.clipboard,
            Err("display is shutting down".to_owned()),
        ));

        // The import threads end, and their textures go, before the device.
        self.shutdown_external_frames();
        drop(self.renderer.take());
        self.note_renderer_lost();
        // Drop adopted primary state (surface holds wl_surface proxy if on Wayland)
        drop(self.frame_windows.take_primary_window());
        // Drop multi-window state (secondary surfaces)
        self.frame_windows.destroy_all();
        // Leak the adapter to prevent eglTerminate crash on Wayland.
        // The adapter's Drop triggers eglTerminate → dri2_teardown_wayland which
        // SEGVs if the Wayland connection is already gone. Since we're exiting,
        // the OS will reclaim all GPU/EGL resources.
        if let Some(gpu) = self.gpu.take() {
            let RenderGpuContext {
                instance,
                adapter,
                device,
                queue,
            } = gpu;
            drop(device);
            drop(queue);
            drop(instance);
            std::mem::forget(adapter);
        }

        tracing::info!("GPU resources cleaned up");
    }
}

pub(super) fn reconcile_window_demands(
    coordinator: &mut FrameCoordinator,
    id: NativeWindowId,
    now: EventTime,
    dirty: bool,
    shader: Option<ShaderRate>,
    monitor: impl FnOnce() -> NonZeroU16,
) -> PacingAction {
    use super::frame_sched::{Cadence, DemandReason, FrameDemand, Invalidation};

    let display = (dirty || shader.is_some()).then(monitor);
    let surface = shader.zip(display).map(|(rate, hz)| match rate {
        ShaderRate::Display => hz,
        ShaderRate::Capped(cap) => u16::try_from(cap.max(1))
            .ok()
            .and_then(NonZeroU16::new)
            .map_or(hz, |limit| limit.min(hz)),
    });
    let mut action = PacingAction::Sleep;
    for (reason, rate) in [
        (DemandReason::Redisplay, display.filter(|_| dirty)),
        (DemandReason::ShaderSurface, surface),
    ] {
        let Some(rate) = rate else {
            if reason == DemandReason::ShaderSurface {
                coordinator.pause(id, reason);
            } else {
                coordinator.retract(id, reason);
            }
            continue;
        };
        let demand = FrameDemand {
            invalidation: Invalidation::Repaint,
            cadence: Cadence::MaxRate(rate),
            reason,
        };
        if coordinator.submit_demand(id, demand, now) == PacingAction::RequestRedraw {
            action = PacingAction::RequestRedraw;
        }
    }
    action
}

#[cfg(test)]
mod tests {
    use crate::render_thread::frame_sched::{
        Cadence, DemandReason, FrameDemand, Invalidation, LoopWake, NativeWindowId,
    };
    use std::time::Duration;

    #[test]
    fn adoption_and_retirement_prune_exact_scheduling_ids() {
        let mut app = crate::render_thread::tests::make_test_app();
        let now = romacs_display_protocol::frame_time::observe_platform_now();
        let demand = FrameDemand {
            invalidation: Invalidation::Repaint,
            cadence: Cadence::At(now.plus(Duration::from_secs(1))),
            reason: DemandReason::Expose,
        };
        assert!(app.frame_windows.contains_native_id(NativeWindowId(0)));
        app.frame_windows.adopt_primary_frame_id(7);
        assert!(app.frame_windows.get(0).is_some());
        assert!(!app.frame_windows.contains_native_id(NativeWindowId(0)));
        assert!(app.frame_windows.contains_native_id(NativeWindowId(7)));
        app.frame_windows.prepare_window(8, 320, 200, "second".into());
        assert!(app.frame_windows.retire(8));
        for id in [0, 7, 8] {
            app.frame_coordinator.submit_demand(NativeWindowId(id), demand, now);
        }
        // The adopted root has no native surface yet. It also owes no wake.
        app.declare_frame_demands(now);
        assert_eq!(app.frame_coordinator.service_deadlines(now).wake, LoopWake::Idle);
    }

    /// A root whose native window is still to be made has its scene and its
    /// motion, and asks for no frame: not even with a clock from a window
    /// it had before.
    #[test]
    fn a_pending_window_paces_no_motion() {
        use crate::render_thread::frame_sched::{FrameTick, SubmissionResult};
        use romacs_display_protocol::{DeviceScale, SurfaceState, frame_glyphs::FrameGlyphBuffer};
        use romacs_display_protocol::text_animation::{LogoColours, TextAnimation, TextAnimationKind};
        let mut app = crate::render_thread::tests::make_test_app();
        let id = NativeWindowId(0);
        let now = romacs_display_protocol::frame_time::observe_platform_now();
        let logo = TextAnimation {
            window: 1, top: 0, cols: 10, rows: 4, anchor: None, rise: None, row_byte: None, fps: 25, moving: true, still: false,
            kind: TextAnimationKind::Logo { cell_aspect: 0.5, epoch: 0, colours: LogoColours::default() },
        };
        let window = app.frame_windows.get_mut(0).unwrap();
        window.render.set_surface_state(SurfaceState::from_device_size(800, 600, DeviceScale::new(1.0).unwrap()).unwrap());
        window.render.set_current_frame(Some(FrameGlyphBuffer::with_size(800.0, 600.0)));
        window.render.set_dirty(false);
        window.render.compositor.text_animations.replace(vec![(1, logo)]);
        assert_ne!(window.render.motion(true, &std::collections::HashSet::new()), crate::render_thread::motion_clock::Motion::default());
        let tick = FrameTick { frame_time: now, estimated_interval: Duration::from_millis(6) };
        let plan = app.frame_coordinator.platform_redraw_plan(id, tick, true);
        app.frame_coordinator.finish_frame(id, &plan, SubmissionResult::Submitted, now);
        app.declare_frame_demands(now);
        assert_eq!(app.frame_coordinator.service_deadlines(now).wake, LoopWake::Idle);
    }

    #[test]
    fn idle_windows_retract_both_deadlines_without_reading_the_monitor() {
        use super::{ShaderRate, reconcile_window_demands};
        use crate::render_thread::frame_sched::{FrameCoordinator, PacingAction};
        let now = romacs_display_protocol::frame_time::observe_platform_now();
        let mut coordinator = FrameCoordinator::new();
        let mut reads = 0;
        let mut monitor = || {
            reads += 1;
            super::RenderApp::display_rate_limit(Some(120_000))
        };
        for frame in 1..=64 {
            let id = NativeWindowId(frame);
            let shader = Some(ShaderRate::Capped(25));
            for action in [PacingAction::RequestRedraw, PacingAction::Sleep] {
                assert_eq!(
                    reconcile_window_demands(&mut coordinator, id, now, true, shader, &mut monitor),
                    action
                );
            }
            assert!(coordinator.has_deadline(id, DemandReason::Redisplay));
            assert!(coordinator.has_deadline(id, DemandReason::ShaderSurface));
            reconcile_window_demands(&mut coordinator, id, now, false, shader, &mut monitor);
            let LoopWake::At(deadline) = coordinator.service_deadlines(now).wake else {
                panic!("expected the shader deadline");
            };
            assert_eq!(deadline.event_time(), now.plus(Duration::from_millis(40)));
            reconcile_window_demands(&mut coordinator, id, now, false, None, &mut monitor);
            assert_eq!(coordinator.service_deadlines(now).wake, LoopWake::Idle);
        }
        assert_eq!(reads, 3 * 64);
    }

    /// The display itself holds a repaint to its refresh: a timer that woke
    /// late would miss it.
    #[test]
    fn a_window_dirty_again_within_a_period_asks_at_once() {
        use super::{FrameCoordinator, reconcile_window_demands};
        use crate::render_thread::frame_sched::{FrameTick, PacingAction};
        let now = romacs_display_protocol::frame_time::observe_platform_now();
        let (id, mut coordinator) = (NativeWindowId(1), FrameCoordinator::new());
        let pass = |coordinator: &mut FrameCoordinator, ms, dirty| {
            let monitor = || super::RenderApp::display_rate_limit(Some(60_000));
            reconcile_window_demands(coordinator, id, now.plus(Duration::from_millis(ms)), dirty, None, monitor)
        };
        assert_eq!(pass(&mut coordinator, 0, true), PacingAction::RequestRedraw);
        coordinator.begin_frame(id, FrameTick { frame_time: now, estimated_interval: Duration::from_millis(16) });
        assert_eq!(pass(&mut coordinator, 1, false), PacingAction::Sleep);
        assert_eq!(pass(&mut coordinator, 2, true), PacingAction::RequestRedraw);
    }

    #[test]
    fn dirty_only_and_shader_rates_respect_the_display_ceiling() {
        use super::{FrameCoordinator, RenderApp, ShaderRate, reconcile_window_demands};
        let now = romacs_display_protocol::frame_time::observe_platform_now();
        let id = NativeWindowId(1);
        let monitor = || RenderApp::display_rate_limit(Some(100_000));
        for (shader, millis) in [
            (None, 10),
            (Some(ShaderRate::Display), 10),
            (Some(ShaderRate::Capped(0)), 1_000),
            (Some(ShaderRate::Capped(50)), 20),
            (Some(ShaderRate::Capped(200)), 10),
            (Some(ShaderRate::Capped(u32::MAX)), 10),
        ] {
            let mut coordinator = FrameCoordinator::new();
            for _ in 0..2 {
                reconcile_window_demands(&mut coordinator, id, now, shader.is_none(), shader, monitor);
            }
            let LoopWake::At(deadline) = coordinator.service_deadlines(now).wake else {
                panic!("expected a standing deadline");
            };
            assert_eq!(deadline.event_time(), now.plus(Duration::from_millis(millis)));
        }
    }

    #[test]
    fn the_loop_wakes_for_the_earlier_of_a_frame_and_a_busy_check() {
        let mut app = crate::render_thread::tests::make_test_app();
        let now = romacs_display_protocol::frame_time::observe_platform_now();
        assert_eq!(app.next_wake_deadline(LoopWake::Idle, now), None);
        app.busy_toast.arm(now);
        let busy = app.busy_toast_deadline().unwrap();
        let early = now.plus(Duration::from_millis(1));
        let late = busy.plus(Duration::from_millis(1));
        for (frame, expected) in [(early, early), (late, busy)] {
            let demand = FrameDemand {
                invalidation: Invalidation::Repaint,
                cadence: Cadence::At(frame),
                reason: DemandReason::Expose,
            };
            app.frame_coordinator.submit_demand(NativeWindowId(0), demand, now);
            let wake = app.frame_coordinator.service_deadlines(now).wake;
            assert_eq!(app.next_wake_deadline(wake, now), Some(expected.into_instant()));
        }
    }
}
