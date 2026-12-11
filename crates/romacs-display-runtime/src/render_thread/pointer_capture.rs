//! Relative pointer capture for a surface (`romacs-surface-capture-pointer`):
//! the pointer is grabbed and hidden, its raw motion goes to the surface as
//! `relative` events, its buttons as the surface's. Wayland locks the
//! pointer in place (`zwp_pointer_constraints_v1`); X11, where winit has no
//! lock, confines it to the window and reads XI2's raw motion, the same
//! [`DeviceEvent::PointerMotion`] either way.
//!
//! The render thread lets go on its own, never waiting on the evaluator:
//! on the quit key, focus loss, occlusion and the window's destruction. A
//! capture asked for before the quit key, queued at once however full the
//! channel, is refused at the next drain of the evaluator's commands.

use super::RenderApp;
use super::surface_pointer::ActiveCapture;
use romacs_display_protocol::surface_pointer::{PointerCaptureState, PointerResetReason, SurfacePointerEvent, SurfacePointerKind};
use winit::error::RequestError;
use winit::event::{DeviceId, ElementState, KeyEvent, WindowEvent};
use winit::keyboard::{Key, KeyCode, PhysicalKey};
use winit::window::{CursorGrabMode, WindowId};

#[cfg(target_os = "linux")]
mod client_pointer;

/// Take the pointer through SET: locked where the platform locks it, else
/// confined to the window when locking is not supported there (X11), its
/// motion then read raw. How it was taken, or why it was not.
pub(super) fn grab_pointer(set: impl Fn(CursorGrabMode) -> Result<(), RequestError>) -> Result<CursorGrabMode, &'static str> {
    match set(CursorGrabMode::Locked) {
        Ok(()) => Ok(CursorGrabMode::Locked),
        Err(RequestError::NotSupported(_)) => match set(CursorGrabMode::Confined) {
            Ok(()) => Ok(CursorGrabMode::Confined),
            Err(_) => Err("the pointer could not be confined"),
        },
        Err(_) => Err("the pointer could not be locked"),
    }
}

/// Raw motion under X11's confining grab, as winit-x11 hands it over:
/// the X server gives the grabbing client each raw event of the grabbed
/// pointer twice, back to back, once for its grab and once for its root
/// window's selection (xserver's `FilterRawEvents` drops the second only
/// for a grab on the root window, and winit-x11 grabs on its own). Only
/// the grabbed pointer is the capture's, the client pointer a core grab
/// takes: another master pointer (MPX) moves a cursor of its own. Each motion let through is remembered, and
/// the next one identical to it is its twin, dropped; a motion repeated
/// for real comes as a second pair, whose first goes.
#[derive(Debug)]
pub(super) struct ConfinedMotion {
    /// The grabbed pointer, or the first to move under the grab when
    /// the X server could not be asked which it is.
    device: Option<DeviceId>,
    twin: Option<(u64, u64)>,
}

impl ConfinedMotion {
    /// The grab of DEVICE, if known.
    pub fn of(device: Option<DeviceId>) -> Self {
        Self { device, twin: None }
    }

    /// DEVICE's raw motion DELTA, as the capture takes it: none for
    /// another pointer's, or for the twin of the motion let through before.
    pub fn take(&mut self, device: Option<DeviceId>, delta: (f64, f64)) -> Option<(f64, f64)> {
        if self.device.is_none() {
            self.device = device;
        }
        if device != self.device {
            return None;
        }
        let bits = (delta.0.to_bits(), delta.1.to_bits());
        if self.twin.take() == Some(bits) {
            return None;
        }
        self.twin = Some(bits);
        Some(delta)
    }
}

/// Whether EVENT may be the quit key going down: C-g's committed text, or
/// g in any case or on the physical G key with Control and no Meta. Wider
/// than the quit itself (`translate_control_text`), as a capture let go
/// by mistake costs nothing.
fn is_quit_key(event: &KeyEvent, modifiers: winit::keyboard::ModifiersState) -> bool {
    let g = matches!(event.logical_key.as_ref(), Key::Character(key) if key.eq_ignore_ascii_case("g"))
        || event.physical_key == PhysicalKey::Code(KeyCode::KeyG);
    let chord = g && modifiers.control_key() && !(modifiers.alt_key() || modifiers.meta_key());
    event.state == ElementState::Pressed && (chord || event.text.as_deref() == Some("\u{7}"))
}

/// Why EVENT ends a capture, if it does.
fn escape_reason(event: &WindowEvent, modifiers: winit::keyboard::ModifiersState) -> Option<PointerResetReason> {
    match event {
        WindowEvent::KeyboardInput { event, is_synthetic: false, .. } if is_quit_key(event, modifiers) => Some(PointerResetReason::Quit),
        WindowEvent::Focused(false) => Some(PointerResetReason::FocusLost),
        WindowEvent::Occluded(true) => Some(PointerResetReason::Occluded),
        WindowEvent::Destroyed => Some(PointerResetReason::Destroyed),
        _ => None,
    }
}

impl RenderApp {
    /// Capture the pointer for the surface in the focused window, as
    /// GENERATION; it is told whether that worked. Any capture held before,
    /// of this surface too, is released first: each generation hears its
    /// own end.
    pub(super) fn capture_pointer(&mut self, surface_id: u32, generation: u64) {
        self.release_pointer(PointerResetReason::Released);
        let focused = self.frame_windows.windows.values()
            .filter_map(super::frame_windows::GuiFrameWindowState::window)
            .find(|window| window.has_focus())
            .cloned();
        let Some(window) = focused else {
            return self.capture_failed(surface_id, generation, "the window is not focused");
        };
        let mode = match grab_pointer(|mode| window.set_cursor_grab(mode)) {
            Ok(mode) => mode,
            Err(reason) => return self.capture_failed(surface_id, generation, reason),
        };
        let window_id = window.id();
        if let Some(state) = self.frame_windows.get_by_winit_mut(window_id) {
            state.set_pointer_captured(true);
        }
        let events = self.surface_pointers.captured(ActiveCapture { window_id, surface_id, generation });
        if mode == CursorGrabMode::Confined {
            #[cfg(target_os = "linux")]
            let grabbed = u32::try_from(window_id.into_raw()).ok().and_then(client_pointer::of_window);
            #[cfg(not(target_os = "linux"))]
            let grabbed = None;
            self.surface_pointers.confine(grabbed);
        }
        self.send_surface_pointer(events);
    }

    pub(super) fn capture_failed(&mut self, surface_id: u32, generation: u64, reason: &'static str) {
        let failed = SurfacePointerKind::Capture(PointerCaptureState::Failed(reason));
        self.send_surface_pointer([SurfacePointerEvent { surface_id, kind: failed, modifiers: 0, generation }]);
    }

    /// Let the capture go for REASON: the grab is dropped and the pointer
    /// shown before the evaluator hears of it, so a busy evaluator holds
    /// nothing. Without a capture, a surface holding a press hears the
    /// reset. Idempotent.
    pub(super) fn release_pointer(&mut self, reason: PointerResetReason) {
        let (capture, events) = self.surface_pointers.let_go(reason);
        if let Some(capture) = capture
            && let Some(state) = self.frame_windows.get_by_winit_mut(capture.window_id)
        {
            state.set_pointer_captured(false);
        }
        self.send_surface_pointer(events);
    }

    /// EVENT came to the window: motion waiting goes ahead of a key or a
    /// focus change, and the quit key, focus loss, occlusion or the
    /// window's end let a capture go at once, whatever the evaluator does.
    pub(super) fn pointer_window_event(&mut self, window_id: WindowId, event: &WindowEvent) {
        let ours = self.surface_pointers.capture.is_none_or(|capture| capture.window_id == window_id);
        let reason = escape_reason(event, self.modifier_state);
        if reason == Some(PointerResetReason::Quit) {
            self.surface_pointers.quit();
        }
        if let Some(reason) = reason
            && (ours || reason == PointerResetReason::Quit)
        {
            self.release_pointer(reason);
        }
        // Nothing waits when the release reset a capture or press.
        if matches!(event, WindowEvent::KeyboardInput { .. } | WindowEvent::Focused(false)) {
            self.flush_surface_pointer_now();
        }
    }

    /// Pointing DEVICE moved DELTA, raw: while captured, relative motion
    /// for the captured surface; nothing otherwise.
    pub(super) fn pointer_device_motion(&mut self, device: Option<DeviceId>, delta: (f64, f64)) {
        if self.surface_pointers.capture.is_none() {
            return;
        }
        let Some((dx, dy)) = self.surface_pointers.raw_motion(device, delta) else { return };
        let events = self.surface_pointers.for_capture(SurfacePointerKind::Relative { dx, dy }, self.modifiers);
        self.send_surface_pointer(events);
    }

    /// Whether the window's pointer is captured: its own motion and clicks
    /// are not Lisp's mouse events then.
    pub(super) fn pointer_captured_in(&self, window_id: WindowId) -> bool {
        self.surface_pointers.capture.is_some_and(|capture| capture.window_id == window_id)
    }
}

#[cfg(test)]
#[path = "pointer_capture/tests.rs"]
pub(super) mod tests;
