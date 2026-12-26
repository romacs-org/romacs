use super::*;
use crate::render_thread::frame_compositor::FrameCompositor;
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
    compositor: FrameCompositor,
    cast: Cast,
    /// What else moves in it.
    beside: Motion,
    allows: bool,
    hz: NonZeroU16,
    /// How late its wakes are.
    late: Duration,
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
        let mut window = Self { coordinator: FrameCoordinator::new(), compositor: FrameCompositor::new(None), cast, beside: Motion::default(),
                                allows: true, hz: NonZeroU16::new(hz).unwrap(), late: LATE, began: now, now, drawn: vec![] };
        window.draw();
        window
    }

    fn draw(&mut self) {
        let tick = FrameTick { frame_time: self.now, estimated_interval: frame_interval(self.hz) };
        let plan = self.coordinator.begin_frame(ID, tick);
        let (grid, at) = self.coordinator.grid_at(ID, tick, self.hz);
        let shown = if self.compositor.plays(self.allows) { self.cast.play(grid, at) } else { self.cast.rest(grid, at) };
        self.compositor.playing.change = shown.change.map(|change| change.map(|then| self.now.plus(then.saturating_sub(at))));
        self.drawn.push((self.now.saturating_since(self.began), shown.pictures));
        self.coordinator.finish_frame(ID, &plan, SubmissionResult::Submitted, self.now);
    }

    /// Run the loop for SPAN: the frames drawn.
    fn run(&mut self, span: Duration) -> Vec<(Duration, Vec<usize>)> {
        let (end, before) = (self.now.plus(span), self.drawn.len());
        loop {
            assert!(self.drawn.len() - before < 1000, "it draws without end");
            let motion = self.compositor.motion(None, self.allows).and(self.beside);
            let asked = self.coordinator.pace_motion(ID, motion, false, || self.hz, self.now) == PacingAction::RequestRedraw;
            let service = self.coordinator.service_deadlines(self.now);
            match service.wake {
                _ if asked || !service.redraw.is_empty() => self.draw(),
                LoopWake::At(at) if at.event_time() < end => self.now = at.event_time().plus(self.late),
                _ => break,
            }
        }
        self.now = self.now.max(end);
        self.drawn[before..].to_vec()
    }

    /// Run the loop to the next frame, in spans that end on no tick: one that
    /// did would draw at once, not late.
    fn step(&mut self) {
        while self.run(Duration::from_micros(4_700)).is_empty() {}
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
        let (grid, _) = window.coordinator.grid_at(ID, FrameTick { frame_time: window.now, estimated_interval: SECOND }, window.hz);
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

/// A popup's reveal beside a film takes the display's rate, and gives it back:
/// the film then draws when its pictures change and at no other time.
#[test]
fn a_reveal_beside_a_film_takes_every_refresh_and_gives_it_back() {
    for hz in [60_u16, 120, 165] {
        let mut window = Window::new(hz, &[&[100, 100]]);
        let alone = window.run(SECOND).len();
        window.beside = Motion::every_refresh();
        let refreshes = usize::from(hz) * 12 / 100;
        assert!((refreshes..=refreshes + 1).contains(&window.run(SECOND * 12 / 100).len()), "{hz} Hz");
        window.beside = Motion::default();
        assert!(window.run(SECOND).len().abs_diff(alone) <= 1, "{hz} Hz: at the film's own rate");
    }
}

/// Unfocused, occluded or where motion is reduced, a window wakes for no
/// film, and a frame drawn for something else shows the stills. Allowed
/// again, they are drawn moving at once.
#[test]
fn films_held_still_ask_for_nothing_and_go_on_at_once() {
    type Hold = fn(&mut Window, bool);
    let hold: [(&str, Hold); 3] = [
        ("unfocused", |window, moves| window.compositor.focus_animations(moves)),
        ("occluded", |window, moves| { window.compositor.occlude_animations(!moves); window.coordinator.set_occluded(ID, !moves); }),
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

/// Where frames come late a film and a loop ask for half as many and show
/// what is due then, at the pace they had; where they come in time again,
/// for all. What holds longer is never late for it, nor is a motion that
/// ends. A late frame or two change nothing.
#[test]
fn loops_ask_for_half_the_frames_where_frames_come_late() {
    let films: [&[u64]; 2] = [&[66; 16], &[99; 20]];
    for (hz, film) in [60, 75, 120, 165].into_iter().flat_map(|hz| films.map(|film| (hz, film))) {
        let mut window = Window::new(hz, &[film]);
        let (grid, _) = window.coordinator.grid_at(ID, FrameTick { frame_time: window.now, estimated_interval: SECOND }, window.hz);
        let tick = grid.start(1);
        let mut rates = vec![];
        for late in [LATE, tick * 5 / 4, LATE] {
            window.late = late;
            // Time to change pace, then to count.
            window.run(SECOND * 12);
            let frames = window.run(SECOND * 12);
            assert!(frames.iter().all(|(at, shown)| *shown == window.cast.play(grid, *at).pictures), "{hz} Hz: another picture than the time's");
            rates.push(frames.len());
        }
        let halved = rates[1] * 2;
        assert!(rates[0] == rates[2] && (rates[0] * 9 / 10..=rates[0] + 2).contains(&halved), "{hz} Hz, {} ms: {rates:?}", film[0]);
    }
    let run = |beside, holds: &[&[u64]], late_for: u32| {
        let mut window = Window::new(60, holds);
        window.beside = beside;
        let tick = Duration::from_secs(1) / 30;
        for _ in 0..20 {
            window.late = tick * 5 / 4;
            for _ in 0..late_for {
                window.step();
                // A key's frame before the next is due says nothing of it.
                window.run(Duration::from_millis(1));
                window.draw();
            }
            window.late = LATE;
            window.step();
        }
        window.late = LATE;
        window.run(SECOND).len()
    };
    let looping = Motion::looping(LOOP_RATE);
    assert_eq!(run(looping, &[], 0), 30);
    assert_eq!(run(looping, &[], 3), 30, "never four in a row");
    assert_eq!(run(looping, &[], 4), 15);
    assert_eq!(run(Motion::every_refresh(), &[], 4), 60, "it ends");
    assert_eq!(run(Motion::default(), &[&[200; 3]], 4), run(Motion::default(), &[&[200; 3]], 0), "a long hold");
}

/// Where frames came late and come in time again, but loops still ask for
/// half as many, every frame a film asks for shows another picture of it.
/// Defect: a wait made twice as long was all of a film of two pictures, or led
/// past the short ones of three back to the long: it asked on and stood still.
#[test]
fn a_film_slowed_never_stands_still() {
    let mut still = vec![];
    for hz in [60, 120, 165] {
        for holds in [&[33_u64, 33][..], &[66, 66], &[99, 99], &[99, 33, 33], &[33, 99], &[66; 4], &[33; 3]] {
            let mut window = Window::new(hz, &[holds]);
            window.late = SECOND / 33 * 5 / 4;
            for _ in 0..5 { window.step(); }
            window.late = LATE;
            window.step();
            let frames = window.run(SECOND * 2);
            assert!(frames.len() > 5, "{hz} Hz, {holds:?}");
            if frames.windows(2).any(|two| two[0].1 == two[1].1) { still.push((hz, holds)); }
        }
    }
    assert_eq!(still, []);
}
