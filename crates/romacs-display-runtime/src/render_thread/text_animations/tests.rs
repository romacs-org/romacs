use super::*;
use crate::render_thread::frame_compositor::FrameCompositor;
use crate::render_thread::frame_sched::{
    FrameCoordinator, FrameTick, LoopWake, NativeWindowId, PacingAction, SubmissionResult, frame_interval,
};
use romacs_display_protocol::frame_time::observe_platform_now;
use romacs_display_protocol::text_animation::{LogoColours, MarkStyle, TextAnimationKind};
use std::num::NonZeroU16;

const MS: Duration = Duration::from_millis(1);
const WINDOW: NativeWindowId = NativeWindowId(1);

/// A frame drawn at AT on a 60 Hz display.
fn sample(at: EventTime) -> FrameSample { FrameSample::new(at, MS * 16) }

/// One native window on a simulated display: the passes of the event loop and
/// the frames they draw, every wake a little late.
struct Display {
    compositor: FrameCompositor,
    coordinator: FrameCoordinator,
    hz: NonZeroU16,
    now: EventTime,
    frames: Vec<EventTime>,
    wakes: usize,
}

impl Display {
    fn new(hz: u16) -> Self {
        let mut compositor = FrameCompositor::new(None);
        compositor.text_animations.dynamic = true;
        Self { compositor, coordinator: FrameCoordinator::new(), hz: NonZeroU16::new(hz).unwrap(),
               now: observe_platform_now(), frames: vec![], wakes: 0 }
    }

    /// A scene with ANIMATIONS arrives and draws at once.
    fn show(&mut self, animations: Vec<(u64, TextAnimation)>) {
        self.compositor.text_animations.replace(animations);
        self.draw();
    }

    fn draw(&mut self) {
        let tick = FrameTick { frame_time: self.now, estimated_interval: frame_interval(self.hz) };
        let asked = self.coordinator.begin_frame(WINDOW, tick);
        let plan = if asked.should_present() { asked } else { self.coordinator.platform_redraw_plan(WINDOW, tick, true) };
        self.compositor.text_animations.advance(plan.tick.sample());
        self.compositor.face_transitions.paint(&mut Arc::new(FrameGlyphBuffer::new()), self.now.into_instant());
        self.coordinator.finish_frame(WINDOW, &plan, SubmissionResult::Submitted, self.now);
        self.frames.push(self.now);
    }

    /// One pass of the loop: whether it asks for a frame, and its next wake.
    fn pass(&mut self) -> (bool, Option<EventTime>) {
        let motion = self.compositor.motion(None);
        let paced = self.coordinator.pace_motion(WINDOW, motion, || self.hz, self.now);
        let service = self.coordinator.service_deadlines(self.now);
        let wake = match service.wake { LoopWake::At(at) => Some(at.event_time()), LoopWake::Idle => None };
        (paced == PacingAction::RequestRedraw || !service.redraw.is_empty(), wake)
    }

    /// Run the loop for SPAN; the frames it drew.
    fn run(&mut self, span: Duration) -> usize {
        let (end, before) = (self.now.plus(span), self.frames.len());
        loop {
            match self.pass() {
                (true, _) => self.draw(),
                (_, Some(wake)) if wake < end => {
                    self.wakes += 1;
                    self.now = wake.plus(Duration::from_micros(300));
                }
                _ => break,
            }
        }
        self.now = self.now.max(end);
        self.frames.len() - before
    }

    fn moved(&self, id: u64) -> f64 { self.compositor.text_animations.running[&id].moved }
}

fn logo(moving: bool, epoch: u64) -> TextAnimation {
    TextAnimation { window: 1, top: 0, cols: 10, rows: 4, anchor: None, rise: None, row_byte: None, fps: 25, moving, still: false,
                    kind: TextAnimationKind::Logo { cell_aspect: 0.5, epoch, colours: LogoColours::default() } }
}

#[test]
fn motion_is_capped_and_never_caught_up() {
    let mut animations = TextAnimations::default();
    let start = observe_platform_now();
    animations.replace(vec![(1, logo(true, 0))]);
    animations.advance(sample(start));
    assert_eq!(animations.running[&1].moved.abs().to_bits(), 0, "the first frame is a still one");
    animations.advance(sample(start.plus(MS * 40)));
    assert!((animations.running[&1].moved - 0.04).abs() < 1e-9);
    // A late frame advances at most 80ms.
    animations.advance(sample(start.plus(MS * 5000)));
    assert!((animations.running[&1].moved - 0.12).abs() < 1e-9);
    // Unfocused it asks for nothing; refocused: a still frame, then on.
    animations.focus(false);
    assert_eq!(animations.motion(), Motion::default());
    animations.focus(true);
    animations.advance(sample(start.plus(MS * 60_000)));
    assert!((animations.running[&1].moved - 0.12).abs() < 1e-9);
}

fn sweep(looping: bool) -> TextAnimation {
    overlaid(1, TextAnimationKind::RuleSweep { epoch: 1, colour: [255; 3], accent: [0; 3], looping })
}

/// Eight loops started 13.7 ms apart draw what one draws, on a whole divisor
/// of the refresh rate.
#[test]
fn loops_share_one_grid_however_they_start() {
    use romacs_logo::working::Work;
    for (hz, fps, expected) in [(165, 60, 33.0), (120, 60, 30.0), (60, 60, 30.0), (75, 60, 25.0),
                                (165, 30, 27.5), (60, 30, 30.0), (165, 25, 165.0 / 7.0)] {
        for one in [sweep(true), thread(Work::Running, 0)] {
            let one = TextAnimation { fps, ..one };
            let mut display = Display::new(hz);
            for count in 1..=8 {
                display.show((0..count).map(|id| (id, one.clone())).collect());
                display.run(Duration::from_micros(13_700));
            }
            display.wakes = 0;
            let frames = display.run(MS * 4000);
            let rate = f64::from(u32::try_from(frames).unwrap()) / 4.0;
            assert!((rate - expected).abs() <= 0.5, "{rate} frames a second at {hz} Hz, {fps} registered");
            assert_eq!(display.wakes, frames, "a wake a frame");
        }
    }
}

/// The union of two rates is the faster one: a one-shot's frames carry the
/// loops beside it, and once it settles the loops' own rate is back.
#[test]
fn one_shots_carry_the_loops_and_then_settle() {
    let flash = overlaid(1, TextAnimationKind::Flash { epoch: 1, colour: [255; 3], duration_ms: 1000 });
    for (hz, expected) in [(165, 55), (120, 60), (60, 60), (240, 60)] {
        let mut display = Display::new(hz);
        display.show(vec![(1, flash.clone())]);
        let alone = display.run(MS * 990);
        assert!(alone.abs_diff(expected) <= 1, "{alone} at {hz} Hz");
        display.run(MS * 50);
        assert_eq!(display.pass(), (false, None), "settled: no more wakes");
        display.show(vec![(1, TextAnimation { window: 2, ..flash.clone() }), (2, sweep(true))]);
        display.compositor.text_animations.running.get_mut(&1).unwrap().moved = 0.0;
        let both = display.run(MS * 990);
        assert!(both.abs_diff(expected) <= 1, "{both} together at {hz} Hz");
        display.run(MS * 50);
        assert!(display.run(MS * 1000) <= 31, "the loop alone");
    }
}

/// Text easing into a new colour shares the loops' frames, at the one-shots'
/// rate, and wakes nothing once it has settled.
#[test]
fn a_face_transition_runs_on_the_same_clock() {
    use romacs_display_protocol::{Color, face::Face};
    let text = |colour| {
        let mut frame = window_text(1);
        frame.faces.insert(FaceId::new(0), Face { foreground: colour, ..Face::new(FaceId::new(0)) });
        frame
    };
    for loops in [vec![], vec![(1, sweep(true))]] {
        let mut display = Display::new(165);
        for colour in [Color::WHITE, Color::RED] {
            display.compositor.face_transitions.observe(&text(colour), display.now.into_instant(), MS * 1000);
        }
        display.show(loops.clone());
        let easing = display.run(MS * 990);
        assert!(easing.abs_diff(55) <= 1, "{easing}");
        display.run(MS * 50);
        assert_eq!(display.pass().1.is_some(), !loops.is_empty());
    }
}

/// A key's frame is drawn when it comes, moves everything to its time and
/// leaves the grid where it was.
#[test]
fn a_frame_drawn_for_a_key_carries_the_motion() {
    let mut display = Display::new(165);
    display.show(vec![(1, TextAnimation { fps: 33, ..sweep(true) })]);
    let start = display.now;
    display.now = start.plus(MS * 20);
    display.draw();
    assert!((display.moved(1) - 0.02).abs() < 1e-9);
    // The key came between ticks 0 and 1 and moved neither: refresh 5 is next.
    assert_eq!(display.pass(), (false, Some(start.plus(Duration::from_nanos(30_303_031)))));
}

/// Nothing wakes for motion nobody sees, or while a redraw asked for is
/// still to come (a window the compositor shows no more).
#[test]
fn unseen_motion_asks_for_no_wake() {
    let mut display = Display::new(165);
    display.show(vec![(1, sweep(true))]);
    assert!(display.pass().1.is_some());
    display.compositor.focus_animations(false);
    assert_eq!(display.pass(), (false, None), "unfocused");
    display.compositor.focus_animations(true);
    display.compositor.occlude_animations(true);
    assert_eq!(display.pass(), (false, None), "occluded");
    display.compositor.occlude_animations(false);
    display.now = display.now.plus(MS * 500);
    assert_eq!(display.pass(), (true, None), "due: one request");
    display.now = display.now.plus(MS * 500);
    assert_eq!(display.pass(), (false, None), "still to be drawn");
    display.draw();
    assert!(display.pass().1.is_some());
    display.compositor.text_animations.paint(&mut Arc::new(window_text(2)));
    display.compositor.text_animations.finish_paint();
    assert_eq!(display.pass(), (false, None), "out of view");
}

#[test]
fn a_frame_keeps_motion_unless_it_starts_a_new_epoch_and_drops_what_it_omits() {
    let mut animations = TextAnimations::default();
    let start = observe_platform_now();
    animations.replace(vec![(1, logo(true, 0))]);
    animations.advance(sample(start));
    animations.advance(sample(start.plus(MS * 40)));
    animations.replace(vec![(1, logo(false, 0))]);
    assert_eq!(animations.motion(), Motion::default(), "paused");
    assert!((animations.running[&1].moved - 0.04).abs() < 1e-9);
    animations.replace(vec![(1, logo(true, 1))]);
    assert_eq!(animations.running[&1].moved.abs().to_bits(), 0);
    animations.replace(vec![]);
    assert!(animations.is_empty());
}

#[test]
fn cell_painting_invalidates_layout_identity() {
    let mut animations = TextAnimations::default();
    let mut frame = FrameGlyphBuffer::new();
    frame.layout_identity = 7;
    let mut frame = Arc::new(frame);
    animations.paint(&mut frame);
    assert_eq!(frame.layout_identity, 7, "nothing painted over it");
    animations.replace(vec![(1, logo(true, 0))]);
    animations.paint(&mut frame);
    assert_eq!(frame.layout_identity, 0, "a retained root must not stand in for it");
}

fn thread(work: romacs_logo::working::Work, epoch: u64) -> TextAnimation {
    TextAnimation { window: 1, top: 0, cols: 12, rows: 1, anchor: Some(0), rise: None, row_byte: None, fps: 30, moving: true, still: false,
                    kind: TextAnimationKind::Working { work, beats: 0, epoch, colour: [0xd4, 0x8a, 0x20], bead: [0xff; 3] } }
}

#[test]
fn a_working_thread_moves_by_itself_and_keeps_its_motion_across_states() {
    use romacs_logo::working::Work;
    let mut animations = TextAnimations::default();
    let start = observe_platform_now();
    animations.replace(vec![(1, thread(Work::Running, 0))]);
    animations.advance(sample(start));
    let first = animations.running[&1].animation.cells(0.0);
    for step in 1..=10 { animations.advance(sample(start.plus(MS * 40 * step))); }
    let moved = animations.running[&1].moved;
    assert_ne!(animations.running[&1].animation.cells(moved), first, "the render thread alone moves it");
    // Its work changes: its motion goes on; a new epoch starts it over.
    animations.replace(vec![(1, thread(Work::Waiting, 0))]);
    assert!((animations.running[&1].moved - moved).abs() < 1e-9);
    animations.replace(vec![(1, thread(Work::Waiting, 1))]);
    assert_eq!(animations.running[&1].moved.abs().to_bits(), 0);
    // A thread is drawn as its cells, never a scene; the logo is a scene.
    assert!(!animations.running[&1].animation.kind.scened());
    assert!(logo(true, 0).kind.scened());
}

#[test]
fn a_thread_is_placed_on_its_laid_row_and_never_over_other_text() {
    use romacs_display_protocol::face::BoxVerticalEdges;
    use romacs_display_protocol::frame_glyphs::GlyphRowRole;
    use romacs_display_protocol::text_animation::located;
    use romacs_display_protocol::types::{DisplayWindowId, FaceId};
    use romacs_logo::working::Work;
    // A blank row, a double-height row (two grid rows), a wrapped line,
    // the thread; the blank row emits no glyph.
    let rows: [(&str, u32, f32); 4] = [("a tall heading", 1, 16.0), ("a long reply line", 3, 48.0),
                                       ("that wrapped once", 4, 64.0), ("⠤⠤⠤⠤⠤⠤⠤⠤⠤⠤⠤⠤ running", 5, 80.0)];
    let mut frame = FrameGlyphBuffer::new();
    frame.char_width = 8.0;
    let mut frame_b = romacs_display_protocol::FrameGlyphBuilder::new(&mut frame);
    frame_b.set_draw_context(DisplayWindowId::new(1), GlyphRowRole::Text, None);
    for (line, grid_row, y) in rows {
        for (c, ch) in line.chars().enumerate() {
            frame_b.add_char(ch, (romacs_display_protocol::px::count(c) * 8.0, 100.0 + y, grid_row), (8.0, 16.0, 12.0), FaceId::new(0), BoxVerticalEdges::Both);
        }
    }
    // The layout's rows, the text area's top at 100 px in the frame.
    let laid = [(0, 0.0, 16.0), (1, 16.0, 32.0), (16, 48.0, 16.0), (33, 64.0, 16.0), (51, 80.0, 16.0)];
    let mut animation = thread(Work::Running, 0);
    animation.anchor = Some(51);
    let placed = animation.placed(&laid, 90, 100.0).expect("on a laid row");
    assert_eq!((placed.top, placed.rise), (4, Some((180.0, 16.0))));
    // Found by its height: grid row 5 (4 from the first with glyphs),
    // past the blank and double-height rows.
    assert_eq!(located(&frame, &placed).map(|a| a.top), Some(4));
    // Scrolled past: no laid row shows it.
    animation.anchor = Some(3);
    assert_eq!(animation.placed(&[(10, 0.0, 16.0), (20, 16.0, 16.0)], 40, 100.0), None);
    // A row that is not its braille is never painted over.
    let wrong = TextAnimation { rise: Some((148.0, 16.0)), ..placed.clone() };
    assert_eq!(located(&frame, &wrong), None);
    // A taller glyph on the thread's own line moves its text down within
    // the laid row: still found.
    let tall = TextAnimation { rise: Some((176.0, 24.0)), ..placed.clone() };
    assert_eq!(located(&frame, &tall).map(|a| a.top), Some(4));
    // Motion off: the still frame shows alone.
    let still = TextAnimation { still: true, ..placed };
    assert_eq!(located(&frame, &still), None);
}

fn overlaid(window: u64, kind: TextAnimationKind) -> TextAnimation {
    TextAnimation { window, top: 0, cols: 2, rows: 1, anchor: Some(3), rise: Some((100.0, 16.0)), row_byte: Some(3), fps: 30,
                    moving: true, still: false, kind }
}

/// Window WINDOW's text "ab R cd" on a row at Y 100, its bytes from its row's start.
fn window_text(window: u64) -> FrameGlyphBuffer {
    use romacs_display_protocol::face::BoxVerticalEdges;
    use romacs_display_protocol::frame_glyphs::GlyphRowRole;
    use romacs_display_protocol::types::{DisplayWindowId, FaceId};
    let mut frame = FrameGlyphBuffer::new();
    frame.char_width = 8.0;
    let mut frame_b = romacs_display_protocol::FrameGlyphBuilder::new(&mut frame);
    frame_b.set_draw_context(DisplayWindowId::new(window.try_into().unwrap()), GlyphRowRole::Text, None);
    for (c, ch) in (0u16..).zip("ab R cd".chars()) {
        frame_b.add_char(ch, (f32::from(c) * 8.0, 100.0, 3), (8.0, 16.0, 12.0), FaceId::new(0), BoxVerticalEdges::Both);
        frame_b.edit_last_glyph(|glyph| if let FrameGlyph::Char { byte, .. } = glyph { *byte = Some(u32::from(c)); });
    }
    frame
}

fn chars(frame: &FrameGlyphBuffer) -> String {
    frame.glyph_list().iter().filter_map(|g| match g { FrameGlyph::Char { char, .. } => Some(*char), _ => None }).collect()
}

/// A window that shows the landing, whole or in a few rows beside a file, is
/// free once it has played, however many frames editing sends meanwhile.
#[test]
fn a_landing_plays_once_whatever_is_edited_beside_it() {
    for rows in [28, 3] {
        let mut display = Display::new(60);
        let landing = TextAnimation { rows, ..logo(true, 0) };
        for ms in (0..20_000).step_by(50) {
            // A command every 50 ms, each with a frame of its own.
            display.show(vec![(1, landing.clone())]);
            if ms > 13_100 { assert_eq!(display.pass(), (false, None), "{rows} rows at {ms} ms"); }
            display.run(MS * 50);
        }
        assert!((13.0..13.1).contains(&display.moved(1)));
        display.show(vec![(1, TextAnimation { rows, ..logo(true, 1) })]);
        assert!(display.pass().1.is_some(), "played again");
    }
}

/// A pause holds the landing where it is, however long, and what is left of
/// its motion plays after.
#[test]
fn a_paused_landing_resumes_and_still_settles() {
    let mut display = Display::new(60);
    let mut play = |ms: u32, moving: bool| {
        display.show(vec![(1, logo(moving, 0))]);
        display.run(MS * ms);
        (display.moved(1), display.pass() != (false, None))
    };
    let (played, runs) = play(5_000, true);
    assert!((4.9..5.0).contains(&played) && runs);
    assert_eq!(play(25_000, false), (played, false), "paused");
    assert!(play(5_000, true).1, "it has 3 s left");
    let (settled, runs) = play(5_000, true);
    assert!(settled >= 13.0 && !runs, "settled at {settled}");
}

#[test]
fn a_glitching_mark_sleeps_through_its_hold() {
    let mark = TextAnimationKind::Mark { style: MarkStyle::Glitch, epoch: 1, colour: [255; 3], accent: [0; 3] };
    for hz in [60, 165, 240] {
        let mut display = Display::new(hz);
        display.show(vec![(1, overlaid(1, mark.clone()))]);
        assert_eq!(display.run(MS * 1599), 0, "the opening hold");
        // Nine burst steps of 60 a second, and the still mark again.
        let burst = display.run(MS * 200);
        assert!((8..=10).contains(&burst), "{burst} frames at {hz} Hz");
        assert_eq!(display.run(MS * 1380), 0, "the next hold");
    }
}

#[test]
fn an_overlay_is_painted_over_its_anchor_and_covers_its_block() {
    let mut animations = TextAnimations::default();
    let mark = TextAnimationKind::Mark { style: MarkStyle::Fade, epoch: 1, colour: [255; 3], accent: [0; 3] };
    animations.replace(vec![(1, overlaid(1, mark))]);
    let mut frame = Arc::new(window_text(1));
    animations.paint(&mut frame);
    assert!(frame.motion_overlays.is_empty(), "no GPU: its text shows");
    assert_eq!(chars(&frame), "ab R cd");
    animations.dynamic = true;
    animations.paint(&mut frame);
    assert_eq!(frame.motion_overlays.len(), 1);
    let rect = frame.motion_overlays[0].rect;
    assert_eq!((rect.x, rect.y, rect.width, rect.height), (24.0, 100.0, 16.0, 16.0));
    assert!(!chars(&frame).contains('R'), "the block's text is taken out under the mark");
    assert_eq!(animations.drawn(1), Some(Drawn::Overlay(kurbo::Rect::new(24.0, 100.0, 40.0, 116.0))));
}

#[test]
fn children_only_scan_for_overlays() {
    let scans = || romacs_display_protocol::call_count::of("animation.visible-windows");
    let mut animations = TextAnimations::default();
    let child = window_text(1);
    let before = scans();
    assert!(animations.painted_child(&child).is_none());
    animations.replace(vec![(1, logo(true, 0))]);
    assert!(animations.painted_child(&child).is_none());
    animations.finish_paint();
    assert_eq!(scans(), before);
    animations.replace(vec![(1, overlaid(1, TextAnimationKind::Beacon { epoch: 1, colour: [255; 3] }))]);
    assert!(animations.painted_child(&child).is_none());
    animations.finish_paint();
    assert_eq!(scans(), before + 1);
    assert_eq!(animations.drawn(1), Some(Drawn::Cells), "no GPU");
}

#[test]
fn a_flash_preserves_only_the_supplied_glyph_identity() {
    let mut animations = TextAnimations { dynamic: true, ..Default::default() };
    let flash = overlaid(1, TextAnimationKind::Flash { epoch: 1, colour: [255; 3], duration_ms: 240 });
    let mut root = window_text(1);
    root.layout_identity = 7;
    animations.replace(vec![(1, flash.clone())]);
    let mut root = Arc::new(root);
    animations.paint(&mut root);
    assert_eq!(root.motion_overlays.len(), 1);
    assert_eq!(chars(&root), "ab R cd");
    assert_eq!(root.layout_identity, 7);
    let mut changed = Arc::new(window_text(1));
    animations.paint(&mut changed);
    assert_eq!(changed.layout_identity, 0, "a prior change stays invalidated");

    let beacon = overlaid(1, TextAnimationKind::Beacon { epoch: 1, colour: [255; 3] });
    for other in [beacon, logo(true, 0)] {
        let mut mixed = window_text(1);
        mixed.layout_identity = 7;
        animations.replace(vec![(1, other), (2, flash.clone())]);
        let mut mixed = Arc::new(mixed);
        animations.paint(&mut mixed);
        assert_eq!(mixed.layout_identity, 0);
    }
}

#[test]
fn a_child_frame_is_painted_on_a_copy_and_the_root_skips_its_window() {
    let mut animations = TextAnimations { dynamic: true, ..Default::default() };
    animations.replace(vec![(1, overlaid(2, TextAnimationKind::Beacon { epoch: 1, colour: [255; 3] }))]);
    let retained = Arc::new(window_text(1));
    let mut root = Arc::clone(&retained);
    animations.paint(&mut root);
    assert!(Arc::ptr_eq(&retained, &root));
    assert!(root.motion_overlays.is_empty(), "the root does not show window 2");
    assert_eq!(animations.painted_child(&root), None);
    let child = window_text(2);
    let painted = animations.painted_child(&child).expect("the child shows window 2");
    assert_eq!(painted.motion_overlays.len(), 1);
    assert!(child.motion_overlays.is_empty(), "the retained child is untouched");
}

#[test]
fn a_halted_overlay_shows_its_still_form() {
    let mut animations = TextAnimations { dynamic: true, ..Default::default() };
    let flash = TextAnimationKind::Flash { epoch: 1, colour: [255; 3], duration_ms: 240 };
    animations.replace(vec![(1, overlaid(1, flash))]);
    let start = observe_platform_now();
    animations.advance(sample(start));
    animations.advance(sample(start.plus(MS * 50)));
    let mut frame = Arc::new(window_text(1));
    animations.paint(&mut frame);
    assert!(!frame.motion_overlays[0].still, "mid-flash, moving");
    animations.focus(false);
    let mut frame = Arc::new(window_text(1));
    animations.paint(&mut frame);
    assert!(frame.motion_overlays[0].still, "unfocused: its still form, not a frozen wash");
}

/// Its anchor laid out of a horizontally scrolled or clipped row: it is
/// hidden and asks for no frames, its motion kept, until a frame shows it.
#[test]
fn a_clipped_overlay_stops_asking_for_frames_until_it_shows_again() {
    let mut animations = TextAnimations { dynamic: true, ..Default::default() };
    animations.replace(vec![(1, overlaid(1, TextAnimationKind::Beacon { epoch: 1, colour: [255; 3] }))]);
    let start = observe_platform_now();
    animations.advance(sample(start));
    animations.advance(sample(start.plus(MS * 40)));
    let moved = animations.running[&1].moved;
    // Its row placed, but its anchor's glyph cut off the window's side.
    let mut clipped = window_text(1);
    clipped.retain_glyphs(|g| !matches!(g, FrameGlyph::Char { byte: Some(3), .. }));
    let retained = Arc::new(clipped);
    let mut clipped = Arc::clone(&retained);
    animations.paint(&mut clipped);
    assert!(Arc::ptr_eq(&retained, &clipped));
    assert_eq!(animations.drawn(1), Some(Drawn::Hidden));
    let later = start.plus(MS * 2000);
    assert_eq!(animations.motion(), Motion::default(), "hidden: no redraws");
    animations.advance(sample(later));
    assert!((animations.running[&1].moved - moved).abs() < 1e-9, "its motion held");
    // Scrolled back: a still first frame, then on.
    let mut frame = Arc::new(window_text(1));
    animations.paint(&mut frame);
    assert_ne!(animations.motion(), Motion::default());
    animations.advance(sample(later));
    assert!((animations.running[&1].moved - moved).abs() < 1e-9, "never caught up");
}

#[test]
fn clipping_every_character_stops_a_placed_beacon_even_on_its_first_frame() {
    let mut animations = TextAnimations { dynamic: true, ..Default::default() };
    let mut beacon = overlaid(1, TextAnimationKind::Beacon { epoch: 1, colour: [255; 3] });
    beacon.cols = 1;
    let placed = beacon.placed(&[(0, 0.0, 16.0)], 4, 100.0).unwrap();
    let mut clipped = window_text(1);
    clipped.retain_glyphs(|g| !matches!(g, FrameGlyph::Char { .. }));
    let clipped = Arc::new(clipped);
    let mut now = observe_platform_now();
    for pass in 0..2 {
        animations.replace(vec![(1, placed.clone())]);
        let moved = animations.running[&1].moved;
        let mut frame = Arc::clone(&clipped);
        animations.paint(&mut frame);
        animations.finish_paint();
        assert!(Arc::ptr_eq(&frame, &clipped));
        assert_eq!(animations.drawn(1), Some(Drawn::Hidden), "pass {pass}");
        now = now.plus(MS * 2000);
        assert_eq!(animations.motion(), Motion::default());
        animations.advance(sample(now));

        animations.paint(&mut Arc::new(window_text(1)));
        animations.finish_paint();
        animations.advance(sample(now));
        assert_eq!(animations.running[&1].moved.to_bits(), moved.to_bits(), "still first");
        now = now.plus(MS * 40);
        animations.advance(sample(now));
        assert!(animations.running[&1].moved > moved);
    }
}

/// A child frame moved wholly off its parent is skipped before painting:
/// its spinning mark is out of view and asks for no frames until a frame
/// draws the child again.
#[test]
fn a_skipped_child_frame_stops_its_overlays_until_it_is_drawn_again() {
    let mut animations = TextAnimations { dynamic: true, ..Default::default() };
    let mark = TextAnimationKind::Mark { style: MarkStyle::Spin, epoch: 1, colour: [255; 3], accent: [0; 3] };
    animations.replace(vec![(1, overlaid(2, mark))]);
    let child = window_text(2);
    let start = observe_platform_now();
    let mut root = Arc::new(window_text(1));
    for now in [start, start.plus(MS * 40)] {
        animations.paint(&mut root);
        animations.painted_child(&child).expect("the child shows window 2");
        assert!(animations.painted_child(&window_text(3)).is_none());
        animations.finish_paint();
        animations.advance(sample(now));
    }
    assert!((animations.running[&1].moved - 0.04).abs() < 1e-9, "a live child keeps spinning");
    animations.paint(&mut root);
    animations.finish_paint();
    assert_eq!(animations.drawn(1), Some(Drawn::Hidden));
    assert_eq!(animations.motion(), Motion::default(), "offscreen: no frames");
    animations.paint(&mut root);
    animations.painted_child(&child).expect("drawn again");
    animations.finish_paint();
    assert_ne!(animations.motion(), Motion::default(), "back in view");
}

#[test]
fn the_braille_entrance_respects_pause_and_reduced_motion() {
    let mut animation = logo(true, 0);
    animation.cols = 80;
    animation.rows = 28;
    let sparks = animation.cells(0.35);
    animation.moving = false;
    assert_eq!(animation.cells(0.35), sparks);
    animation.still = true;
    let view = romacs_logo::View { cols: 80, rows: 28, cell_aspect: 0.5 };
    assert_eq!(animation.cells(0.35), romacs_logo::frame(view, 0.0));
    assert_ne!(animation.cells(0.35), sparks);
    animation.still = false;
    assert_eq!(animation.cells(13.0), romacs_logo::frame(view, 0.0), "it ends on its still frame");
}

#[test]
fn the_launch_logo_has_no_fallback_clock_and_retires_at_handoff() {
    let mut animations = TextAnimations::default();
    let mut launch = logo(true, 0);
    launch.kind = TextAnimationKind::LaunchLogo { colours: LogoColours::default() };
    launch.fps = 0;
    animations.replace(vec![(0, launch)]);
    assert_eq!(animations.motion(), Motion::default(), "no GPU placement, no frame demand");
    let mut scene = PageScene::new();
    scene.shown = Some(kurbo::Rect::new(0.0, 0.0, 200.0, 180.0));
    animations.running.get_mut(&0).unwrap().scene = Some(scene);
    assert_eq!(animations.motion(), Motion::looping(LOOP_RATE));
    animations.occlude(true);
    assert_eq!(animations.motion(), Motion::default());
    animations.occlude(false);
    assert_eq!(animations.motion(), Motion::looping(LOOP_RATE));
    let retired = animations.replace(vec![]);
    assert_eq!(animations.motion(), Motion::default());
    assert_eq!(retired.len(), 1);
}

/// The landing plays at the one-shots' rate as a scene; its cells, where the
/// GPU refused it, at the rate it registered.
#[test]
fn a_failed_scene_keeps_the_rate_of_its_cells() {
    let mut animations = TextAnimations { dynamic: true, ..Default::default() };
    animations.replace(vec![(1, logo(true, 0))]);
    let mut page = PageScene::new();
    page.shown = Some(kurbo::Rect::new(0.0, 0.0, 100.0, 80.0));
    animations.running.get_mut(&1).unwrap().scene = Some(page);
    assert_eq!(animations.motion(), Motion::one_shot());
    animations.running.get_mut(&1).unwrap().scene.as_mut().unwrap().failed = true;
    assert_eq!(animations.motion(), Motion::looping(25));
}
