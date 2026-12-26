//! A finger's movement on a touchpad, one step from its input to the next
//! frame. Its samples come faster than frames: those over one place that
//! go one way along one axis add up, and what comes before the last step
//! is on its way to the screen waits for that, so each frame shows one.
use romacs_display_runtime::thread_comm::{InputEvent, PointerAction, PositionedPointerInput, ScrollDelta};
use std::collections::VecDeque;

/// Whether X and Y pixels with their whole LINES turn the wheel up or down
/// rather than across: by the axis with a whole line, Y's first, else by
/// the one they go furthest on.
#[must_use]
pub fn vertical([x, y]: [f32; 2], [across, along]: [f32; 2]) -> bool {
    y != 0.0 || (along != 0.0 && x == 0.0 && along.abs() >= across.abs())
}

/// A sample's movement on the one axis it scrolls, None where it scrolls
/// nothing. Decided for each sample: X11 sends each axis as its own, and
/// what waits together must scroll as it would one by one.
fn on_its_axis(delta: ScrollDelta) -> Option<ScrollDelta> {
    let ScrollDelta::Pixels { x, y, lines } = delta else { return Some(delta) };
    if vertical(lines, [x, y]) { return Some(ScrollDelta::Pixels { x: 0.0, y, lines: [0.0, lines[1]] }); }
    // Text goes across by whole lines alone.
    (lines[0] != 0.0).then_some(ScrollDelta::Pixels { x, y: 0.0, lines: [lines[0], 0.0] })
}

/// Two movements on their axes: one if they go the same way, `Err` where
/// neither may pass the other: the finger turned back. That is no sum, as
/// the way there can stop short at an end of the text and the way back not.
fn sum(a: ScrollDelta, b: ScrollDelta) -> Result<Option<ScrollDelta>, ()> {
    let (ScrollDelta::Pixels { x, y, lines: [across, along] }, ScrollDelta::Pixels { x: dx, y: dy, lines: [more_across, more_along] }) = (a, b) else { return Err(()) };
    if (y == 0.0) != (dy == 0.0) { return Ok(None); }
    if x * dx < 0.0 || y * dy < 0.0 { return Err(()); }
    Ok(Some(ScrollDelta::Pixels { x: x + dx, y: y + dy, lines: [across + more_across, along + more_along] }))
}

fn pointer(event: &mut InputEvent) -> Option<&mut PositionedPointerInput> {
    match event {
        InputEvent::Tracked { event, .. } => pointer(event),
        InputEvent::PositionedPointer(input) => Some(input),
        _ => None,
    }
}

/// EVENT as a finger's sample: where it is, its modifiers and its movement.
fn step(event: &mut InputEvent) -> Option<(&mut PositionedPointerInput, u32, ScrollDelta)> {
    let input = pointer(event)?;
    let PointerAction::Scroll { delta: delta @ ScrollDelta::Pixels { .. }, modifiers } = input.action else { return None };
    Some((input, modifiers, delta))
}

/// EVENT joins QUEUE. A finger's sample adds to the step it goes on from,
/// past steps on the other axis; a move to where that step already is
/// (`AppKit` sends one with each sample) says nothing.
pub fn enqueue(queue: &mut VecDeque<InputEvent>, mut event: InputEvent) {
    if let Some(&mut PositionedPointerInput { position, action: PointerAction::Move { .. }, .. }) = pointer(&mut event)
        && queue.back_mut().and_then(step).is_some_and(|(last, ..)| last.position == position) { return; }
    if let Some((input, modifiers, delta)) = step(&mut event) {
        let Some(delta) = on_its_axis(delta) else { return };
        input.action = PointerAction::Scroll { delta, modifiers };
        for waiting in queue.iter_mut().rev() {
            let Some((last, held, before)) = step(waiting) else { break };
            if (last.position, held) != (input.position, modifiers) { break; }
            match sum(before, delta) {
                Ok(None) => {}
                Err(()) => break,
                Ok(Some(delta)) => {
                    (last.target, last.action) = (input.target, PointerAction::Scroll { delta, modifiers });
                    return;
                }
            }
        }
    }
    queue.push_back(event);
}

/// What a finger moved since the last step a command took, kept from the
/// loop's queue until that step's frame is on its way to the screen.
#[derive(Default)]
pub struct Finger {
    stepped: bool,
    held: VecDeque<InputEvent>,
}

impl Finger {
    /// A command takes EVENT now.
    pub fn taken(&mut self, event: &mut InputEvent) { self.stepped |= step(event).is_some(); }

    /// Keep back QUEUE's steps while the last one's frame is DUE. Anything
    /// else that waits behind them takes them along at once, in order.
    pub fn hold(&mut self, queue: &mut VecDeque<InputEvent>, due: bool) {
        if self.stepped && due && queue.iter_mut().all(|event| step(event).is_some()) { self.held.append(queue); }
    }

    /// What was held goes back before what came to QUEUE meanwhile, which
    /// adds to it. The last step's frame is still DUE, or on its way.
    pub fn release(&mut self, queue: &mut VecDeque<InputEvent>, due: bool) {
        self.stepped &= due;
        if self.held.is_empty() { return; }
        let came = std::mem::replace(queue, std::mem::take(&mut self.held));
        for event in came { enqueue(queue, event); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use romacs_display_runtime::thread_comm::{PointerPosition, PointerTarget};

    /// What waits, as a table can say it: a pointer's place (x, frame,
    /// modifiers) with pixels across and along and their whole lines, a
    /// wheel's lines, a move to a place, and a key.
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum In { Finger((i32, u64, u32), [i32; 2], [i32; 2]), Wheel(i32), Move((i32, u64)), Key }
    use In::{Finger as F, Key, Move, Wheel};

    const HERE: (i32, u64, u32) = (40, 1, 0);

    fn event(what: In) -> InputEvent {
        let at = |x, frame, action| InputEvent::PositionedPointer(PositionedPointerInput {
            position: PointerPosition { x: px(x), y: 50.0, target_frame_id: frame, root_frame_id: 0 },
            target: PointerTarget::Presented { presentation: 1 }, action,
        });
        let event = match what {
            F((x, frame, modifiers), [across, along], lines) => at(x, frame, PointerAction::Scroll {
                delta: ScrollDelta::Pixels { x: px(across), y: px(along), lines: lines.map(px) }, modifiers }),
            Wheel(lines) => at(40, 1, PointerAction::Scroll { delta: ScrollDelta::Lines { x: 0.0, y: px(lines) }, modifiers: 0 }),
            Move((x, frame)) => at(x, frame, PointerAction::Move { modifiers: 0 }),
            Key => InputEvent::Key { key: romacs_display_runtime::host_types::FrontendKey::Character('a'), modifiers: 0, pressed: true, emacs_frame_id: 1 },
        };
        InputEvent::Tracked { delivery: romacs_display_protocol::input_progress::InputDelivery::new(), event: Box::new(event) }
    }
    fn px(whole: i32) -> f32 { romacs_display_protocol::px::signed(i64::from(whole)) }

    fn read(queue: &VecDeque<InputEvent>) -> Vec<In> {
        let whole = romacs_display_protocol::px::whole;
        queue.clone().iter_mut().map(|event| {
            let Some(&mut PositionedPointerInput { position, action, .. }) = pointer(event) else { return Key };
            match action {
                PointerAction::Scroll { delta: ScrollDelta::Pixels { x, y, lines }, modifiers } =>
                    F((whole(position.x), position.target_frame_id, modifiers), [x, y].map(whole), lines.map(whole)),
                PointerAction::Scroll { delta: ScrollDelta::Lines { y, .. }, .. } => Wheel(whole(y)),
                _ => Move((whole(position.x), position.target_frame_id)),
            }
        }).collect()
    }

    fn along(y: i32) -> In { F(HERE, [0, y], [0, 0]) }

    #[test]
    fn a_finger_s_samples_are_one_step() {
        for (what, came, waits) in [
            ("one way", vec![along(-20), F(HERE, [0, -31], [0, -1]), along(-4)], vec![F(HERE, [0, -55], [0, -1])]),
            ("and back", vec![along(-20), along(6), along(5)], vec![along(-20), along(11)]),
            ("over another window of the frame", vec![along(5), F((90, 1, 0), [0, 5], [0, 0])], vec![along(5), F((90, 1, 0), [0, 5], [0, 0])]),
            ("on another frame, under a modifier", vec![along(5), F((40, 2, 0), [0, 5], [0, 0]), F((40, 2, 1), [0, 5], [0, 0])],
                vec![along(5), F((40, 2, 0), [0, 5], [0, 0]), F((40, 2, 1), [0, 5], [0, 0])]),
            ("past a key, a wheel's turns", vec![along(5), Key, along(5), Wheel(1), Wheel(1), along(5)], vec![along(5), Key, along(5), Wheel(1), Wheel(1), along(5)]),
            ("AppKit's moves between them", vec![Move((40, 1)), along(5), Move((40, 1)), along(5), Move((40, 1))], vec![Move((40, 1)), along(10)]),
            ("a move elsewhere", vec![along(5), Move((41, 1)), along(5)], vec![along(5), Move((41, 1)), along(5)]),
            ("X11's axes, each its own", vec![along(-15), F(HERE, [20, 0], [0, 0])], vec![along(-15)]),
            ("the other way round", vec![F(HERE, [20, 0], [0, 0]), along(-15)], vec![along(-15)]),
            ("one that is across as a whole", vec![along(-15), F(HERE, [20, -9], [0, 0]), along(-3)], vec![along(-18)]),
            ("lines across between them", vec![along(-15), F(HERE, [60, 0], [1, 0]), along(-15), F(HERE, [50, 0], [1, 0])], vec![along(-30), F(HERE, [110, 0], [2, 0])]),
        ] {
            let mut queue = VecDeque::new();
            for sample in came { enqueue(&mut queue, event(sample)); }
            assert_eq!(read(&queue), waits, "{what}");
        }
    }

    /// While a step's frame is due the next one grows; a key takes it along.
    #[test]
    fn a_frame_shows_one_step() {
        let (mut finger, mut queue) = (Finger::default(), VecDeque::new());
        // What comes in a pass, whether the last step's frame is still due, and what commands take.
        for (came, due, taken) in [
            (vec![along(3)], false, vec![along(3)]),
            (vec![along(4), Move((40, 1))], true, vec![]),
            (vec![along(5)], true, vec![]),
            (vec![], true, vec![]),
            (vec![along(6)], false, vec![along(15)]),
            (vec![along(7)], true, vec![]),
            (vec![along(8), Key], true, vec![along(15), Key]),
            (vec![along(9)], true, vec![]),
            (vec![], false, vec![along(9)]),
            (vec![], false, vec![]),
            (vec![Key], true, vec![Key]),
            (vec![along(1)], true, vec![along(1)]),
        ] {
            finger.release(&mut queue, due);
            for &sample in &came { enqueue(&mut queue, event(sample)); }
            let mut got = VecDeque::new();
            loop {
                finger.hold(&mut queue, due);
                let Some(mut event) = queue.pop_front() else { break };
                finger.taken(&mut event);
                got.push_back(event);
            }
            assert_eq!(read(&got), taken, "{came:?}, due {due}");
        }
    }
}
