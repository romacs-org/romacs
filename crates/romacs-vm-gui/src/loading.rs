//! The launch screen: from the window's first moment until the session's
//! first frame. The host lays out the still logo, startup messages and
//! progress on their own thread before any VM can. The render thread
//! draws the landing scene over the logo's cells from its assembled pose.
//! A progress change replaces the text without restarting the motion.
//!
//! Progress is reported, never guessed.  Every startup phase
//! (`startup::mark_phase`) and every step Lisp reports
//! (`romacs-startup-progress`: the init's loads, the agents a server
//! restores, a restart's buffers) is an event.  The bar is paced by the
//! last launch's events, which `launch-profile.json` in the user's Romacs
//! state directory keeps.  The bar sits between the times the last launch
//! reached the newest event seen and the one after it, and moves with the
//! clock in between.  It never passes an event before that event happens,
//! and an event the last launch did not have holds it still.  Nothing is
//! hidden or refused: the screen only shows what startup says it does.
//! A planned restart's bar gives startup its first half and the buffers
//! that are back, as Lisp counts them, the second.
mod look;
mod screen;

use romacs_display_protocol::px;
use romacs_display_runtime::paint_host::{INITIAL_FRAME, PaintSender};
pub use look::{Colours, Look};
use screen::{Shown, snapshot};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

/// What a first launch says while it builds its world.
pub const FIRST_START: &str = "Preparing Romacs (first start)...";

/// How often the painter checks for new progress or a resize.
const PERIOD: Duration = Duration::from_millis(40);
/// How often it looks for the window's size before its first frame, and
/// for how long: a window none sizes shows the frame as asked for.
const SIZE_LOOK: Duration = Duration::from_millis(2);
const SIZE_WAIT: Duration = Duration::from_secs(10);
/// The bar's end until the session's first frame takes over.
const CAP: f64 = 0.97;
/// With no launch measured yet, the seconds at which the bar is half full:
/// it then nears its end and never reaches it.
const FIRST_GUESS: f64 = 4.0;
/// The bar's width at most, in columns.
const BAR: u32 = 48;

fn filled_cells(filled: f64, width: u32) -> usize {
    px::extent64((filled.clamp(0.0, 1.0) * f64::from(width)).round()) as usize
}

/// The words over the bar once startup failed.
const FAILED: &str = "Startup failed";
/// The rows a failed startup's error shows at most.
const ERROR_ROWS: usize = 8;
/// A failed step's colour.
const FAILED_COLOUR: u32 = 0x00ff_5f59;
/// The stage of the step a failed startup was at.
const FAILED_STAGE: &str = "failed";

/// One launch's events in order: each key (a stage, `#N` after it when it
/// came N times) and its time in seconds since the screen began.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Profile {
    pub events: Vec<(String, f64)>,
}

impl Profile {
    fn read(path: &std::path::Path) -> Self {
        let parsed = std::fs::read_to_string(path).ok().and_then(|text| serde_json::from_str::<serde_json::Value>(&text).ok());
        let events = parsed.as_ref().and_then(|value| value.get("events")).and_then(serde_json::Value::as_array)
            .map(|events| events.iter().filter_map(|event| Some((event.get(0)?.as_str()?.to_owned(), event.get(1)?.as_f64()?))).collect())
            .unwrap_or_default();
        Self { events }
    }

    fn write(&self, path: &std::path::Path) -> std::io::Result<()> {
        let json = serde_json::json!({"events": self.events.iter().map(|(key, at)| serde_json::json!([key, (at * 1000.0).round() / 1000.0])).collect::<Vec<_>>()});
        let staged = path.with_extension("json.new");
        if let Some(dir) = path.parent() { std::fs::create_dir_all(dir)?; }
        std::fs::write(&staged, json.to_string())?;
        std::fs::rename(staged, path)
    }
}

/// Where the bar is, 0 to [`CAP`], ELAPSED seconds into a launch that saw
/// SEEN, paced by EXPECTED (the last launch's events): from the furthest
/// of them seen, so that two which change places do not take it back.
#[must_use]
pub fn fraction(expected: &Profile, seen: &[(String, f64)], elapsed: f64) -> f64 {
    let Some(total) = expected.events.last().map(|event| event.1.max(0.1)) else {
        return (elapsed / (elapsed + FIRST_GUESS)).min(CAP);
    };
    let reached = seen.iter().filter_map(|(key, _)| expected.events.iter().position(|(k, _)| k == key)).max();
    let (low, high) = match reached {
        Some(i) => (expected.events[i].1, expected.events.get(i + 1).map_or(total, |event| event.1)),
        None => (0.0, expected.events.first().map_or(total, |event| event.1)),
    };
    (elapsed.clamp(low, high.max(low)) / total).min(CAP)
}

/// A step that failed, which keeps a line of its own under the bar.
#[derive(Clone, Debug, PartialEq)]
struct Step {
    stage: String,
    label: String,
}

/// What startup reported so far, while the screen shows.
struct Report {
    began: Instant,
    reduced: bool,
    expected: Profile,
    seen: Vec<(String, f64)>,
    counts: HashMap<String, u32>,
    label: String,
    /// The steps that failed, in that order.
    steps: Vec<Step>,
    /// The share of a planned restart's buffers that is back.
    restored: Option<f64>,
    /// Wakes the painter for one of them.
    painter: Wake,
    /// When startup failed, in seconds since the screen began, and why.
    failed: Option<(f64, String)>,
}

static REPORT: Mutex<Option<Report>> = Mutex::new(None);

fn report() -> std::sync::MutexGuard<'static, Option<Report>> {
    REPORT.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

impl Report {
    fn new(expected: Profile) -> Self {
        Self { began: Instant::now(), reduced: false, expected, seen: vec![], counts: HashMap::new(), label: "Opening the world".to_owned(), steps: vec![], restored: None, painter: Wake::default(), failed: None }
    }

    /// STAGE reached, now at LABEL (empty: the words stay); one that FAILED
    /// says LABEL on its own line.  COUNT is how many it did, and of how many.
    fn step(&mut self, stage: &str, label: &str, failed: bool, count: Option<(u32, u32)>) {
        if stage == "restore" && let (Some(share), Some((done, of))) = (&mut self.restored, count) {
            *share = share.max(if done >= of { 1.0 } else { f64::from(done) / f64::from(of) });
            // The last one is back a few milliseconds before the session's
            // first frame: the painter cannot leave it to its next look.
            self.painter.signal(Signal::Look);
        }
        let n = self.counts.entry(stage.to_owned()).or_insert(0);
        *n += 1;
        let key = if *n == 1 { stage.to_owned() } else { format!("{stage}#{n}") };
        self.seen.push((key, self.began.elapsed().as_secs_f64()));
        if failed {
            let line = Step { stage: stage.to_owned(), label: if label.is_empty() { stage.to_owned() } else { label.to_owned() } };
            match self.steps.iter_mut().find(|s| s.stage == stage) {
                Some(known) => *known = line,
                None => self.steps.push(line),
            }
        } else if !label.is_empty() {
            label.clone_into(&mut self.label);
        }
    }

    /// Startup failed with ERROR: the step it was at fails, and the bar
    /// stops where it was.
    /// Startup failed with ERROR: the step it was at fails, FIRST (the
    /// first error of Romacs's Lisp startup went on past, often its cause)
    /// shows above ERROR, and the bar stops where it was.
    fn fail(&mut self, error: &str, first: Option<&str>) {
        let at = std::mem::replace(&mut self.label, FAILED.to_owned());
        self.step(FAILED_STAGE, &at, true, None);
        let shown = if let Some(first) = first.filter(|first| *first != error) {
            format!("{first}\n\nThen: {error}")
        } else {
            error.to_owned()
        };
        self.failed = Some((self.began.elapsed().as_secs_f64(), shown));
    }

    /// What the screen says now.
    fn now(&self) -> Now {
        let elapsed = self.failed.as_ref().map_or_else(|| self.began.elapsed().as_secs_f64(), |(at, _)| *at);
        let paced = fraction(&self.expected, &self.seen, elapsed);
        let filled = self.restored.map_or(paced, |share| paced / 2.0 + share * (1.0 - paced / 2.0));
        Now { reduced: self.reduced, label: self.label.clone(), filled, steps: self.steps.clone(),
              error: self.failed.as_ref().map(|(_, error)| error.clone()) }
    }
}

/// Follow the same motion preference as the session as soon as Lisp
/// publishes it. A session past its first frame has no report.
pub(crate) fn motion_reduced(reduced: bool) {
    if let Some(report) = report().as_mut() { report.reduced = reduced; }
}

/// Startup reached STAGE, now at LABEL (empty: the words stay).  Nothing
/// once the screen has gone, or when none shows.
pub fn step(stage: &str, label: &str) { let _ = step_ended(stage, label, false, None); }

/// [`step`], for a step that may have FAILED or has a COUNT (done, of):
/// whether a screen showed it.
#[must_use]
pub fn step_ended(stage: &str, label: &str, failed: bool, count: Option<(u32, u32)>) -> bool {
    report().as_mut().map(|report| report.step(stage, label, failed, count)).is_some()
}

/// Startup failed with ERROR: the screen shows the step it was at failed,
/// ERROR under it with FIRST above it (the first error of Romacs's Lisp
/// startup went on past), and its bar stopped.  Nothing when no screen
/// shows.
pub fn fail(error: &str, first: Option<&str>) {
    if let Some(report) = report().as_mut() { report.fail(error, first); }
}

/// What a finished startup phase (`startup::mark_phase`) leads to next,
/// in the user's words; None keeps the words.
fn after(phase: &str) -> Option<&'static str> {
    Some(match phase {
        "world-open" => "Restoring the world",
        "world-restored" | "world-none" => "Starting Lisp",
        "session-lisp" => "Loading your init",
        "user-init" => "Finishing startup",
        "finish-loadup" => "Starting the session",
        "server" => "Opening windows",
        _ => return None,
    })
}

/// Startup phase PHASE ended: an event, with what comes next.
pub fn phase(phase: &str) {
    if let Some(report) = report().as_mut() { report.phase(phase); }
}

impl Report {
    fn phase(&mut self, phase: &str) { self.step(phase, after(phase).unwrap_or(""), false, None); }
}

/// What the screen says at one moment.
#[derive(Clone, Debug, Default, PartialEq)]
struct Now {
    reduced: bool,
    label: String,
    /// The bar, 0 to 1.
    filled: f64,
    steps: Vec<Step>,
    /// Why startup failed, once it did.
    error: Option<String>,
}

impl Now {
    /// Whether NEXT shows what this does: the same words and steps, the
    /// bar at the same cell.
    fn looks_like(&self, next: &Self) -> bool {
        self.reduced == next.reduced && self.label == next.label && self.steps == next.steps && self.error == next.error && filled_cells(self.filled, BAR) == filled_cells(next.filled, BAR)
    }
}

/// The words, the bar, the failed steps and a failure's error now.
fn view() -> Option<Now> {
    report().as_ref().map(Report::now)
}

/// The user's Romacs state directory's profile of launches.
pub fn profile_path() -> Option<PathBuf> {
    std::env::var_os("XDG_STATE_HOME").map(PathBuf::from).filter(|path| path.is_absolute())
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/state")))
        .map(|state| state.join("romacs/launch-profile.json"))
}

/// What the painter is to do before its [`PERIOD`] is over.
#[derive(Clone, Copy, Default, PartialEq)]
enum Signal { #[default] Wait, Look, Stop }

/// The painter's signal, shared with [`Loading`] and [`Report`]: it wakes at
/// once, to look for news or for good, instead of at the end of a sleep.
#[derive(Clone, Default)]
struct Wake(Arc<(Mutex<Signal>, Condvar)>);

impl Wake {
    fn lock(&self) -> std::sync::MutexGuard<'_, Signal> {
        self.0.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn is_stopped(&self) -> bool { *self.lock() == Signal::Stop }

    fn signal(&self, signal: Signal) {
        let mut now = self.lock();
        if *now != Signal::Stop { *now = signal; }
        self.0.1.notify_all();
    }

    /// Wait for a signal, DURATION at most: whether it is to stop.
    fn wait_timeout(&self, duration: Duration) -> bool {
        let (mut now, _) = self.0.1.wait_timeout_while(self.lock(), duration, |now| *now == Signal::Wait)
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if *now == Signal::Look { *now = Signal::Wait; }
        *now == Signal::Stop
    }
}

/// The screen: [`Loading::finish`] hands its window to the session;
/// dropped unfinished (startup failed first) it stops, and keeps no pace.
pub struct Loading {
    stop: Wake,
    thread: Option<std::thread::JoinHandle<u64>>,
    profile: Option<PathBuf>,
    /// Whether the first frame painted, once asked: the painter's answer.
    first: std::sync::mpsc::Receiver<bool>,
    painted: std::cell::OnceCell<bool>,
    /// The presentation after every one the painter may have submitted:
    /// where the session starts should the painter panic.
    next: Arc<std::sync::atomic::AtomicU64>,
}

impl Loading {
    /// Whether the screen's first frame painted, waiting for it to be.
    pub fn shown(&self) -> bool {
        *self.painted.get_or_init(|| self.first.recv().unwrap_or(false))
    }

    /// End the screen; the presentation the session's own frames start
    /// at, after every one this screen may have submitted.  This launch's
    /// events become the next one's pace.
    pub fn finish(mut self) -> u64 {
        self.stop.signal(Signal::Stop);
        let joined = self.thread.take().map(std::thread::JoinHandle::join);
        // After the join the painter's answer is in, or it never will be.
        let shown = self.shown();
        let presentation = match joined {
            None => 1,
            Some(Ok(presentation)) => presentation,
            Some(Err(_)) => {
                eprintln!("romacs: the launch screen's painter panicked");
                if !shown { frame_event(Some("loading painter stopped")); }
                report().take();
                self.next.load(std::sync::atomic::Ordering::SeqCst)
            }
        };
        if let Some(report) = report().take() && shown && let Some(path) = self.profile.take() {
            let mut events = report.seen;
            events.push(("first-frame".to_owned(), report.began.elapsed().as_secs_f64()));
            // Beside the first frame, not before it.
            std::thread::spawn(move || {
                if let Err(error) = (Profile { events }).write(&path) {
                    eprintln!("romacs: launch profile {}: {error}", path.display());
                }
            });
        }
        presentation
    }
}

impl Drop for Loading {
    /// Unfinished: the painter stops and lets the window go, and what was
    /// reported is dropped.  After `finish`, nothing is left to do.
    fn drop(&mut self) {
        self.stop.signal(Signal::Stop);
        if let Some(thread) = self.thread.take() { let _ = thread.join(); }
        report().take();
    }
}

/// `romacs-world`'s `loading-frame`: the first frame painted, or ERROR.
fn frame_event(error: Option<&str>) {
    let event = serde_json::json!({"event": "loading-frame", "painted": error.is_none(), "error": error});
    crate::stderr::diagnostic_event("romacs-world", &event);
}

/// Say whether the screen's first frame PAINTED: on stderr (`romacs-world`'s
/// `loading-frame`) and to the session through TX ([`Loading::shown`]).
/// One that failed takes the screen's report with it.
fn first_frame(painted: &Result<(), String>, tx: &std::sync::mpsc::Sender<bool>) {
    frame_event(painted.as_ref().err().map(String::as_str));
    let _ = tx.send(painted.is_ok());
    if painted.is_err() { report().take(); }
}

/// A frame laid out, and what moves over it.
type Scene = (romacs_display_protocol::frame_glyphs::FrameGlyphBuffer, Vec<(u64, romacs_display_protocol::text_animation::TextAnimation)>);

struct Painter<'a> {
    sender: &'a PaintSender,
    look: &'a Look,
    engine: Option<romacs_layout::LayoutEngine>,
    // Braille can be taller than a face's cell. Retain the logo scale that
    // left room for the words and bar at each window size.
    scales: HashMap<(u32, u32), f64>,
}

impl Painter<'_> {
    fn paint(&mut self, presentation: u64, size: (u32, u32), now: &Now) -> Result<(), String> {
        let (frame, animations) = self.lay_out(presentation, size, now)?;
        self.sender.submit_scene(frame, vec![], animations, false)
    }

    fn lay_out(&mut self, presentation: u64, size: (u32, u32), now: &Now) -> Result<Scene, String> {
        let engine = match &mut self.engine {
            Some(engine) => engine,
            None => self.engine.insert(crate::bundled_fonts::layout_engine()?),
        };
        let cell = engine.frame_metrics(&self.look.face)?;
        let scale = self.scales.entry(size).or_insert(1.0);
        let mut tries = 0;
        loop {
            let shown = Shown {
                reduced: now.reduced, scale: *scale, label: &now.label, filled: now.filled, steps: &now.steps,
                error: now.error.as_deref(),
            };
            let (screen, logo) = snapshot(self.look, size, cell, &shown);
            let length = screen.windows[0].snapshot.text.utf8.len();
            let (frame, ends) = engine.layout_frame(&std::rc::Rc::new(screen), presentation, None)?;
            tries += 1;
            if tries > 5 || ends.first().is_none_or(|end| end.visible_end > length) {
                // Animation keys for Lisp windows include the window id.
                // The host's own logo uses zero until the first session paint.
                return Ok((frame, logo.into_iter().map(|logo| (0, logo)).collect()));
            }
            *scale *= 0.88;
        }
    }

    fn run(&mut self, initial: (u32, u32), stopped: &Wake, submitted: &std::sync::atomic::AtomicU64,
           first_tx: &std::sync::mpsc::Sender<bool>) -> u64 {
        let sender = self.sender;
        let mut now = view().unwrap_or_default();
        // Nothing shows before the GPU has the window, and only then is its
        // size known: a frame laid out for a guess would jump at the next.
        // This layout finds the fonts meanwhile.
        if sender.window_size(INITIAL_FRAME).is_none() && self.lay_out(1, initial, &now).is_ok() {
            let end = Instant::now() + SIZE_WAIT;
            while sender.window_size(INITIAL_FRAME).is_none() && Instant::now() < end && !stopped.wait_timeout(SIZE_LOOK) {}
            now = view().unwrap_or_default();
        }
        let size = || sender.window_size(INITIAL_FRAME).unwrap_or(initial);
        let (mut presentation, mut shown) = (1, size());
        let painted = self.paint(presentation, shown, &now);
        first_frame(&painted, first_tx);
        // A first frame that failed may still have been submitted.
        if painted.is_err() { return presentation + 1; }
        while !stopped.wait_timeout(PERIOD) {
            let (next, size_now) = (view().unwrap_or_default(), size());
            if now.looks_like(&next) && size_now == shown { continue; }
            (now, shown) = (next, size_now);
            // Counted before it is painted: a frame submitted and not
            // rendered in time still holds its presentation.
            presentation += 1;
            submitted.store(presentation + 1, std::sync::atomic::Ordering::SeqCst);
            if self.paint(presentation, shown, &now).is_err() { break; }
            // Paced by the renderer: the next frame waits for this one, a
            // slow one only slows the motion. In slices, so a stop (the
            // session's first frame) ends the wait at once rather than
            // after a frame's second.
            let end = Instant::now() + Duration::from_secs(1);
            while !stopped.is_stopped()
                && sender.wait_for_render(INITIAL_FRAME, presentation, Duration::from_millis(20)).is_err()
                && Instant::now() < end {}
        }
        presentation + 1
    }
}

/// Show the screen as presentation 1, before any VM can, laid out by an
/// engine of its own on a thread of its own in LOOK, once the bundled fonts
/// are registered; it keeps reporting until [`Loading::finish`].  The
/// caller goes on meanwhile; the painter says whether the first frame
/// painted (`romacs-world`'s `loading-frame`, [`Loading::shown`]).
/// Painted means submitted: the first frame waits for the window's size, which the GPU's start gives.
/// PROFILE paces the bar, and this launch's events are written there when
/// it ends.  RESTORING: a planned restart, whose buffers have a share.
///
/// # Errors
/// Returns an error if the loading thread cannot start. A failure painting its
/// first frame is reported separately through [`Loading::shown`].
pub fn start(sender: Arc<PaintSender>, size: (u32, u32), look: Look, profile: Option<PathBuf>, restoring: bool) -> Result<Loading, String> {
    let expected = profile.as_deref().map(Profile::read).unwrap_or_default();
    let stop = Wake::default();
    *report() = Some(Report { restored: restoring.then_some(0.0), painter: stop.clone(), ..Report::new(expected) });
    let stopped = stop.clone();
    let next = Arc::new(std::sync::atomic::AtomicU64::new(2));
    let submitted = next.clone();
    let (first_tx, first) = std::sync::mpsc::channel();
    let thread = std::thread::Builder::new().name("romacs-loading".into()).spawn(move || {
        Painter { sender: &sender, look: &look, engine: None, scales: HashMap::new() }
            .run(size, &stopped, &submitted, &first_tx)
    }).map_err(|e| {
        let error = e.to_string();
        frame_event(Some(&error));
        error
    })?;
    Ok(Loading { stop, thread: Some(thread), profile, first, painted: std::cell::OnceCell::new(), next })
}

#[cfg(test)]
mod tests;
