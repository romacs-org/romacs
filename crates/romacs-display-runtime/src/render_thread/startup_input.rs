//! What is typed at a window while its GPU starts, kept for replay.
//!
//! The window takes the keyboard before it can handle an event, so its
//! keys, input method, modifiers and focus wait here in arrival order.
//! Pointer events do not: the layout their positions name is not drawn yet.
use crate::thread_comm::Arrival;
use winit::event::WindowEvent;

#[derive(Default)]
pub(super) struct StartupInput(Vec<(WindowEvent, Arrival)>);

impl StartupInput {
    /// Keep EVENT, which came at ARRIVAL, if it is keyboard input.
    pub(super) fn hold(&mut self, event: WindowEvent, arrival: Arrival) {
        let keep = match event {
            // X11 opens a window with a loss of the focus it never had.
            WindowEvent::Focused(false) => self.tells_gain(),
            WindowEvent::Focused(true) | WindowEvent::ModifiersChanged(_)
            | WindowEvent::KeyboardInput { .. } | WindowEvent::Ime(_) => true,
            _ => false,
        };
        if keep { self.0.push((event, arrival)); }
    }

    /// Whether the window gained the focus in these events. One focused
    /// without that was so before the first of them.
    pub(super) fn tells_gain(&self) -> bool {
        self.0.iter().any(|(event, _)| *event == WindowEvent::Focused(true))
    }

    /// The events held, in order.
    pub(super) fn into_events(self) -> Vec<(WindowEvent, Arrival)> {
        self.0
    }
}

#[cfg(test)]
mod tests;
