//! Popups and the busy mark on their window's clock: the passes of the event
//! loop and the frames they draw, driven by explicit times.

use super::Mover;
use crate::render_thread::frame_sched::{
    Cadence, DemandReason, FrameCoordinator, FrameDemand, FrameTick, Invalidation, LoopWake, NativeWindowId, PacingAction,
    SubmissionResult, frame_interval,
};
use crate::render_thread::frame_windows::GuiFrameRenderState;
use romacs_display_protocol::busy_logo::BusyMark;
use romacs_display_protocol::frame_glyphs::FrameGlyphBuffer;
use romacs_display_protocol::frame_time::{EventTime, observe_platform_now};
use romacs_display_protocol::{Color, DeviceScale, DisplayFrameId, SurfaceState};
use std::collections::HashSet;
use std::num::NonZeroU16;
use std::time::Duration;

const ROOT: u64 = 42;
const POPUP: u64 = 43;
const ID: NativeWindowId = NativeWindowId(ROOT);
const MS: Duration = Duration::from_millis(1);
const SECOND: Duration = Duration::from_secs(1);
/// How late a wake is, on a machine at rest.
const LATE: Duration = Duration::from_micros(300);

/// What a frame showed.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Shown {
    at: EventTime,
    /// The popup's opacity and offset, or its ghost's.
    popup: Option<(f32, f32)>,
    /// The busy mark's burst step.
    step: Option<u64>,
}

struct Window {
    coordinator: FrameCoordinator,
    render: GuiFrameRenderState,
    hz: NonZeroU16,
    now: EventTime,
    /// How late a wake is.
    late: Duration,
    /// How long a draw takes.
    cost: Duration,
    /// A refresh of the display, where it holds each redraw to its next one.
    refresh: Option<EventTime>,
    /// A redraw was asked for, and is still to come.
    asked: bool,
    /// How the next draw fails, if it does.
    failing: Option<SubmissionResult>,
    drawn: Vec<Shown>,
}

fn place(frame: &mut FrameGlyphBuffer, id: u64, parent: u64) {
    crate::render_thread::place_frame(frame, DisplayFrameId::new(id), DisplayFrameId::new(parent), 0.0, 0.0, 0, 0.0, Color::BLACK, 1.0);
}

fn picture(id: u64, parent: u64) -> FrameGlyphBuffer {
    let mut frame = FrameGlyphBuffer::with_size(100.0, 60.0);
    place(&mut frame, id, parent);
    frame
}

impl Window {
    /// One on an HZ display that has drawn a frame.
    fn new(hz: u16) -> Self {
        let mut render = GuiFrameRenderState::new_without_device(ROOT);
        render.set_surface_state(SurfaceState::from_device_size(100, 60, DeviceScale::new(1.0).unwrap()).unwrap());
        render.set_current_frame(Some(picture(ROOT, 0)));
        render.compositor.child_frames.set_motion(true);
        let mut window = Self { coordinator: FrameCoordinator::new(), render, hz: NonZeroU16::new(hz).unwrap(),
                                now: observe_platform_now(), late: LATE, cost: Duration::ZERO, refresh: None, asked: false, failing: None, drawn: vec![] };
        window.draw();
        window
    }

    /// Draw as `RenderApp::draw_frame` does.
    fn draw(&mut self) {
        let tick = FrameTick { frame_time: self.now, estimated_interval: frame_interval(self.hz) };
        let asked = self.coordinator.begin_frame(ID, tick);
        let plan = if asked.should_present() { asked } else { self.coordinator.platform_redraw_plan(ID, tick, true) };
        self.render.set_dirty(false);
        let result = self.failing.take().unwrap_or(SubmissionResult::Submitted);
        if result == SubmissionResult::Submitted {
            let (sample, children) = (tick.sample(), &mut self.render.compositor.child_frames);
            let looks: Vec<_> = children.drawing_order().into_iter().map(|item| (item, children.drawn(item, sample).unwrap().1)).collect();
            let (seen, unseen): (Vec<_>, Vec<_>) = looks.into_iter().partition(|(_, look)| look.0 > 0.0);
            let popup = seen.first().map(|(_, look)| *look);
            let unseen: Vec<_> = unseen.into_iter().map(|(item, _)| item).collect();
            children.note_pass(sample, seen.into_iter().map(|(item, _)| (item, None)).collect(), &unseen);
            let step = self.render.overlays.busy_since.and_then(|since| self.render.overlays.draw_step(since, sample));
            self.drawn.push(Shown { at: self.now, popup, step });
        }
        self.now = self.now.plus(self.cost);
        self.coordinator.finish_frame(ID, &plan, result, self.now);
    }

    /// Run the loop for SPAN; the frames it drew.
    fn run(&mut self, span: Duration) -> Vec<Shown> {
        let (end, before) = (self.now.plus(span), self.drawn.len());
        loop {
            assert!(self.drawn.len() - before < 1000, "it draws without end");
            self.render.compositor.child_frames.begin_pending(self.now);
            if self.render.has_presentable_dirty_content() {
                let demand = FrameDemand { invalidation: Invalidation::Repaint, cadence: Cadence::NextPresentation, reason: DemandReason::Redisplay };
                self.asked |= self.coordinator.submit_demand(ID, demand, self.now) == PacingAction::RequestRedraw;
            }
            let motion = self.render.motion(true, &HashSet::new());
            self.asked |= self.coordinator.pace_motion(ID, motion, self.refresh.is_some(), || self.hz, self.now) == PacingAction::RequestRedraw;
            let service = self.coordinator.service_deadlines(self.now);
            self.asked |= !service.redraw.is_empty();
            match service.wake {
                _ if self.asked && self.delivery() <= end => {
                    self.now = self.delivery();
                    self.asked = false;
                    self.draw();
                }
                _ if self.asked => break,
                LoopWake::At(at) if at.event_time() < end => self.now = at.event_time().plus(self.late),
                _ => break,
            }
        }
        self.now = self.now.max(end);
        self.drawn[before..].to_vec()
    }

    /// When the display delivers a redraw asked for now: at its first refresh
    /// after the last frame, or now if that has passed.
    fn delivery(&self) -> EventTime {
        let (Some(refresh), Some(last)) = (self.refresh, self.drawn.last()) else { return self.now };
        let period = frame_interval(self.hz);
        let passed = last.at.saturating_since(refresh).as_nanos() / period.as_nanos();
        self.now.max(refresh.plus(Duration::from_nanos_u128((passed + 1) * period.as_nanos())))
    }

    fn popup(&mut self) { assert!(self.render.update_child_frame(picture(POPUP, ROOT))); }

    /// Show the mark of an evaluation that began now, or go on with it, its
    /// bursts where they MOVE.
    fn busy(&mut self, since: EventTime, moves: bool) -> bool {
        let mark = BusyMark { owner: None, since, computing: true };
        self.render.overlays.show_busy(Some(since), vec![mark], moves, self.now)
    }
}

fn popups(frames: &[Shown]) -> Vec<Option<(f32, f32)>> { frames.iter().map(|shown| shown.popup).collect() }

const WHOLE: Option<(f32, f32)> = Some((1.0, 0.0));

/// A popup has a frame at every refresh, each another look, until one shows
/// it whole, and then none; so has its ghost, until one is without it.
/// Defects: a rate below the display's; a frame more once all is shown.
#[test]
fn a_popup_draws_at_every_refresh_until_a_frame_shows_its_end() {
    for hz in [60_u16, 75, 120, 165] {
        let mut window = Window::new(hz);
        window.run(SECOND + MS * 5);
        window.popup();
        let looks = popups(&window.run(SECOND));
        let refreshes = usize::from(hz) * 120 / 1000;
        assert!((refreshes + 1..=refreshes + 2).contains(&looks.len()), "{hz} Hz: {} frames", looks.len());
        assert!(looks.windows(2).all(|two| two[0] < two[1]) && looks.last() == Some(&WHOLE), "{hz} Hz: {looks:?}");
        window.render.remove_child_frame(POPUP);
        let looks = popups(&window.run(SECOND));
        let refreshes = usize::from(hz) * 90 / 1000;
        assert!((refreshes + 1..=refreshes + 2).contains(&looks.len()), "{hz} Hz: {} frames out", looks.len());
        assert!(looks.iter().rev().skip(1).all(Option::is_some) && looks.last() == Some(&None), "{hz} Hz: {looks:?}");
        assert_eq!(window.run(SECOND * 60), [], "{hz} Hz: at rest");
    }
}

/// The time from each of FRAMES to the next.
fn gaps(frames: &[Shown]) -> Vec<Duration> {
    frames.windows(2).map(|two| two[1].at.saturating_since(two[0].at)).collect()
}

/// Where the display holds each redraw to its next refresh, no refresh goes
/// without a frame until one shows the end, however late the loop's own wakes
/// are, and though two keys' scenes draw at once inside one refresh. Defects:
/// a timer asks for each frame, and one that wakes past the refresh loses it;
/// frames close together are taken for a display that holds none.
#[test]
fn a_popup_on_a_display_that_holds_redraws_misses_no_refresh() {
    let steps = [60_u16, 120, 165].into_iter().flat_map(|hz| (0..8).map(move |phase| (hz, phase)));
    for ((hz, phase), key) in steps.flat_map(|step| [(step, false), (step, true)]) {
        let mut window = Window::new(hz);
        let period = frame_interval(window.hz);
        (window.late, window.refresh) = (period, Some(window.now.plus(period * phase / 8)));
        window.run(SECOND);
        for (span, end) in [(MS * 120, WHOLE), (MS * 90, None)] {
            if end.is_some() { window.popup() } else { assert!(window.render.remove_child_frame(POPUP)) }
            window.draw();
            let first = window.drawn.len() - 1;
            if key {
                window.run(period * 5 / 2);
                for _ in 0..2 {
                    window.now = window.drawn.last().unwrap().at.plus(period * 3 / 10);
                    window.draw();
                    window.run(Duration::ZERO);
                }
            }
            window.run(SECOND);
            let (frames, case) = (&window.drawn[first..], format!("{hz} Hz, {phase}/8, key {key}"));
            assert!(gaps(frames).iter().all(|gap| *gap < period + MS), "{case}: {:?}", gaps(frames));
            // A frame shows the time it is presented, a refresh after it is drawn.
            let covered = frames.last().unwrap().at.saturating_since(frames[0].at) + period;
            assert!(covered + MS > span && covered < span + period * 2, "{case}: {covered:?}");
            assert_eq!(frames.last().unwrap().popup, end, "{case}");
        }
        assert_eq!(window.run(SECOND * 60), [], "{hz} Hz, {phase}/8: at rest");
    }
}

/// Where nothing holds a redraw, a refresh has one frame at most, however
/// long a draw takes. Defect: each frame asked for as soon as one is drawn,
/// which a draw of half a refresh or more made pass for a held display.
#[test]
fn a_popup_on_a_display_that_holds_none_never_outruns_it() {
    for (hz, cost) in [60_u16, 120, 165].into_iter().flat_map(|hz| [0, 5, 6, 9].map(|cost| (hz, cost))) {
        let mut window = Window::new(hz);
        let period = frame_interval(window.hz);
        window.cost = period * cost / 10;
        window.run(SECOND);
        window.popup();
        let frames = window.run(SECOND);
        // The scene's own frame comes when it comes, the rest on the clock.
        assert!(gaps(&frames[1..]).iter().all(|gap| *gap + MS > period), "{hz} Hz, {cost}/10: {:?}", gaps(&frames));
        assert_eq!(frames.last().unwrap().popup, WHOLE);
    }
}

/// The loop comes back long after a reveal's end, or a ghost's: what is on
/// the screen is half drawn, so one frame shows the end. Defect: a pass of
/// the loop ends them by its own time, and nothing asks for that frame.
#[test]
fn a_late_last_frame_still_shows_the_end() {
    let mut window = Window::new(60);
    window.popup();
    assert!(window.run(MS * 50).last().unwrap().popup < WHOLE);
    window.now = window.now.plus(SECOND);
    assert_eq!(popups(&window.run(SECOND)), [WHOLE]);
    window.render.remove_child_frame(POPUP);
    assert!(window.run(MS * 30).last().unwrap().popup.is_some());
    window.now = window.now.plus(SECOND);
    assert_eq!(popups(&window.run(SECOND)), [None]);
}

/// A popup no frame can show, here clipped away, waits for no end.
#[test]
fn a_popup_out_of_sight_lets_its_window_rest() {
    let mut window = Window::new(60);
    window.popup();
    window.run(MS * 10);
    window.render.compositor.child_frames.frames.get_mut(&POPUP).unwrap().applied_frame_alpha = 0.0;
    window.run(SECOND);
    assert_eq!(window.run(SECOND * 60), []);
}

/// Motion turned off midway: one frame shows the popup whole, or is without
/// the ghost. Said again at every pass, it asks for nothing.
#[test]
fn motion_turned_off_midway_leaves_one_whole_frame() {
    for shown in [true, false] {
        let mut window = Window::new(120);
        window.popup();
        if !shown {
            window.run(SECOND);
            window.render.remove_child_frame(POPUP);
        }
        window.run(MS * 40);
        assert!(window.render.compositor.child_frames.set_motion(false));
        window.render.note_child_scene_change();
        assert_eq!(popups(&window.run(SECOND)), [WHOLE.filter(|_| shown)]);
        assert!(!window.render.compositor.child_frames.set_motion(false));
    }
}

/// A draw fails during a reveal: its recovery alone comes, at its own pace,
/// and that frame carries the reveal on.
#[test]
fn a_failed_draw_during_a_reveal_waits_for_its_recovery() {
    let mut window = Window::new(165);
    window.popup();
    let before = window.run(MS * 20).last().unwrap().popup;
    (window.now, window.failing) = (window.now.plus(MS * 7), Some(SubmissionResult::Timeout));
    window.draw();
    let failed = window.now;
    let frames = window.run(SECOND);
    assert_eq!(frames[0].at, failed.plus(MS * 50 + LATE), "nothing before the recovery");
    assert!(frames[0].popup > before && frames.len() > 5 && frames.last().unwrap().popup == WHOLE);
}

/// Shown again while its ghost fades, a popup goes on from the ghost's last
/// look, at every refresh, and ends whole.
#[test]
fn a_popup_shown_again_goes_on_from_its_ghost() {
    let mut window = Window::new(120);
    window.popup();
    window.run(SECOND);
    window.render.remove_child_frame(POPUP);
    let ghost = window.run(MS * 30).last().unwrap().popup;
    assert!(ghost.is_some() && ghost < WHOLE);
    window.render.show_child_frame(POPUP);
    window.popup();
    let looks = popups(&window.run(SECOND));
    assert!(looks[0] > ghost && looks[0].unwrap().0 - ghost.unwrap().0 < 0.35, "no jump: {ghost:?}, {looks:?}");
    assert!(looks.len() >= 14 && looks[1..].windows(2).all(|two| two[0] < two[1]) && looks.last() == Some(&WHOLE), "{looks:?}");
}

/// A burst's frames, then the clean one that ends it, and none until the next
/// burst. Come too late for the burst, the clean frame is asked for at once.
/// Defect: at that time the mark's phase alone points to the next burst.
#[test]
fn a_burst_ends_with_a_clean_mark_however_late() {
    let mut window = Window::new(60);
    let start = window.now;
    window.busy(start, true);
    window.draw();
    let frames = window.run(MS * 3000);
    assert!(frames.len() == 10 && frames[..9].iter().all(|shown| shown.step.is_some()), "{frames:?}");
    assert_eq!(frames[9].step, None);
    assert!(frames.iter().all(|shown| (1580..1760).contains(&shown.at.saturating_since(start).as_millis())), "{frames:?}");
    assert!(window.run(MS * 220).last().unwrap().step.is_some(), "the next burst");
    window.now = window.now.plus(MS * 300);
    let late = window.now;
    let frames = window.run(SECOND);
    assert_eq!(frames.iter().map(|shown| (shown.at, shown.step)).collect::<Vec<_>>(), [(late, None)]);
}

/// Focus lost inside a burst leaves one clean mark and no more bursts, while
/// its seconds go on. The mark over still, there is nothing to clean.
#[test]
fn focus_lost_inside_a_burst_leaves_one_clean_mark() {
    let mut window = Window::new(60);
    let start = window.now;
    window.busy(start, true);
    window.draw();
    window.run(MS * 1650);
    window.busy(start, true);
    window.draw();
    assert!(window.drawn.last().unwrap().step.is_some());
    window.render.compositor.focus_animations(false);
    let moves = window.render.compositor.plays(true);
    assert!(window.busy(start, moves), "the burst's last step is on the screen");
    window.draw();
    assert_eq!(window.drawn.last().unwrap().step, None);
    assert!(!window.busy(start, moves), "once");
    assert_eq!(window.run(MS * 300), [], "no burst");
    window.now = start.plus(MS * 2000);
    assert!(window.busy(start, moves), "a second passed");
    assert_eq!(window.run(SECOND * 60), []);
}

/// A frame counts for what moved in it, whatever asked for it.
#[test]
fn a_frame_names_what_moved_in_it() {
    let mut window = Window::new(60);
    let start = window.now;
    window.busy(start, true);
    window.draw();
    assert!(window.render.movers(start.plus(MS * 900), true, &HashSet::new()).is_empty(), "the mark between bursts");
    window.popup();
    assert_eq!(window.render.movers(start.plus(MS * 900), true, &HashSet::new()), Mover::Layers);
    assert_eq!(window.render.movers(start.plus(MS * 1600), true, &HashSet::new()), Mover::Layers | Mover::Busy);
}

/// Text that changes face eases where the user looks, and lands at once in a
/// window without the focus.
#[test]
fn a_scene_eases_its_faces_only_in_a_focused_window() {
    use romacs_display_protocol::face::{BoxVerticalEdges, Face};
    use romacs_display_protocol::{DisplayWindowId, FaceId, FrameGlyphBuilder, GlyphRowRole, PresentationId};
    let scene = |presentation, colour| {
        let mut frame = FrameGlyphBuffer::with_size(100.0, 60.0);
        frame.presentation_id = PresentationId::new(presentation);
        place(&mut frame, ROOT, 0);
        let mut face = Face::new(FaceId::new(1));
        face.foreground = colour;
        frame.faces.insert(face.id, face);
        let mut build = FrameGlyphBuilder::new(&mut frame);
        build.set_draw_context(DisplayWindowId::new(1), GlyphRowRole::Text, None);
        build.add_char('l', (0.0, 0.0, 0), (8.0, 16.0, 12.0), FaceId::new(1), BoxVerticalEdges::Both);
        frame
    };
    let mut app = crate::render_thread::tests::make_test_app();
    app.install_backend_profile(crate::render_thread::render_quality::RenderBackendProfile::hardware());
    app.frame_windows.adopt_primary_frame_id(ROOT);
    let mut presentations = 1..;
    for focused in [true, false, true] {
        app.frame_windows.primary_window_mut().unwrap().render.compositor.focus_animations(focused);
        for colour in [Color::WHITE, Color::RED] {
            app.ingest_paint(scene(presentations.next().unwrap(), colour).into());
        }
        assert_eq!(app.frame_windows.primary_window().unwrap().render.compositor.face_transitions.is_active(), focused);
    }
}
