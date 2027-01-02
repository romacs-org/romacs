//! The primary window's native side: the winit window and its wgpu surface,
//! and how text input is enabled on it.

use romacs_display_protocol::px;
use raw_window_handle::{HasWindowHandle, RawWindowHandle};
use std::sync::Arc;

use winit::dpi::{PhysicalPosition, PhysicalSize};
use winit::window::{
    ImeCapabilities, ImeEnableRequest, ImeHint, ImePurpose, ImeRequest, ImeRequestData, Window,
};

use romacs_display_protocol::{DeviceScale, SurfaceState};

use crate::render_thread::device_loss::SurfaceLostStreak;

/// Whether a window is created to show what is behind it: on macOS only once
/// a frame needs it (`GuiFrameNativeWindowState::show_behind`).
pub(in crate::render_thread) const SHOWS_BEHIND: bool = !cfg!(target_os = "macos");

/// Native window/surface state for a top-level GUI frame.
pub(crate) struct GuiFrameNativeWindowState {
    pub window: Arc<dyn Window>,
    /// Absent during device-loss recovery; the retained native window stays live.
    pub surface: Option<wgpu::Surface<'static>>,
    /// Backend of the adapter this surface presents through; wgpu surfaces
    /// do not expose it, and the GL resize quirk needs it.
    pub surface_backend: wgpu::Backend,
    pub surface_config: wgpu::SurfaceConfiguration,
    pub width: u32,
    pub height: u32,
    pub scale_factor: f64,
    /// Whether a redraw asked for waits for the display's next refresh
    /// (`holds_redraws`).
    pub(in crate::render_thread) holds_redraws: bool,
    /// The size this surface, outdated, was configured anew at since it drew.
    pub(in crate::render_thread) renewed_at: Option<(u32, u32)>,
    /// How often in a row this surface was lost since it drew.
    pub(in crate::render_thread) consecutive_surface_lost: SurfaceLostStreak,
    /// Whether the window shows what is behind it (`Self::show_behind`).
    shows_behind: bool,
}

impl GuiFrameNativeWindowState {
    /// Start with the physical dimensions used to configure this surface.
    pub(in crate::render_thread) fn configured(
        window: Arc<dyn Window>,
        surface: wgpu::Surface<'static>,
        surface_config: wgpu::SurfaceConfiguration,
        surface_backend: wgpu::Backend,
        scale_factor: f64,
    ) -> Self {
        Self {
            holds_redraws: window.window_handle().is_ok_and(|handle| holds_redraws(handle.as_raw())),
            window,
            surface: Some(surface),
            surface_backend,
            width: surface_config.width,
            height: surface_config.height,
            surface_config,
            scale_factor,
            renewed_at: None,
            consecutive_surface_lost: SurfaceLostStreak::default(),
            shows_behind: SHOWS_BEHIND,
        }
    }

    /// Show what is behind the window, as a translucent frame needs, or
    /// not. macOS draws the title bar on the window's own background: a
    /// window made to show what is behind it has none, and the title would
    /// lie over the windows below. Elsewhere the frame alone decides.
    pub(in crate::render_thread) fn show_behind(&mut self, shows: bool) {
        if cfg!(target_os = "macos") && self.shows_behind != shows {
            self.window.set_transparent(shows);
            self.shows_behind = shows;
        }
    }

    /// Whether the compositor blends this surface's alpha; on an opaque
    /// surface frame transparency would only darken the frame.
    pub(in crate::render_thread) fn composites_alpha(&self) -> bool {
        crate::render_thread::bootstrap::blends_premultiplied(self.surface_backend, self.surface_config.alpha_mode)
    }

    /// Whether a present replaces an image still queued for the display
    /// (`pacing::replaces_queued`), so a frame may draw ahead of the refresh.
    pub(in crate::render_thread) fn replaces_queued_images(&self) -> bool {
        crate::presentation::pacing::replaces_queued(self.surface_config.present_mode)
    }

    pub(in crate::render_thread) fn content_size(&self) -> (u32, u32) {
        (self.width, self.height)
    }

    pub(in crate::render_thread) fn surface_state(&self) -> SurfaceState {
        if self.surface.is_none() {
            return SurfaceState::Suspended;
        }
        SurfaceState::from_device_size(
            self.width,
            self.height,
            DeviceScale::new(px::narrow(self.scale_factor)).expect("validated native scale"),
        )
        .expect("validated native surface")
    }

    /// Bring the present surface to `surface_config`'s geometry after a
    /// window resize, encoding the backend quirk in one place: GL's
    /// emulated swapchain needs a rebuilt window surface, every other
    /// backend reconfigures the existing one.
    pub(in crate::render_thread) fn surface_configure_or_rebuild(
        &mut self,
        device: &wgpu::Device,
        instance: &wgpu::Instance,
    ) {
        let Some(surface) = self.surface.as_mut() else { return };
        if self.surface_backend == wgpu::Backend::Gl {
            match instance.create_surface(self.window.clone()) {
                Ok(new) => *surface = new,
                // A stale surface is better than losing the present path.
                Err(error) => tracing::warn!("surface rebuild after resize failed: {error:?}"),
            }
        }
        surface.configure(device, &self.surface_config);
    }
}

/// Whether winit holds a redraw asked of the window of HANDLE until the frame
/// callback of its last present, so that nothing here need time it. Only a
/// Wayland window has one: `pre_present_notify` does nothing elsewhere.
fn holds_redraws(handle: RawWindowHandle) -> bool { matches!(handle, RawWindowHandle::Wayland(_)) }

/// Enable text input on WINDOW, just made, with a placeholder cursor area.
///
/// Enabling declares the capabilities the IME may drive from here on, so the
/// initial cursor area rides along with the request that enables the
/// cursor-area capability instead of trailing it.
pub(in crate::render_thread) fn enable_text_input(window: &dyn Window) {
    let capabilities = ImeCapabilities::new()
        .with_hint_and_purpose()
        .with_cursor_area();
    let data = ImeRequestData::default()
        .with_hint_and_purpose(ImeHint::NONE, ImePurpose::Normal)
        .with_cursor_area(
            PhysicalPosition::new(0.0, 0.0).into(),
            PhysicalSize::new(1.0, 1.0).into(),
        );
    let enable = ImeEnableRequest::new(capabilities, data)
        .expect("every requested IME capability carries its initial value");
    let _ = window.request_ime_update(ImeRequest::Enable(enable));
}

#[cfg(test)]
mod tests {
    use raw_window_handle::{AppKitWindowHandle, WaylandWindowHandle, XcbWindowHandle, XlibWindowHandle};
    use std::ptr::NonNull;

    #[test]
    fn only_a_wayland_window_holds_its_redraws() {
        assert!(super::holds_redraws(WaylandWindowHandle::new(NonNull::dangling()).into()));
        let others = [
            XlibWindowHandle::new(1).into(),
            XcbWindowHandle::new(std::num::NonZeroU32::MIN).into(),
            AppKitWindowHandle::new(NonNull::dangling()).into(),
        ];
        assert!(!others.into_iter().any(super::holds_redraws));
    }
}
