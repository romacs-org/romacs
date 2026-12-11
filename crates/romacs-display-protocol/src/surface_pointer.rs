//! The pointer over a surface, for a buffer that asked for it
//! (`romacs-surface-pointer-function`): hover, leave, buttons and wheel at a
//! place in the surface, and, while Lisp holds the pointer captured, raw
//! relative motion. Lisp reads one as the special event
//! `(romacs-surface-pointer ID KIND U V DATA MODIFIERS)`.

/// Why the display let a capture go, or told a surface to forget held
/// buttons.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PointerResetReason {
    /// The quit key (C-g) came in.
    Quit,
    /// The window lost focus.
    FocusLost,
    /// The compositor stopped showing the window.
    Occluded,
    /// The window is gone.
    Destroyed,
    /// The selected buffer or window changed, or the surface was destroyed.
    BufferChanged,
    /// Lisp released it.
    Released,
}

impl PointerResetReason {
    /// The Lisp symbol's name.
    #[must_use]
    pub fn name(self) -> &'static str {
        match self {
            Self::Quit => "quit",
            Self::FocusLost => "focus-lost",
            Self::Occluded => "occluded",
            Self::Destroyed => "destroyed",
            Self::BufferChanged => "buffer-changed",
            Self::Released => "released",
        }
    }
}

/// Where a capture stands.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PointerCaptureState {
    Active,
    Released,
    /// The capture could not be taken, and why.
    Failed(&'static str),
}

/// What happened to the pointer over a surface. U and V are the place as
/// a fraction of the surface, top-left origin, each in `[0, 1)`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum SurfacePointerKind {
    Move { u: f32, v: f32 },
    /// The pointer left the surface.
    Leave,
    /// Button 1 to 5 (left, middle, right, back, forward); no place while
    /// the pointer is captured or has left the surface that holds the press.
    Button { button: u8, pressed: bool, u: Option<f32>, v: Option<f32> },
    /// DX and DY in lines, or in pixels when PIXEL.
    Wheel { dx: f32, dy: f32, pixel: bool, u: f32, v: f32 },
    /// Raw motion while captured, in the device's own units.
    Relative { dx: f64, dy: f64 },
    Capture(PointerCaptureState),
    Reset(PointerResetReason),
}

impl SurfacePointerKind {
    /// The Lisp symbol's name: `move`, `leave`, `down`, `up`, `wheel`,
    /// `relative`, `capture` or `reset`.
    #[must_use]
    pub fn name(&self) -> &'static str {
        match self {
            Self::Move { .. } => "move",
            Self::Leave => "leave",
            Self::Button { pressed: true, .. } => "down",
            Self::Button { pressed: false, .. } => "up",
            Self::Wheel { .. } => "wheel",
            Self::Relative { .. } => "relative",
            Self::Capture(_) => "capture",
            Self::Reset(_) => "reset",
        }
    }

    /// Whether a later sample of the same kind replaces or adds to this
    /// one: motion, never a discrete event.
    #[must_use]
    pub fn is_motion(&self) -> bool {
        matches!(self, Self::Move { .. } | Self::Relative { .. })
    }
}

/// One event about the pointer over surface `surface_id`; MODIFIERS as
/// [`crate::TransportModifierBit`] masks.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SurfacePointerEvent {
    pub surface_id: u32,
    pub kind: SurfacePointerKind,
    pub modifiers: u32,
}

/// OLDER and NEWER as one sample, when they fold: the newer place of two
/// moves, the sum of two relative motions, over the same surface.
fn fold(older: SurfacePointerEvent, newer: SurfacePointerEvent) -> Option<SurfacePointerEvent> {
    if older.surface_id != newer.surface_id {
        return None;
    }
    match (older.kind, newer.kind) {
        (SurfacePointerKind::Move { .. }, SurfacePointerKind::Move { .. }) => Some(newer),
        (SurfacePointerKind::Relative { dx, dy }, SurfacePointerKind::Relative { dx: ndx, dy: ndy }) => {
            Some(SurfacePointerEvent { kind: SurfacePointerKind::Relative { dx: dx + ndx, dy: dy + ndy }, ..newer })
        }
        _ => None,
    }
}

/// At most one motion sample waiting to go: a mouse reporting at 1000 Hz
/// sends the evaluator one move or one summed relative motion a frame.
#[derive(Debug, Default)]
pub struct PendingPointer {
    waiting: Option<SurfacePointerEvent>,
}

impl PendingPointer {
    /// Take EVENT: what must go now, in order. A motion that folds into
    /// the waiting sample sends nothing; one that does not sends the
    /// waiting sample and waits itself; a discrete event sends the waiting
    /// sample, then itself.
    pub fn push(&mut self, event: SurfacePointerEvent) -> impl Iterator<Item = SurfacePointerEvent> + use<> {
        let mut out = [None, None];
        if event.kind.is_motion() {
            match self.waiting.map(|waiting| fold(waiting, event)) {
                Some(Some(folded)) => self.waiting = Some(folded),
                _ => out[0] = self.waiting.replace(event),
            }
        } else {
            out = [self.waiting.take(), Some(event)];
        }
        out.into_iter().flatten()
    }

    /// The waiting sample, now due.
    pub fn take(&mut self) -> Option<SurfacePointerEvent> {
        self.waiting.take()
    }

    /// EVENT could not go (the evaluator's queue is full): it waits again,
    /// ahead of whatever came since, folded into it; a relative motion is
    /// never lost. Motion that cannot fold gives way to the newer sample.
    pub fn retry(&mut self, event: SurfacePointerEvent) {
        self.waiting = match self.waiting {
            None => Some(event),
            Some(newer) => Some(fold(event, newer).unwrap_or(newer)),
        };
    }

    /// Whether a sample waits.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.waiting.is_none()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(surface_id: u32, kind: SurfacePointerKind) -> SurfacePointerEvent {
        SurfacePointerEvent { surface_id, kind, modifiers: 0 }
    }

    fn moved(n: u16) -> SurfacePointerEvent {
        at(7, SurfacePointerKind::Move { u: f32::from(n) / 1000.0, v: 0.5 })
    }

    #[test]
    fn a_thousand_moves_send_only_the_latest() {
        let mut pending = PendingPointer::default();
        let sent: usize = (0..1000).map(|n| pending.push(moved(n)).count()).sum();
        assert_eq!(sent, 0);
        assert_eq!(pending.take(), Some(moved(999)));
        assert!(pending.is_empty());
    }

    #[test]
    fn a_hundred_relative_motions_sum_into_one() {
        let mut pending = PendingPointer::default();
        for _ in 0..100 {
            assert_eq!(pending.push(at(7, SurfacePointerKind::Relative { dx: 1.5, dy: -0.25 })).count(), 0);
        }
        assert_eq!(pending.take(), Some(at(7, SurfacePointerKind::Relative { dx: 150.0, dy: -25.0 })));
    }

    #[test]
    fn a_discrete_event_sends_the_waiting_motion_first() {
        let down = at(7, SurfacePointerKind::Button { button: 1, pressed: true, u: Some(0.5), v: Some(0.5) });
        for discrete in [down, at(7, SurfacePointerKind::Leave), at(7, SurfacePointerKind::Reset(PointerResetReason::Quit))] {
            let mut pending = PendingPointer::default();
            assert_eq!(pending.push(moved(1)).count(), 0);
            assert_eq!(pending.push(discrete).collect::<Vec<_>>(), [moved(1), discrete]);
            assert!(pending.is_empty());
        }
    }

    #[test]
    fn motion_over_another_surface_or_of_another_kind_does_not_fold() {
        let mut pending = PendingPointer::default();
        let _ = pending.push(moved(1));
        let other = at(8, SurfacePointerKind::Move { u: 0.0, v: 0.0 });
        assert_eq!(pending.push(other).collect::<Vec<_>>(), [moved(1)]);
        let relative = at(8, SurfacePointerKind::Relative { dx: 1.0, dy: 1.0 });
        assert_eq!(pending.push(relative).collect::<Vec<_>>(), [other]);
        assert_eq!(pending.take(), Some(relative));
    }

    #[test]
    fn a_relative_motion_that_could_not_go_is_kept() {
        let mut pending = PendingPointer::default();
        let _ = pending.push(at(7, SurfacePointerKind::Relative { dx: 2.0, dy: 0.0 }));
        let unsent = pending.take().unwrap();
        let _ = pending.push(at(7, SurfacePointerKind::Relative { dx: 3.0, dy: 1.0 }));
        pending.retry(unsent);
        assert_eq!(pending.take(), Some(at(7, SurfacePointerKind::Relative { dx: 5.0, dy: 1.0 })));
        pending.retry(unsent);
        assert_eq!(pending.take(), Some(unsent));
    }

    #[test]
    fn kinds_are_named_as_lisp_reads_them() {
        let names: Vec<_> = [
            SurfacePointerKind::Move { u: 0.0, v: 0.0 },
            SurfacePointerKind::Leave,
            SurfacePointerKind::Button { button: 1, pressed: true, u: None, v: None },
            SurfacePointerKind::Button { button: 1, pressed: false, u: None, v: None },
            SurfacePointerKind::Wheel { dx: 0.0, dy: 1.0, pixel: false, u: 0.0, v: 0.0 },
            SurfacePointerKind::Relative { dx: 0.0, dy: 0.0 },
            SurfacePointerKind::Capture(PointerCaptureState::Active),
            SurfacePointerKind::Reset(PointerResetReason::FocusLost),
        ]
        .iter()
        .map(SurfacePointerKind::name)
        .collect();
        assert_eq!(names, ["move", "leave", "down", "up", "wheel", "relative", "capture", "reset"]);
    }
}
