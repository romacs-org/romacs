use super::*;
use crate::render_thread::frame_sched::{FrameCoordinator, FrameTick, LoopWake, PacingAction, SubmissionResult, frame_interval};
use crate::render_thread::motion_clock::LOOP_RATE;
use romacs_display_protocol::frame_time::observe_platform_now;
use romacs_motion::{Cast, Cell, Film, Frame};
use std::num::NonZeroU16;
use std::sync::Arc;
use std::time::Duration;

const ID: NativeWindowId = NativeWindowId(1);
const SECOND: Duration = Duration::from_secs(1);
/// How late a wake is.
const LATE: Duration = Duration::from_micros(300);

/// A window showing films on an HZ display, every wake a little late.
struct Window {
    coordinator: FrameCoordinator,
    play: FilmPlay,
    cast: Cast,
    /// What else moves in it.
    beside: Motion,
    allows: bool,
    hz: NonZeroU16,
    began: EventTime,
    now: EventTime,
    /// When each frame was drawn, and the pictures it showed.
    drawn: Vec<(Duration, Vec<usize>)>,
}

impl Window {
    /// One that shows a film of each of HOLDS and has drawn its first frame.
    fn new(hz: u16, holds: &[&[u64]]) -> Self {
        let mut cast = Cast::default();
        for holds in holds { cast.show(&film(holds), Cell { width: 8, height: 16 }, 0); }
        let now = observe_platform_now();
        let mut window = Self { coordinator: FrameCoordinator::new(), play: FilmPlay::default(), cast, beside: Motion::default(),
                                allows: true, hz: NonZeroU16::new(hz).unwrap(), began: now, now, drawn: vec![] };
        window.draw();
        window
    }

    fn draw(&mut self) {
        let tick = FrameTick { frame_time: self.now, estimated_interval: frame_interval(self.hz) };
        let plan = self.coordinator.begin_frame(ID, tick);
        let (grid, at) = self.coordinator.films_at(ID, tick, self.hz);
        let shown = if self.play.moves(self.allows) { self.cast.play(grid, at) } else { self.cast.rest(grid, at) };
        self.play.change = shown.next.map(|next| self.now.plus(next.saturating_sub(at)));
        self.drawn.push((self.now.saturating_since(self.began), shown.pictures));
        self.coordinator.finish_frame(ID, &plan, SubmissionResult::Submitted, self.now);
    }

    /// Run the loop for SPAN: the frames drawn.
    fn run(&mut self, span: Duration) -> Vec<(Duration, Vec<usize>)> {
        let (end, before) = (self.now.plus(span), self.drawn.len());
        loop {
            let motion = self.play.motion(self.allows).and(self.beside);
            let asked = self.coordinator.pace_motion(ID, motion, || self.hz, self.now) == PacingAction::RequestRedraw;
            let service = self.coordinator.service_deadlines(self.now);
            match service.wake {
                _ if asked || !service.redraw.is_empty() => self.draw(),
                LoopWake::At(at) if at.event_time() < end => self.now = at.event_time().plus(LATE),
                _ => break,
            }
        }
        self.now = self.now.max(end);
        self.drawn[before..].to_vec()
    }
}

/// A film of one column, another picture for each of HOLDS milliseconds.
fn film(holds: &[u64]) -> Arc<Film> {
    let frames: Vec<_> = (0..).zip(holds).map(|(at, &ms)| Frame { hold: Duration::from_millis(ms), samples: vec![at] }).collect();
    Arc::new(Film::new(1, Cell { width: 1, height: 1 }, &frames, 0).unwrap())
}

/// On every display a frame is drawn at each change, on its own refresh and
/// at no other time.
#[test]
fn a_frame_is_drawn_when_a_picture_changes_and_at_no_other_time() {
    for hz in [60, 75, 144, 165] {
        let mut window = Window::new(hz, &[&[60, 130, 400], &[90, 90]]);
        let (grid, _) = window.coordinator.films_at(ID, FrameTick { frame_time: window.now, estimated_interval: SECOND }, window.hz);
        let pictures = |tick| window.cast.play(grid, grid.start(tick)).pictures;
        let expected: Vec<_> = (1..4 * u64::from(hz)).take_while(|&tick| grid.start(tick) < SECOND * 4).filter(|&tick| pictures(tick) != pictures(tick - 1))
            .map(|tick| (grid.start(tick) + LATE, pictures(tick))).collect();
        assert!(expected.len() > 40);
        assert_eq!(window.run(SECOND * 4), expected, "{hz} Hz");
    }
}

/// Films and a loop beside them share their frames.
#[test]
fn films_draw_in_the_frames_of_what_moves_beside_them() {
    for hz in [60, 75, 144, 165] {
        let frames = |holds: &[&[u64]]| {
            let mut window = Window::new(hz, holds);
            window.beside = Motion::looping(LOOP_RATE);
            window.run(SECOND * 2).len()
        };
        assert_eq!(frames(&[&[60, 130, 400], &[90, 90]]), frames(&[]), "{hz} Hz");
    }
}

/// Unfocused, occluded or where motion is reduced, a window wakes for no
/// film, and a frame drawn for something else shows the stills. Allowed
/// again, they are drawn moving at once.
#[test]
fn films_held_still_ask_for_nothing_and_go_on_at_once() {
    type Hold = fn(&mut Window, bool);
    let hold: [(&str, Hold); 3] = [
        ("unfocused", |window, moves| window.play.focus(moves)),
        ("occluded", |window, moves| { window.play.occlude(!moves); window.coordinator.set_occluded(ID, !moves); }),
        ("reduced", |window, moves| window.allows = moves),
    ];
    for (how, set) in hold {
        for redrawn in [true, false] {
            let mut window = Window::new(60, &[&[40, 5000]]);
            assert_eq!(window.run(SECOND).len(), 1);
            set(&mut window, false);
            if redrawn { window.draw(); assert_eq!(window.drawn.last().unwrap().1, [0], "{how}: the still"); }
            assert_eq!(window.run(SECOND * 60).len(), 0, "{how}: no wake");
            set(&mut window, true);
            let resumed = window.now.saturating_since(window.began);
            assert_eq!(window.run(Duration::from_millis(1)).first().map(|(at, _)| *at), Some(resumed), "{how}: at once");
        }
    }
    let mut still = Window::new(60, &[&[40]]);
    assert_eq!(still.run(SECOND * 60).len(), 0, "a film of one picture");
}
