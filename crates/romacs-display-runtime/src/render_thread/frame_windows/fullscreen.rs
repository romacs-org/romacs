//! A frame's `fullscreen` parameter on its native window: the same winit
//! requests on Wayland and X11, kept while the window is still to be made.

use romacs_display_protocol::FrameFullscreen;
use winit::monitor::Fullscreen;
use winit::window::Window;

use super::GuiFrameWindowState;

/// What STATE asks of a native window: its fullscreen mode, and whether it
/// is maximized when that is not left to fullscreen.
pub(super) fn native_request(state: FrameFullscreen) -> (Option<Fullscreen>, Option<bool>) {
    match state {
        FrameFullscreen::Full => (Some(Fullscreen::Borderless(None)), None),
        FrameFullscreen::Maximized => (None, Some(true)),
        FrameFullscreen::Off => (None, Some(false)),
    }
}

/// Ask WINDOW for STATE.
pub(super) fn apply(state: FrameFullscreen, window: &dyn Window) {
    let (fullscreen, maximized) = native_request(state);
    window.set_fullscreen(fullscreen);
    if let Some(maximized) = maximized {
        window.set_maximized(maximized);
    }
}

impl GuiFrameWindowState {
    /// Show this frame as STATE: now when its window exists, else once it
    /// is made.
    pub(in crate::render_thread) fn set_fullscreen(&mut self, state: FrameFullscreen) {
        self.fullscreen = state;
        if let Some(window) = self.window() {
            apply(state, window.as_ref());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// fullboth and fullscreen go borderless on the current monitor,
    /// maximized and nil leave fullscreen and set maximized.
    #[test]
    fn each_state_names_one_native_request() {
        assert!(matches!(native_request(FrameFullscreen::Full), (Some(Fullscreen::Borderless(None)), None)));
        assert!(matches!(native_request(FrameFullscreen::Maximized), (None, Some(true))));
        assert!(matches!(native_request(FrameFullscreen::Off), (None, Some(false))));
    }

    /// A window still to be made keeps the state for when it is.
    #[test]
    fn a_pending_window_keeps_the_state() {
        let mut window = GuiFrameWindowState::pending(7, 800, 600, String::new());
        window.set_fullscreen(FrameFullscreen::Full);
        assert_eq!(window.fullscreen, FrameFullscreen::Full);
    }
}
