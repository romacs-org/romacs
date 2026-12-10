use std::sync::Arc;

use winit::dpi::{LogicalSize, PhysicalSize, Size};

use crate::clipboard::ClipboardService;
use crate::thread_comm::RenderComms;
use romacs_display_protocol::VisualConfig;
use romacs_renderer_wgpu::WgpuRenderer;

use super::frame_windows::{
    FrameLifecycle, GuiFrameRenderState, GuiFrameWindowManager, GuiFrameWindowState,
};
use super::render_quality::{RenderBackendProfile, RenderQualityPolicy};

impl super::PixelPolicy {
    pub(super) fn window_size(self, width: u32, height: u32) -> Size {
        match self {
            Self::Logical => Size::Logical(LogicalSize::new(f64::from(width), f64::from(height))),
            Self::Physical => Size::Physical(PhysicalSize::new(width, height)),
        }
    }
}

pub(super) fn emacs_pixels_from_window_size(
    width: u32,
    height: u32,
    effective_scale: f64,
) -> (u32, u32) {
    (
        (f64::from(width) / effective_scale).round() as u32,
        (f64::from(height) / effective_scale).round() as u32,
    )
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct ImeCursorArea {
    pub(super) x: i32,
    pub(super) y: i32,
    pub(super) width: u32,
    pub(super) height: u32,
}

pub(super) struct ChildFrameStyle {
    pub(super) corner_radius: f32,
    pub(super) shadow_enabled: bool,
    pub(super) shadow_layers: u32,
    pub(super) shadow_offset: f32,
    pub(super) shadow_opacity: f32,
}

impl Default for ChildFrameStyle {
    fn default() -> Self {
        Self {
            corner_radius: 0.0,
            shadow_enabled: true,
            shadow_layers: 4,
            shadow_offset: 2.0,
            shadow_opacity: 0.3,
        }
    }
}

pub(super) struct RenderGpuContext {
    pub(super) instance: wgpu::Instance,
    pub(super) adapter: wgpu::Adapter,
    pub(super) device: Arc<wgpu::Device>,
    pub(super) queue: Arc<wgpu::Queue>,
}

/// Where the evaluator's last scene is on its way to the surface.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum SceneDraw {
    Drawn,
    /// Just ingested: it draws this event-loop pass if it can, INPUT when a
    /// scene ingested since the last draw carries a key's effect.
    Arrived { input: bool },
    /// It takes the platform's pace, like any redraw.
    Waiting,
}

pub(super) struct RenderApp {
    pub(super) comms: RenderComms,

    /// Display-lifetime owner for decoded application icon data and native
    /// Wayland toplevel-icon protocol state.
    pub(super) window_icon: crate::window_icon::WindowIconService,
    pub(super) presentation_observer: crate::presentation_feedback::PresentationObserver,

    /// Non-blocking handle to the clipboard worker that owns its display.
    pub(super) clipboard: Result<ClipboardService, String>,

    pub(super) gpu: Option<RenderGpuContext>,
    pub(super) gpu_startup: Option<super::gpu_startup::PendingGpu>,
    /// Every GPU startup worker's thread, joined when the app is dropped.
    pub(super) gpu_workers: super::gpu_startup::GpuWorkers,
    /// Last usable editor area for recreating a window during GPU startup.
    pub(super) pending_content_size: super::startup::InitialWindowSize,
    pub(super) gpu_startup_cancelled: Arc<std::sync::atomic::AtomicBool>,
    pub(super) startup_error: Option<String>,
    pub(super) startup_commands: std::collections::VecDeque<crate::thread_comm::RenderCommand>,
    /// GNU's whole-frame opacity controls and native focus: the display's own.
    pub(super) frame_opacity: crate::thread_comm::FrameOpacityState,
    pub(super) renderer: Option<WgpuRenderer>,
    pub(super) backend_profile: RenderBackendProfile,
    pub(super) render_policy: RenderQualityPolicy,

    /// Shared device-lost latch (`Arc<AtomicBool>` inside) plus the
    /// consecutive surface-Lost streak. Fed by the wgpu device-lost callback
    /// and the surface-acquire path; drained at the top of
    /// `handle_about_to_wait`, which runs `recover_from_device_loss`.
    pub(super) device_lost: super::device_loss::DeviceLossDetector,

    pub(super) modifiers: u32,
    /// The compiled NS modifier policy (issue #442).
    ///
    /// Defaults to GNU's `syms_of_nsterm` values so a session where Lisp has
    /// not pushed a policy yet cooks identically to the pre-policy
    /// hardcode: Option -> meta, Command -> super (Cocoa defaults,
    /// `src/nsterm.m:11576-11643`).
    pub(super) modifier_policy: romacs_display_protocol::ModifierPolicy,
    /// winit's aggregate answer to "which modifiers are down", kept so a
    /// key event can be re-cooked with its own GNU kind at send time.
    pub(super) modifier_state: winit::keyboard::ModifiersState,
    /// Per-side down/up tracking for the command/option/control families,
    /// which winit's aggregate `ModifiersState` cannot express; updated
    /// from the physical modifier keys' own key events.
    pub(super) modifier_sides: super::modifier_sides::ModifierSides,
    pub(super) key_repeats: super::key_repeat::KeyRepeats,
    /// The frame counters' diagnostic lines (`frame_stats.rs`).
    pub(super) stats_lines: super::frame_stats::StatsLines,
    /// The evaluator's busy indicator (busy_toast.rs).
    pub(super) busy_toast: super::busy_toast::BusyToast,
    /// How far the last scene from the evaluator got (`draw_fresh_scene').
    pub(super) scene: SceneDraw,
    pub(super) pending_file_drops: std::collections::HashSet<winit::event_loop::AsyncRequestSerial>,

    pub(super) requested_visual_config: VisualConfig,

    pub(super) frame_windows: GuiFrameWindowManager,
    /// The child frames the last paint scene showed (core-free hosts).
    pub(super) scene_children: Vec<u64>,

    pub(super) child_frame_style: ChildFrameStyle,

    pub(super) debug_first_frame_readback_pending: bool,
    pub(super) debug_surface_readback_frames_remaining: u32,
    pub(super) lifecycle_flags: RenderLifecycle,
    /// Demand-driven frame scheduler: owns per-window redraw coalescing and
    /// wake deadlines (frame scheduling plan, Stage 2).
    pub(super) frame_coordinator: super::frame_sched::FrameCoordinator,
    /// Native models (design §4.1): survives renderer loss.
    pub(super) models: romacs_renderer_wgpu::model::ModelStore,
    /// Document views (`render_thread/documents.rs`).
    pub(super) documents: romacs_renderer_wgpu::document::DocumentStore,
    /// The browser's frame socket and page bindings (`browser_frames.rs`).
    #[cfg(target_os = "linux")]
    pub(super) browser_frames: super::browser_frames::BrowserFrames,
    /// The document view a left press landed on, until its release.
    pub(super) document_press: Option<u32>,
    /// Fractional wheel input over a model (design §5.1).
    pub(super) model_wheel: super::pointer_events::ModelWheel,
}

/// Only terminal causes may authorize display teardown. A native close
/// request is intentionally absent: live-frame close decisions belong to Lisp.
/// The render loop's exit names the one that ended it (`RenderLoopExit`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RenderShutdownReason {
    EvaluatorShutdown,
    NativeWindowDestroyed,
    StartupCancelled,
    /// The GPU device was lost and rebuilding it kept failing.
    GpuLost,
}

pub(super) struct RenderLifecycle {
    pub resumed_seen: bool,
    pub about_to_wait_seen: bool,
    pub poll_when_idle: bool,
    shutdown_reason: Option<RenderShutdownReason>,
}

impl RenderLifecycle {
    pub(crate) fn request_shutdown(&mut self, reason: RenderShutdownReason) {
        self.shutdown_reason.get_or_insert(reason);
    }

    pub(crate) fn is_shutting_down(&self) -> bool {
        self.shutdown_reason.is_some()
    }

    pub(crate) fn shutdown_reason(&self) -> Option<RenderShutdownReason> {
        self.shutdown_reason
    }

    pub fn new(poll_when_idle: bool) -> Self {
        Self {
            resumed_seen: false,
            about_to_wait_seen: false,
            poll_when_idle,
            shutdown_reason: None,
        }
    }
}

/// The `ROMACS_MEDIA_BUDGET_MB` override (a decimal megabyte count) lets
/// the eviction driver be exercised interactively without allocating
/// hundreds of megabytes of surfaces. Unset or unparseable values fall back
/// to the renderer's 256MB default. Applied to the renderer (which owns the
/// budget, beside the caches) at bootstrap.
pub(super) fn media_budget_env_limit() -> Option<usize> {
    std::env::var("ROMACS_MEDIA_BUDGET_MB")
        .ok()
        .and_then(|raw| raw.trim().parse::<usize>().ok())
        .map(|mb| mb.saturating_mul(1024 * 1024))
}

impl RenderApp {
    pub(super) fn install_backend_profile(&mut self, profile: RenderBackendProfile) {
        self.backend_profile = profile;
        self.apply_requested_visual_config();
    }

    pub(super) fn apply_requested_visual_config(&mut self) {
        let next_policy =
            RenderQualityPolicy::negotiate(self.backend_profile, &self.requested_visual_config);
        tracing::info!(
            adapter_class = ?next_policy.profile().adapter_class(),
            quality_mode = ?next_policy.mode(),
            "applying render-quality policy"
        );
        if !next_policy.allows_dynamic_effects() {
            self.frame_windows.discard_top_level_renderer_effects();
        }
        let effective = next_policy.effective_visual_config();
        if let Some(renderer) = self.renderer.as_mut() {
            renderer.cursor_look = effective.cursor_look.clone();
        }
        self.render_policy = next_policy;
    }

    fn initial_frame_windows(
        keep_alive_without_frames: bool,
        width: u32,
        height: u32,
        title: String,
    ) -> GuiFrameWindowManager {
        let mut frame_windows = GuiFrameWindowManager::new();
        // A deferred connection is not a frame transaction. Only a consumed
        // RealizeFrame may publish its primary identity.
        if !keep_alive_without_frames {
            frame_windows.set_primary_pending(GuiFrameWindowState {
                pending_scale_factor: None,
                lifecycle: FrameLifecycle::Pending {
                    width,
                    height,
                    scale_factor: 1.0,
                    mouse_hidden_for_typing: false,
                    ime_enabled: false,
                    last_ime_cursor_area: None,
                    title,
                    geometry_hints: None,
                },
                render: GuiFrameRenderState::new_without_device(0),
            });
        }
        frame_windows
    }

    // SMELL(long-function): a struct literal, one line per field of RenderApp.
    pub(super) fn new(
        comms: RenderComms,
        width: u32,
        height: u32,
        title: String,
        poll_when_idle: bool,
    ) -> Self {
        let frame_windows =
            Self::initial_frame_windows(comms.keep_alive_without_frames, width, height, title);
        #[cfg(target_os = "linux")]
        let browser_frames = super::browser_frames::BrowserFrames::new(std::sync::Arc::clone(&comms.browser_bindings));

        let requested_visual_config = VisualConfig::default();
        let backend_profile = RenderBackendProfile::pending();
        let render_policy =
            RenderQualityPolicy::negotiate(backend_profile, &requested_visual_config);

        Self {
            comms,
            window_icon: crate::window_icon::WindowIconService::new(),
            presentation_observer: crate::presentation_feedback::PresentationObserver::new(),
            clipboard: Err("clipboard is unavailable before display initialization".to_owned()),
            gpu: None,
            gpu_startup: None,
            gpu_workers: Default::default(),
            pending_content_size: super::startup::InitialWindowSize { width, height },
            gpu_startup_cancelled: Default::default(),
            startup_error: None,
            startup_commands: Default::default(),
            frame_opacity: Default::default(),
            renderer: None,
            backend_profile,
            render_policy,
            device_lost: super::device_loss::DeviceLossDetector::new(),
            modifiers: 0,
            modifier_policy: romacs_display_protocol::ModifierPolicy::gnu_ns_default(),
            modifier_state: winit::keyboard::ModifiersState::empty(),
            modifier_sides: super::modifier_sides::ModifierSides::default(),
            key_repeats: super::key_repeat::KeyRepeats::default(),
            stats_lines: super::frame_stats::StatsLines::default(),
            busy_toast: super::busy_toast::BusyToast::default(),
            scene: SceneDraw::Drawn,
            pending_file_drops: Default::default(),
            requested_visual_config,
            frame_windows,
            scene_children: Vec::new(),
            child_frame_style: ChildFrameStyle::default(),
            debug_first_frame_readback_pending: std::env::var_os(
                "ROMACS_DEBUG_FIRST_FRAME_READBACK",
            )
            .is_some(),
            debug_surface_readback_frames_remaining: debug_surface_readback_frames(),
            lifecycle_flags: RenderLifecycle::new(poll_when_idle),
            frame_coordinator: super::frame_sched::FrameCoordinator::new(),
            models: romacs_renderer_wgpu::model::ModelStore::new(),
            documents: romacs_renderer_wgpu::document::DocumentStore::default(),
            #[cfg(target_os = "linux")]
            browser_frames,
            document_press: None,
            model_wheel: Default::default(),
        }
    }
}

/// Frames to read the surface back from under `ROMACS_DEBUG_SURFACE_READBACK`:
/// its count, 32 when it is set to anything else, none when it is unset.
fn debug_surface_readback_frames() -> u32 {
    std::env::var("ROMACS_DEBUG_SURFACE_READBACK")
        .ok()
        .and_then(|value| value.parse::<u32>().ok())
        .filter(|count| *count > 0)
        .unwrap_or_else(|| {
            if std::env::var_os("ROMACS_DEBUG_SURFACE_READBACK").is_some() {
                32
            } else {
                0
            }
        })
}
