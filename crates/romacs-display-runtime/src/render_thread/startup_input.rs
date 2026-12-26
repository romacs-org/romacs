//! What is typed at a window while its GPU starts, kept for replay.
//!
//! The window takes the keyboard before it can handle an event, so its
//! keys, input method, modifiers and focus wait here in arrival order.
//! Pointer events do not: the layout their positions name is not drawn yet.
use winit::event::WindowEvent;

#[derive(Default)]
pub(super) struct StartupInput(Vec<WindowEvent>);

impl StartupInput {
    /// Keep EVENT if it is keyboard input.
    pub(super) fn hold(&mut self, event: WindowEvent) {
        let keep = match event {
            // X11 opens a window with a loss of the focus it never had.
            WindowEvent::Focused(false) => self.0.contains(&WindowEvent::Focused(true)),
            WindowEvent::Focused(true) | WindowEvent::ModifiersChanged(_)
            | WindowEvent::KeyboardInput { .. } | WindowEvent::Ime(_) => true,
            _ => false,
        };
        if keep { self.0.push(event); }
    }

    /// The events held, in order, telling the window's focus once. They
    /// tell it themselves if any gained it. If none did, a window that
    /// HAS FOCUS gained it before the first of them.
    pub(super) fn into_events(mut self, has_focus: bool) -> Vec<WindowEvent> {
        if has_focus && !self.0.contains(&WindowEvent::Focused(true)) {
            self.0.insert(0, WindowEvent::Focused(true));
        }
        self.0
    }
}

#[cfg(test)]
mod tests;
