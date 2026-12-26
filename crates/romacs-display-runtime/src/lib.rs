//! Romacs Display Runtime
//!
//! A GPU-accelerated display engine for Romacs using wgpu.
//!
//! # Architecture
//!
//! ```text
//! Editor Runtime (Rust) ──► Frame Glyphs ──► wgpu ──► GPU
//! ```

// Backend/window entry points and GPU-plumbing helpers take many positional
// parameters (geometry, handles, callbacks); folding them into structs is a
// separate refactor, so this bulk category is allowed crate-wide.
#![allow(clippy::too_many_arguments)]
// Unsafe code lives in `wayland_guest`, `macos_app`, the AppKit pasteboard
// and `PaintHost::x11_connection` alone, behind safe functions.
#![deny(unsafe_code)]

#[cfg(any(target_os = "macos", test))]
mod app_quit;
pub mod backend;
mod external_frames;
/// The browser import thread for tests outside this crate.
#[cfg(all(target_os = "linux", feature = "browser-testing"))]
pub use external_frames::testing as browser_testing;
pub(crate) mod clipboard;
pub mod host_types;
pub mod input_bridge;
#[cfg(target_os = "macos")]
mod macos_app;
pub mod paint_host;
mod presentation;
mod presentation_feedback;
pub mod thread_comm;
#[cfg(target_os = "linux")]
#[expect(unsafe_code, reason = "winit and smithay-clipboard hand out Wayland objects only as raw pointers")]
mod wayland_guest;
#[cfg(target_os = "linux")]
mod wayland_toplevel_icon;
mod window_icon;
mod window_identity;

pub mod render_thread;

pub(crate) use render_thread::frame_stats::FrameSchedSnapshot;
pub use render_thread::frame_stats::{set_frame_diagnostic_writer, write_line as diagnostic_line};

/// Read the current process-global frame-scheduling counters.
///
/// Safe to call from any thread — the counters are relaxed atomics — so the
/// diagnostics server can sample frame timing without touching the render
/// thread's state.
#[must_use]
pub fn frame_metrics_snapshot() -> FrameSchedSnapshot {
    render_thread::frame_stats::snapshot()
}

/// The frames each mover (text, films, faces, glow, layers, busy) moved in, in
/// all windows since the process started, by its name, from any thread.
#[must_use]
pub fn moved_frames() -> Vec<(&'static str, u64)> {
    render_thread::frame_stats::moved_frames()
}

/// The paints other processes (the browser among them) made that were
/// imported into their surfaces' textures and dropped since the process
/// started, (IMPORTED, DROPPED), from any thread.
#[must_use]
pub fn browser_paint_counts() -> (u64, u64) {
    external_frames::paint_counts()
}

pub(crate) fn wgpu_instance_descriptor_with_display(
    display: winit::event_loop::OwnedDisplayHandle,
) -> wgpu::InstanceDescriptor {
    wgpu::InstanceDescriptor::new_with_display_handle_from_env(Box::new(display))
}

#[cfg(test)]
mod tests;
