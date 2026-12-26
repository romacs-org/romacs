//! A finger's steps on a touchpad come faster than frames. Those that wait
//! for the evaluator together are one step, laid out and drawn once.
use romacs_display_runtime::thread_comm::{InputEvent, PointerAction, PositionedPointerInput, ScrollDelta};
use std::collections::VecDeque;

/// EVENT's pixels, with what must be alike for another step to go on from
/// it: the frame it is on and its modifiers.
fn step(event: &mut InputEvent) -> Option<((u64, u32), &mut ScrollDelta)> {
    match event {
        InputEvent::Tracked { event, .. } => step(event),
        InputEvent::PositionedPointer(PositionedPointerInput {
            position, action: PointerAction::Scroll { delta: delta @ ScrollDelta::Pixels { .. }, modifiers }, ..
        }) => Some(((position.target_frame_id, *modifiers), delta)),
        _ => None,
    }
}

/// A step of A and then B, None where the finger turned back between them:
/// a step's whole lines go the way its pixels do.
fn sum(a: ScrollDelta, b: ScrollDelta) -> Option<ScrollDelta> {
    let (ScrollDelta::Pixels { x, y, lines: [across, along] }, ScrollDelta::Pixels { x: dx, y: dy, lines: [more_across, more_along] }) = (a, b) else { return None };
    (x * dx >= 0.0 && y * dy >= 0.0)
        .then_some(ScrollDelta::Pixels { x: x + dx, y: y + dy, lines: [across + more_across, along + more_along] })
}

/// EVENT joins QUEUE, a step in the one just before it if it goes on from it.
pub fn enqueue(queue: &mut VecDeque<InputEvent>, mut event: InputEvent) {
    if let (Some((place, delta)), Some((last_place, last))) = (step(&mut event), queue.back_mut().and_then(step))
        && place == last_place && let Some(both) = sum(*last, *delta)
    {
        *last = both;
    } else {
        queue.push_back(event);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use romacs_display_runtime::thread_comm::{PointerPosition, PointerTarget};

    fn scroll(frame: u64, modifiers: u32, delta: ScrollDelta) -> InputEvent {
        let event = InputEvent::PositionedPointer(PositionedPointerInput {
            position: PointerPosition { x: 40.0, y: 50.0, target_frame_id: frame, root_frame_id: 0 },
            target: PointerTarget::Presented { presentation: 1 },
            action: PointerAction::Scroll { delta, modifiers },
        });
        InputEvent::Tracked { delivery: romacs_display_protocol::input_progress::InputDelivery::new(), event: Box::new(event) }
    }

    /// Steps that wait together are one, and nothing else is: not a wheel's
    /// turns, one the other way, on another frame, under a modifier, or
    /// past a key.
    #[test]
    fn steps_that_wait_together_are_one() {
        let pixels = |y, line| ScrollDelta::Pixels { x: 0.0, y, lines: [0.0, line] };
        let key = InputEvent::Key { key: romacs_display_runtime::host_types::FrontendKey::Character('a'), modifiers: 0, pressed: true, emacs_frame_id: 1 };
        let mut queue = VecDeque::new();
        for event in [
            scroll(1, 0, pixels(-20.0, 0.0)), scroll(1, 0, pixels(-31.0, -1.0)), scroll(1, 0, pixels(-4.0, 0.0)),
            scroll(1, 0, pixels(6.0, 0.0)), scroll(2, 0, pixels(7.0, 0.0)), scroll(2, 1, pixels(8.0, 0.0)),
            key, scroll(2, 1, pixels(9.0, 0.0)),
            scroll(1, 0, ScrollDelta::Lines { x: 0.0, y: 1.0 }), scroll(1, 0, ScrollDelta::Lines { x: 0.0, y: 1.0 }),
        ] {
            enqueue(&mut queue, event);
        }
        let deltas: Vec<_> = queue.iter_mut().map(|event| step(event).map(|(_, delta)| *delta)).collect();
        assert_eq!(deltas, [
            Some(pixels(-55.0, -1.0)), Some(pixels(6.0, 0.0)), Some(pixels(7.0, 0.0)), Some(pixels(8.0, 0.0)),
            None, Some(pixels(9.0, 0.0)), None, None,
        ]);
    }
}
