//! The pointer over surfaces, for Lisp (`romacs-surface-pointer-function`):
//! which surface it hovers, which holds a press, what waits to go, and the
//! capture (`pointer_capture.rs`). Events go to the evaluator as
//! [`InputEvent::SurfacePointer`]; motion waits in [`PendingPointer`] and
//! goes at most once a [`FLUSH_INTERVAL`], so a 1000 Hz mouse sends a
//! frame's worth, not a thousand.

use super::RenderApp;
use crate::thread_comm::InputEvent;
use romacs_display_protocol::frame_time::EventTime;
use romacs_display_protocol::surface_pointer::{
    PendingPointer, PointerCaptureState, PointerResetReason, SurfacePointerEvent, SurfacePointerKind,
};
use winit::window::WindowId;

/// The least time between two motion samples sent: 240 a second.
const FLUSH_INTERVAL: std::time::Duration = std::time::Duration::from_micros(4167);

/// What the evaluator asks of surface pointers (`ConfigCommand::Pointer`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum PointerCommand {
    /// Whether the pointer over a surface goes to Lisp: the selected
    /// buffer has a `romacs-surface-pointer-function`.
    Subscribe(bool),
    /// Capture the pointer for surface `surface_id`: raw relative motion.
    Capture { surface_id: u32 },
    /// Let any capture go, for the reason given.
    Release(PointerResetReason),
}

/// A capture held: the window whose pointer is grabbed, and the surface
/// its events go to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct ActiveCapture {
    pub window_id: WindowId,
    pub surface_id: u32,
}

/// A surface under the pointer that Lisp gets the pointer of: its id and
/// the place in it, as a fraction.
pub(super) type LispHit = (u32, f32, f32);

/// The render thread's surface pointer state.
#[derive(Debug, Default)]
pub(super) struct SurfacePointers {
    /// Whether the pointer over surfaces goes to Lisp.
    pub subscribed: bool,
    pending: PendingPointer,
    /// When motion last went.
    last_flush: Option<EventTime>,
    /// The surface the pointer is over, of those Lisp gets.
    hovered: Option<u32>,
    /// The surface holding each button's press, buttons 1 to 5: its
    /// release goes there wherever the pointer is.
    pressed: [Option<u32>; 5],
    pub capture: Option<ActiveCapture>,
    /// The buttons Lisp's mouse saw go down and not yet up: each one's
    /// release goes to Lisp even after a capture began, so a handler that
    /// captures on `down` leaves no press held in the command loop.
    lisp_held: Vec<u8>,
}

fn event(surface_id: u32, kind: SurfacePointerKind, modifiers: u32) -> SurfacePointerEvent {
    SurfacePointerEvent { surface_id, kind, modifiers }
}

impl SurfacePointers {
    /// The pointer moved, now over HIT or no surface Lisp gets: a leave
    /// for the one it left, a move over the one it is over.
    pub fn hover(&mut self, hit: Option<LispHit>, modifiers: u32) -> Vec<SurfacePointerEvent> {
        let mut out = Vec::new();
        let over = hit.map(|(id, ..)| id);
        if let Some(left) = self.hovered.filter(|&left| Some(left) != over) {
            out.extend(self.pending.push(event(left, SurfacePointerKind::Leave, modifiers)));
        }
        self.hovered = over;
        if let Some((id, u, v)) = hit {
            out.extend(self.pending.push(event(id, SurfacePointerKind::Move { u, v }, modifiers)));
        }
        out
    }

    /// BUTTON went down or up (PRESSED) over HIT: a press goes to the
    /// surface under it, which then holds it; its release goes there too,
    /// with no place once the pointer has left it.
    pub fn button(&mut self, hit: Option<LispHit>, button: u8, pressed: bool, modifiers: u32) -> Vec<SurfacePointerEvent> {
        let Some(held) = usize::from(button).checked_sub(1).and_then(|index| self.pressed.get_mut(index)) else { return Vec::new() };
        let holder = if pressed { None } else { held.take() };
        let Some(surface) = holder.or(hit.map(|(id, ..)| id)) else { return Vec::new() };
        if pressed {
            *held = Some(surface);
        }
        let place = hit.filter(|&(id, ..)| id == surface);
        let kind = SurfacePointerKind::Button { button, pressed, u: place.map(|(_, u, _)| u), v: place.map(|(.., v)| v) };
        self.pending.push(event(surface, kind, modifiers)).collect()
    }

    /// A wheel turned DX, DY lines over HIT.
    pub fn wheel(&mut self, (id, u, v): LispHit, (dx, dy): (f32, f32), modifiers: u32) -> Vec<SurfacePointerEvent> {
        self.pending.push(event(id, SurfacePointerKind::Wheel { dx, dy, u, v }, modifiers)).collect()
    }

    /// While captured: KIND goes to the captured surface, whatever is under
    /// the pointer.
    pub fn for_capture(&mut self, kind: SurfacePointerKind, modifiers: u32) -> Vec<SurfacePointerEvent> {
        match self.capture {
            Some(capture) => self.pending.push(event(capture.surface_id, kind, modifiers)).collect(),
            None => Vec::new(),
        }
    }

    /// CAPTURE is taken: it is told so.
    pub fn captured(&mut self, capture: ActiveCapture) -> Vec<SurfacePointerEvent> {
        self.capture = Some(capture);
        self.pressed = [None; 5];
        let active = SurfacePointerKind::Capture(PointerCaptureState::Active);
        self.pending.push(event(capture.surface_id, active, 0)).collect()
    }

    /// Let go for REASON: the captured surface hears the reset and that
    /// its capture was released; without a capture, each surface holding a
    /// press hears the reset, as its release will not come.
    pub fn let_go(&mut self, reason: PointerResetReason) -> (Option<ActiveCapture>, Vec<SurfacePointerEvent>) {
        let capture = self.capture.take();
        let mut holders = Vec::new();
        for id in std::mem::take(&mut self.pressed).into_iter().flatten() {
            if !holders.contains(&id) {
                holders.push(id);
            }
        }
        let surfaces = capture.map_or(holders, |capture| vec![capture.surface_id]);
        let mut out = Vec::new();
        for surface in surfaces {
            out.extend(self.pending.push(event(surface, SurfacePointerKind::Reset(reason), 0)));
        }
        if let Some(capture) = capture {
            out.extend(self.pending.push(event(capture.surface_id, SurfacePointerKind::Capture(PointerCaptureState::Released), 0)));
        }
        (capture, out)
    }

    /// BUTTON went down or up (PRESSED) as Lisp's mouse event.
    pub fn lisp_button(&mut self, button: u8, pressed: bool) {
        self.lisp_held.retain(|&held| held != button);
        if pressed {
            self.lisp_held.push(button);
        }
    }

    /// BUTTON came up while captured: whether Lisp's mouse saw it go down,
    /// before the capture, and so gets this release too.
    pub fn lisp_release_while_captured(&mut self, button: u8) -> bool {
        let held = self.lisp_held.contains(&button);
        self.lisp_button(button, false);
        held
    }

    /// Lisp stopped asking: what waits and what was hovered or held is
    /// forgotten. A capture stays until it is released.
    pub fn unsubscribe(&mut self) {
        self.subscribed = false;
        self.hovered = None;
        self.pressed = [None; 5];
        if self.capture.is_none() {
            let _ = self.pending.take();
        }
    }

    /// The waiting motion, when it is due at NOW.
    pub fn take_due(&mut self, now: EventTime) -> Option<SurfacePointerEvent> {
        if self.pending.is_empty() || self.last_flush.is_some_and(|last| now < last.plus(FLUSH_INTERVAL)) {
            return None;
        }
        self.last_flush = Some(now);
        self.pending.take()
    }

    /// The waiting motion, now: before an event of another kind.
    pub fn take(&mut self) -> Option<SurfacePointerEvent> {
        self.pending.take()
    }

    /// When the waiting motion is due, if one waits.
    pub fn deadline(&self) -> Option<EventTime> {
        if self.pending.is_empty() {
            return None;
        }
        self.last_flush.map(|last| last.plus(FLUSH_INTERVAL))
    }

    /// EVENT, motion, could not go: it waits again.
    pub fn retry(&mut self, event: SurfacePointerEvent) {
        self.pending.retry(event);
    }
}

impl RenderApp {
    /// What the evaluator asked of surface pointers.
    pub(super) fn handle_pointer_command(&mut self, command: PointerCommand) {
        match command {
            PointerCommand::Subscribe(true) => self.surface_pointers.subscribed = true,
            PointerCommand::Subscribe(false) => self.surface_pointers.unsubscribe(),
            PointerCommand::Capture { surface_id } => self.capture_pointer(surface_id),
            PointerCommand::Release(reason) => self.release_pointer(reason),
        }
    }

    /// Send EVENTS to the evaluator in order. Motion never waits on a full
    /// queue: it waits in the pending sample instead, and a relative motion
    /// is summed, never lost.
    pub(super) fn send_surface_pointer(&mut self, events: impl IntoIterator<Item = SurfacePointerEvent>) {
        for pointer in events {
            if pointer.kind.is_motion() {
                if let Err(crossbeam_channel::TrySendError::Full(InputEvent::SurfacePointer(unsent))) =
                    self.comms.input_tx.try_send(InputEvent::SurfacePointer(pointer))
                {
                    self.surface_pointers.retry(unsent);
                }
            } else {
                self.comms.send_input(InputEvent::SurfacePointer(pointer));
            }
        }
    }

    /// The loop is about to wait: the motion waiting goes, if it is due.
    pub(super) fn flush_surface_pointer(&mut self, now: EventTime) {
        let due = self.surface_pointers.take_due(now);
        self.send_surface_pointer(due);
    }

    /// The motion waiting goes now, ahead of another kind of input.
    pub(super) fn flush_surface_pointer_now(&mut self) {
        let waiting = self.surface_pointers.take();
        self.send_surface_pointer(waiting);
    }
}

#[cfg(test)]
#[path = "surface_pointer/tests.rs"]
pub(super) mod tests;
