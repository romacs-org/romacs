//! Scrolling documents on the clocks of the windows that show them: the
//! passes of the event loop and the frames they draw, at explicit times, with
//! a renderer that has no surface.
use super::{DOCUMENT, OTHER};
use std::collections::HashSet;
use std::num::NonZeroU16;
use std::sync::Arc;
use std::time::Duration;

use romacs_display_protocol::document::{DocumentChange, DocumentEvent, PageRect};
use romacs_display_protocol::frame_glyphs::FrameGlyphBuffer;
use romacs_display_protocol::frame_time::{EventTime, observe_platform_now};
use romacs_display_protocol::{DeviceScale, SurfaceState};
use romacs_renderer_wgpu::document::{Message, Opening, PageKey, PageSource, Pending, Picture};
use romacs_renderer_wgpu::gpu_policy::test_gpu;

use crate::render_thread::RenderApp;
use crate::render_thread::frame_sched::{FrameTick, LoopWake, NativeWindowId, SubmissionResult, frame_interval};
use crate::thread_comm::{EmacsComms, InputEvent, ThreadComms};

const MS: Duration = Duration::from_millis(1);
const SECOND: Duration = Duration::from_secs(1);
/// How late a wake is, on a machine at rest.
const LATE: Duration = Duration::from_micros(300);

/// Ten white pages, each made as soon as it is asked for.
struct Pages;

struct Made;
impl Pending for Made {
    fn cancel(&self) {}
}

impl PageSource for Pages {
    fn render(&self, key: PageKey, _: bool, done: Box<dyn FnOnce(Result<Picture, String>) + Send>) -> Box<dyn Pending> {
        done(Ok(Picture { width: key.width, height: 1, rgba: vec![255; key.width as usize * 4] }));
        Box::new(Made)
    }
    fn link_at(&self, _: u32, _: f32, _: f32) -> Option<DocumentEvent> { None }
    fn select(&self, _: u32, _: (f32, f32), _: (f32, f32)) -> Result<(String, Vec<PageRect>), String> { Err("no text".into()) }
    fn page_sizes(&self) -> Result<Vec<(f32, f32)>, String> { Ok(vec![(576.0, 776.0); 10]) }
}

struct Window {
    id: u64,
    hz: NonZeroU16,
    shows: u32,
    drawn: Vec<EventTime>,
}

struct Desk {
    app: RenderApp,
    emacs: EmacsComms,
    windows: Vec<Window>,
    /// Whether the displays hold a redraw to their next refresh.
    holds: bool,
    start: EventTime,
    now: EventTime,
    /// The frame, if any, that ended a scroll.
    ended: Option<EventTime>,
}

impl Desk {
    /// Windows on displays of some HZ, each showing a document, at rest.
    fn new(windows: &[(u16, u32)], holds: bool) -> Option<Self> {
        let Ok(renderer) = test_gpu::renderer(64, 32) else {
            eprintln!("skipped: no GPU adapter");
            return None;
        };
        let (emacs, render) = ThreadComms::new().split();
        let mut app = RenderApp::new(render, 800, 600, "test".to_string());
        app.renderer = Some(renderer);
        let start = observe_platform_now();
        for id in [DOCUMENT, OTHER] {
            app.documents.create(id, (600, 800));
            let opening = Opening { source: Arc::new(Pages), pages: 10, first_page: (576.0, 776.0) };
            app.documents.sender().send(Message::Opened(id, Ok(opening))).unwrap();
        }
        let windows = (1..).zip(windows).map(|(id, &(hz, shows))| {
            app.frame_windows.prepare_window(id, 800, 600, "viewer".into());
            let render = &mut app.frame_windows.get_mut(id).unwrap().render;
            render.set_surface_state(SurfaceState::from_device_size(800, 600, DeviceScale::new(1.0).unwrap()).unwrap());
            render.set_current_frame(Some(FrameGlyphBuffer::with_size(800.0, 600.0)));
            Window { id, hz: NonZeroU16::new(hz).unwrap(), shows, drawn: vec![] }
        }).collect();
        let mut desk = Self { app, emacs, windows, holds, start, now: start, ended: None };
        for _ in 0..500 {
            desk.app.serve_documents(desk.now);
            if !desk.app.documents.busy() { break; }
            std::thread::sleep(MS * 2);
        }
        for window in 0..desk.windows.len() { desk.draw(window); }
        // Not on a refresh of either display, as a key comes.
        desk.run(SECOND + MS * 2);
        desk.places();
        for window in &mut desk.windows { window.drawn.clear(); }
        Some(desk)
    }

    /// Draw a window, as `RenderApp::draw_frame` does.
    fn draw(&mut self, window: usize) {
        let Window { id, hz, shows, drawn } = &mut self.windows[window];
        let native = NativeWindowId(*id);
        let tick = FrameTick { frame_time: self.now, estimated_interval: frame_interval(*hz) };
        let asked = self.app.frame_coordinator.begin_frame(native, tick);
        let plan = if asked.should_present() { asked } else { self.app.frame_coordinator.platform_redraw_plan(native, tick, true) };
        self.app.renderer.as_mut().unwrap().set_frame_sample(tick.sample());
        self.app.frame_windows.get_mut(*id).unwrap().render.set_dirty(false);
        let moving = !self.app.documents.gliding().is_empty();
        self.app.prepare_frame_state_for_render(*id);
        if moving && self.app.documents.gliding().is_empty() { self.ended = Some(self.now); }
        self.app.frame_windows.get_mut(*id).unwrap().render.compositor.note_shown_surfaces(HashSet::from([*shows]));
        self.app.frame_coordinator.finish_frame(native, &plan, SubmissionResult::Submitted, self.now);
        drawn.push(self.now);
    }

    /// A pass of the event loop, and when it wakes by itself.
    fn pass(&mut self) -> Option<EventTime> {
        self.app.service_surfaces(self.now);
        let gliding = self.app.documents.gliding();
        for Window { id, hz, .. } in &self.windows {
            let motion = self.app.frame_windows.get_mut(*id).unwrap().render.motion(true, &gliding);
            self.app.frame_coordinator.pace_motion(NativeWindowId(*id), motion, self.holds, || *hz, self.now);
        }
        let frame = match self.app.frame_coordinator.service_deadlines(self.now).wake {
            LoopWake::At(at) => Some(at.event_time()),
            LoopWake::Idle => None,
        };
        let look = self.app.documents_deadline(self.now).map(|at| self.now.plus(at.duration_since(self.now.into_instant())));
        frame.into_iter().chain(look).min().map(|at| at.plus(LATE))
    }

    /// When the display delivers a window's redraw, if one is asked for.
    fn delivery(&self, window: &Window) -> Option<EventTime> {
        if !self.app.frame_coordinator.request_pending(NativeWindowId(window.id)) { return None; }
        let (Some(last), true) = (window.drawn.last(), self.holds) else { return Some(self.now) };
        let period = frame_interval(window.hz);
        let passed = last.saturating_since(self.start).as_nanos() / period.as_nanos();
        Some(self.now.max(self.start.plus(Duration::from_nanos_u128((passed + 1) * period.as_nanos()))))
    }

    /// Run the loop for SPAN; how often it woke.
    fn run(&mut self, span: Duration) -> usize {
        let end = self.now.plus(span);
        for passes in 1..5000 {
            let wake = self.pass();
            let delivery = self.windows.iter().enumerate().filter_map(|(i, window)| Some((self.delivery(window)?, i))).min();
            match (delivery, wake) {
                (Some((at, window)), wake) if at < end && wake.is_none_or(|wake| at <= wake) => {
                    self.now = at;
                    self.draw(window);
                }
                (_, Some(wake)) if wake < end => self.now = wake,
                _ => {
                    self.now = end;
                    return passes;
                }
            }
        }
        panic!("the loop never rests");
    }

    /// Lisp scrolls the document two screens on.
    fn scroll(&mut self) { self.app.handle_document_update(DOCUMENT, DocumentChange::Scroll { lines: 0.0, pages: 2.0 }); }

    /// How often Lisp was told where the document is since the last call.
    fn places(&self) -> usize {
        self.emacs.input_rx.try_iter().filter(|event| matches!(event, InputEvent::Document { id: DOCUMENT, event: DocumentEvent::Moved(_) })).count()
    }
}

/// The refreshes of an HZ display a scroll of two screens takes: 1440 pixels,
/// half a pixel left after 55 ms * ln 2880. The first frame comes at once, and
/// one shows the end; a slow window can owe one more for a fast one's end.
fn refreshes(hz: u16) -> usize { usize::from(hz) * 438 / 1000 }

/// A frame at each refresh until one shows the end, and then none: the frame
/// that drew the document asks for no other, and the loop wakes for no more. Its window's alone, and its end
/// told once. Defects: the frame's own write asks for the next; every window
/// is on the clock of a scroll it does not show; the loop polls beside it.
#[test]
fn a_scroll_draws_each_refresh_once_in_its_own_window() {
    for (hz, holds) in [(60, true), (60, false), (165, true), (165, false)] {
        let Some(mut desk) = Desk::new(&[(hz, DOCUMENT), (165, OTHER)], holds) else { return };
        desk.scroll();
        let passes = desk.run(SECOND);
        let (case, drawn) = (format!("{hz} Hz, held {holds}"), &desk.windows[0].drawn);
        assert!((refreshes(hz) + 1..=refreshes(hz) + 2).contains(&drawn.len()), "{case}: {} frames", drawn.len());
        // The display brings each held redraw. A wake asks for the others.
        assert!(passes <= drawn.len() * if holds { 1 } else { 2 } + 3, "{case}: {passes} passes, {} frames", drawn.len());
        assert_eq!((desk.ended.as_ref(), desk.places()), (drawn.last(), 1), "{case}");
        assert_eq!(desk.windows[1].drawn, [], "{case}: the other window");
        assert!(desk.run(SECOND * 60) < 3, "{case}: at rest");
        assert_eq!((desk.places(), desk.windows[0].drawn.last()), (0, desk.ended.as_ref()), "{case}");
    }
}

/// Two windows on displays of 60 and 165 Hz show one document. Each keeps to
/// its own refreshes, and both show the end, whichever frame came to it.
/// Defects: each step of the fast one asks for a frame of the slow one; the
/// last step stays with the window that drew it.
#[test]
fn two_windows_showing_a_scroll_keep_to_their_displays_and_both_end() {
    for holds in [true, false] {
        let Some(mut desk) = Desk::new(&[(60, DOCUMENT), (165, DOCUMENT)], holds) else { return };
        desk.scroll();
        desk.run(SECOND);
        let ended = desk.ended.expect("it ends");
        for window in &desk.windows {
            let (hz, drawn) = (window.hz.get(), window.drawn.len());
            assert!((refreshes(hz) + 1..=refreshes(hz) + 3).contains(&drawn), "{hz} Hz, held {holds}: {drawn} frames");
            assert!(window.drawn.last() >= Some(&ended), "{hz} Hz, held {holds}: it shows the end");
        }
        assert_eq!(desk.places(), 1);
        assert!(desk.run(SECOND * 60) < 3, "held {holds}: at rest");
    }
}

/// A document changes under a covered window: nothing is asked until the
/// window is shown again, and then one frame has the change. Defects: the
/// covered window's change is dropped, or drawn twice.
#[test]
fn a_change_under_a_covered_window_is_drawn_once_when_it_is_shown() {
    let Some(mut desk) = Desk::new(&[(60, DOCUMENT)], true) else { return };
    desk.app.handle_window_occluded(1, true);
    for shade in [0.1, 0.2] {
        desk.app.handle_document_update(DOCUMENT, DocumentChange::Background([shade; 3]));
        assert!(desk.run(SECOND) < 3);
    }
    assert_eq!(desk.windows[0].drawn, []);
    desk.app.handle_window_occluded(1, false);
    desk.run(SECOND);
    assert_eq!(desk.windows[0].drawn.len(), 1);
}

/// Its window covered midway, a scroll has no frame to move it. It ends all
/// the same and Lisp hears where, with no poll for it, and the window shows
/// it there once it is exposed. Defect: the document stands midway for as
/// long as the window is covered, and Lisp still has the old page.
#[test]
fn a_scroll_covered_midway_ends_without_a_frame() {
    let Some(mut desk) = Desk::new(&[(60, DOCUMENT)], true) else { return };
    desk.scroll();
    desk.run(MS * 100);
    let drawn = desk.windows[0].drawn.len();
    assert!(drawn > 3 && desk.places() == 0);
    desk.app.handle_window_occluded(1, true);
    assert!(desk.run(SECOND) < 5, "one wake to end it");
    assert_eq!((desk.windows[0].drawn.len(), desk.places()), (drawn, 1));
    desk.app.handle_window_occluded(1, false);
    desk.run(SECOND);
    assert_eq!((desk.windows[0].drawn.len(), desk.places()), (drawn + 1, 0));
}
