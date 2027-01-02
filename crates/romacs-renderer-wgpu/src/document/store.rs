//! The render thread's document views: per surface, the view (a column of
//! pages, its scroll, zoom, marks, selection), the page pictures asked of
//! the document engine and those the GPU holds. Requests come from Lisp,
//! wheel and pointer input from the render thread; pictures and answers come
//! back from engine threads through one channel. The loop takes what came
//! ([`DocumentStore::serve`]); a window's frame moves the scrolls it shows
//! ([`DocumentStore::draw`]). Both redraw what changed through
//! [`DocumentGpuHost`]. Nothing here waits.

mod staging;
use staging::Presentation;

use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::time::{Duration, Instant};

use romacs_display_protocol::px;
use romacs_display_protocol::document::{DocumentChange, DocumentEvent, DocumentFit, DocumentMark, DocumentPlace, EditionHandle, PageRect};

use super::layout::{self, Column};
use super::{DocumentDraw, DocumentGpuHost, PageKey, PlacedPage, Tint};

/// How long a scroll takes to settle (its time constant).
const SCROLL_EASE: Duration = Duration::from_millis(55);
/// A frame this long ago is the last one before now: a refresh at 60 Hz, and a
/// little. A scroll sent elsewhere goes on from it. An older one means frames
/// stopped coming.
const LAST_FRAME: Duration = Duration::from_millis(20);
/// How long after a scroll's end the loop ends it itself, where no frame has:
/// its windows are covered or gone.
const UNDRAWN: Duration = Duration::from_millis(100);
/// A scroll this close to its target, in logical pixels, is there.
const THERE: f32 = 0.5;
/// Logical pixels a line of scrolling moves.
const LINE: f32 = 40.0;
/// Page pictures a surface keeps beyond those it shows.
const KEPT_PICTURES: usize = 16;
/// Maximum width and height of a page texture, in device pixels.
pub const MAX_PICTURE: u32 = 8192;
/// A press that moves less than this (logical pixels) is a click.
const CLICK_SLOP: f32 = 4.0;
const SELECTION: [f32; 4] = [0.35, 0.55, 1.0, 0.35];

/// A page picture made by the engine: opaque RGBA8 rows.
pub struct Picture {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

/// A render asked of the engine, which can be called off.
pub trait Pending: Send {
    fn cancel(&self);
}

/// One open document as the engine serves it. Calls that answer run on
/// engine threads; `link_at` and `select` may wait, and are made off the
/// render thread.
pub trait PageSource: Send + Sync {
    /// The engine's edition, when backed by a document.
    fn edition(&self) -> Option<Arc<EditionHandle>> { None }
    fn render(&self, key: PageKey, ahead: bool, done: Box<dyn FnOnce(Result<Picture, String>) + Send>) -> Box<dyn Pending>;
    fn link_at(&self, page: u32, x: f32, y: f32) -> Option<DocumentEvent>;
    /// Extract the selected text and highlight rectangles between `from` and `to`.
    ///
    /// # Errors
    /// Returns an error if the document engine fails to read the page.
    fn select(&self, page: u32, from: (f32, f32), to: (f32, f32)) -> Result<(String, Vec<PageRect>), String>;
    /// Every page's size in points, which reads every page.
    ///
    /// # Errors
    /// Returns an error if the document engine fails to read a page.
    fn page_sizes(&self) -> Result<Vec<(f32, f32)>, String>;
}

/// A document just opened: its source, its page count, and page 1's size
/// in points, at which every page is laid out until their own sizes come.
pub struct Opening {
    pub source: Arc<dyn PageSource>,
    pub pages: u32,
    pub first_page: (f32, f32),
}

/// What an open yields: the document; or why it failed, and whether a
/// password would open it.
pub type Opened = Result<Opening, (String, bool)>;

/// What comes back from engine threads.
pub enum Message {
    Opened(u32, Opened),
    Sizes(u32, Result<Vec<(f32, f32)>, String>),
    Picture(u32, PageKey, Result<Picture, String>),
    Event(u32, DocumentEvent),
}

/// Workers publish their answer before waking the render loop.
#[derive(Clone)]
pub struct DocumentSender {
    channel: Sender<Message>,
    wake: Arc<dyn Fn() + Send + Sync>,
}

impl DocumentSender {
    /// # Errors
    /// Returns the answer if the store has gone away.
    pub fn send(&self, message: Message) -> Result<(), std::sync::mpsc::SendError<Message>> {
        self.channel.send(message)?;
        (self.wake)();
        Ok(())
    }
}

/// Where a view's page sizes come from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Sizes {
    /// Every page laid out at page 1's size; asked for once a page is shown.
    Estimated,
    /// Asked for, not yet come: the loop keeps looking.
    Asked,
    /// The pages' own sizes laid out, or the estimate kept when they failed.
    Settled,
}

/// A press on a page, and where the pointer is now (column logical pixels).
#[derive(Debug, Clone, Copy)]
struct Drag {
    from: (f32, f32),
    to: (f32, f32),
}

/// A scroll under way: where it started and when.
#[derive(Debug, Clone, Copy)]
struct Glide {
    from: f32,
    since: Instant,
}

impl Glide {
    /// How far it still has to go to TARGET at NOW: a function of the time
    /// since it started alone, however many frames of however many windows
    /// moved it. None once it is there.
    fn left(self, target: f32, now: Instant) -> Option<f32> {
        let elapsed = now.saturating_duration_since(self.since).as_secs_f32();
        let left = (target - self.from) * (-elapsed / SCROLL_EASE.as_secs_f32()).exp();
        (left.abs() >= THERE).then_some(left)
    }

    /// When the loop is to end it, no frame having shown it at TARGET.
    fn overdue(self, target: f32) -> Instant {
        let eases = ((target - self.from).abs() / THERE).max(1.0).ln();
        self.since + SCROLL_EASE.mul_f32(eases) + UNDRAWN
    }
}

// SMELL(wide-struct): Presentation groups the draw ticket and its viewport.
// An open can fail before Stage arrives, so retargeting must preserve failed.
struct Doc {
    source: Option<Arc<dyn PageSource>>,
    sizes: Vec<(f32, f32)>,
    sizes_from: Sizes,
    logical: (u32, u32),
    fit: DocumentFit,
    column: Column,
    top: f32,
    target: f32,
    /// The scroll to `target`, once the loop took it up (`pass`). A new
    /// target drops it.
    glide: Option<Glide>,
    /// When a frame last moved a scroll.
    moved: Option<Instant>,
    invert: bool,
    background: [f32; 3],
    marks: Vec<DocumentMark>,
    selection: Option<(u32, Vec<PageRect>)>,
    drag: Option<Drag>,
    asked: HashMap<PageKey, Box<dyn Pending>>,
    held: Vec<PageKey>,
    /// Where Lisp last sent the view while the pages' own sizes are not
    /// laid out: gone to again once they are. Scrolling drops it.
    goal: Option<(u32, Option<f32>, bool)>,
    /// What the next settled viewport answers. Layout alone is sequence zero.
    answer: Option<u32>,
    told: Option<DocumentPlace>,
    sized: bool,
    dirty: bool,
    failed: bool,
    presentation: Presentation,
}

/// Every document view of the render thread.
pub struct DocumentStore {
    docs: HashMap<u32, Doc>,
    events: Vec<(u32, DocumentEvent)>,
    sender: DocumentSender,
    receiver: Receiver<Message>,
    scale: f32,
    /// Answers asked of engine threads and not yet taken.
    answers: Arc<std::sync::atomic::AtomicUsize>,
}

impl Default for DocumentStore {
    fn default() -> Self {
        let (channel, receiver) = channel();
        let sender = DocumentSender { channel, wake: Arc::new(|| {}) };
        Self { docs: HashMap::new(), events: Vec::new(), sender, receiver, scale: 1.0, answers: Arc::default() }
    }
}

impl Doc {
    fn new(logical: (u32, u32)) -> Self {
        Self {
            source: None, sizes: Vec::new(), sizes_from: Sizes::Estimated, logical, fit: DocumentFit::Width, column: layout::column(&[], 1.0, px::of(logical.0)),
            top: 0.0, target: 0.0, glide: None, moved: None, invert: false, background: [0.5, 0.5, 0.5], marks: Vec::new(), selection: None,
            drag: None, asked: HashMap::new(), held: Vec::new(), goal: None, answer: Some(0), told: None, sized: false, dirty: true, failed: false, presentation: Presentation::Live,
        }
    }

    fn surface(&self) -> (f32, f32) {
        (px::of(self.logical.0), px::of(self.logical.1))
    }

    /// Lay the pages out again at the fit, keeping the place at the top
    /// where it was and a scroll under way going on. A drag, measured in
    /// the old layout, ends.
    fn relayout(&mut self) {
        let anchor = self.column.anchor(self.top);
        let ahead = self.target - self.top;
        let scale = layout::fit_scale(self.fit, &self.sizes, self.surface());
        self.column = layout::column(&self.sizes, scale, self.surface().0);
        if let Some(anchor) = anchor {
            self.jump(self.column.height_at(anchor));
            self.target = (self.top + ahead).clamp(0.0, self.column.most(self.surface().1));
        }
        self.drag = None;
        self.dirty = true;
    }

    fn jump(&mut self, top: f32) {
        self.top = top.clamp(0.0, self.column.most(self.surface().1));
        self.target = self.top;
        self.glide = None;
        self.dirty = true;
    }

    fn scroll_by(&mut self, pixels: f32) {
        let target = (self.target + pixels).clamp(0.0, self.column.most(self.surface().1));
        // A key at the edge neither moves the view nor supersedes a jump.
        if target - self.target == 0.0 {
            return;
        }
        self.goal = None;
        self.answer = None;
        self.target = target;
        self.glide = None;
    }

    /// Take up at NOW a scroll asked for, and end one that is overdue. One
    /// sent elsewhere midway goes on from its last frame, so that it does not
    /// stand still until now.
    fn pass(&mut self, now: Instant) {
        if self.glide.is_none() && self.target - self.top != 0.0 {
            let since = self.moved.filter(|&at| now.saturating_duration_since(at) < LAST_FRAME).unwrap_or(now);
            self.glide = Some(Glide { from: self.top, since });
        }
        if self.glide.is_some_and(|glide| glide.overdue(self.target) <= now) {
            self.jump(self.target);
        }
    }

    /// Move the scroll under way to its place in a frame at NOW. The frame
    /// that comes to its end ends it.
    fn ease(&mut self, now: Instant) {
        let Some(glide) = self.glide else { return };
        self.moved = Some(now);
        let Some(left) = glide.left(self.target, now) else { return self.jump(self.target) };
        self.dirty |= self.target - left - self.top != 0.0;
        self.top = self.target - left;
    }

    fn goto(&mut self, page: u32, y: Option<f32>, center: bool) {
        if self.sizes_from != Sizes::Settled {
            self.goal = Some((page, y, center));
        }
        if self.sizes.is_empty() {
            return;
        }
        let i = (page.max(1) as usize - 1).min(self.sizes.len() - 1);
        let at = self.column.height_of(i, y.unwrap_or(0.0));
        let at = if center { at - self.surface().1 / 3.0 } else if y.is_none() { at - layout::GAP } else { at };
        self.jump(at);
    }

    fn ask_sizes(&mut self, id: u32, sender: &DocumentSender) {
        if self.sizes_from != Sizes::Estimated {
            return;
        }
        let Some(source) = self.source.clone() else { return };
        self.sizes_from = Sizes::Asked;
        let sender = sender.clone();
        std::thread::spawn(move || {
            let _ = sender.send(Message::Sizes(id, source.page_sizes()));
        });
    }

    fn place(&self) -> Option<DocumentPlace> {
        let (i, _) = self.column.page_at(self.top + self.surface().1 / 3.0)?;
        let top = ((self.top - self.column.tops[i]) / self.column.scale).max(0.0);
        Some(DocumentPlace { page: u32::try_from(i).unwrap_or(u32::MAX - 1) + 1, top, scale: self.column.scale, goto: Some(0) })
    }
}

impl DocumentStore {
    /// Install the event loop's wake before handing out any senders.
    pub fn wake_with(&mut self, wake: impl Fn() + Send + Sync + 'static) {
        self.sender.wake = Arc::new(wake);
    }

    /// A sender for engine threads, and a store to receive through it.
    #[must_use]
    pub fn sender(&self) -> DocumentSender {
        self.sender.clone()
    }

    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.docs.is_empty()
    }

    #[must_use]
    pub fn contains(&self, id: u32) -> bool {
        self.docs.contains_key(&id)
    }

    /// Whether the loop must come back soon: a view waits on the engine (an
    /// open, pages, an answer).
    #[must_use]
    pub fn busy(&self) -> bool {
        self.answers.load(std::sync::atomic::Ordering::Relaxed) > 0
            || self.docs.values().any(|doc| {
                !doc.asked.is_empty() || doc.sizes_from == Sizes::Asked || (doc.source.is_none() && !doc.failed)
            })
    }

    /// The views with a scroll under way: the frames of the windows showing
    /// them move it.
    #[must_use]
    pub fn gliding(&self) -> HashSet<u32> {
        self.docs.iter().filter(|(_, doc)| doc.glide.is_some()).map(|(id, _)| *id).collect()
    }

    /// When the loop is to end the first scroll no frame ends.
    #[must_use]
    pub fn overdue(&self) -> Option<Instant> {
        self.docs.values().filter_map(|doc| doc.glide.map(|glide| glide.overdue(doc.target))).min()
    }

    pub fn take_events(&mut self) -> Vec<(u32, DocumentEvent)> {
        std::mem::take(&mut self.events)
    }

    /// A new view `id`, `logical` pixels, whose document is opening: its
    /// opener sends [`Message::Opened`].
    pub fn create(&mut self, id: u32, logical: (u32, u32)) {
        self.docs.insert(id, Doc::new(logical));
    }

    /// The device pixels per logical one the surfaces are shown at.
    pub fn set_scale(&mut self, scale: f32) {
        if scale > 0.0 && (scale - self.scale).abs() > f32::EPSILON {
            self.scale = scale;
            for doc in self.docs.values_mut() {
                doc.presentation.invalidate();
                doc.sized = false;
                doc.dirty = true;
            }
        }
    }

    /// The renderer and its device are gone, and with them every view's
    /// target and page pictures. The pages being rendered are not: their
    /// pixels go to the renderer up when they come.
    pub fn renderer_lost(&mut self) {
        for doc in self.docs.values_mut() {
            doc.presentation.invalidate();
            doc.held.clear();
            doc.sized = false;
            doc.dirty = true;
        }
    }

    /// Return the superseded view to free immediately if it never reached
    /// the screen. Ordinary surface retirement waits for a frame, which
    /// may never come while the window is minimized.
    pub fn update(&mut self, id: u32, change: DocumentChange) -> Option<u32> {
        let doc = self.docs.get_mut(&id)?;
        match change {
            DocumentChange::Stage { source, revision } => {
                doc.presentation.invalidate();
                doc.presentation = Presentation::Following { source, revision, target: None, ticket: None };
                doc.dirty = true;
            }
            DocumentChange::Publish => {
                let Presentation::Following { source, .. } = doc.presentation else { return None };
                doc.presentation = Presentation::Publishing;
                return matches!(self.docs.get(&source)?.presentation, Presentation::Publishing).then_some(source);
            }
            DocumentChange::Scroll { lines, pages } => doc.scroll_by(lines * LINE + pages * (doc.surface().1 - 2.0 * LINE)),
            DocumentChange::Goto { page, y, center, sequence } => {
                doc.answer = Some(sequence);
                doc.told = None; // Even an unchanged viewport must answer.
                doc.goto(page, y, center);
            }
            DocumentChange::Fit(fit) => { doc.fit = fit; doc.relayout(); }
            DocumentChange::Zoom(factor) => { doc.fit = DocumentFit::Scale(doc.column.scale * factor); doc.relayout(); }
            DocumentChange::Invert(invert) => { doc.invert = invert; doc.dirty = true; }
            DocumentChange::Marks(marks) => { doc.marks = marks; doc.dirty = true; }
            DocumentChange::Resize { width, height } => {
                doc.logical = (width.max(1), height.max(1));
                doc.sized = false;
                doc.relayout();
            }
            DocumentChange::Background(color) => { doc.background = color; doc.dirty = true; }
            DocumentChange::Unselect => { doc.selection = None; doc.drag = None; doc.dirty = true; }
        }
        None
    }

    pub fn free(&mut self, id: u32, host: Option<&mut dyn DocumentGpuHost>) {
        if let Some(doc) = self.docs.remove(&id) {
            doc.asked.values().for_each(|pending| pending.cancel());
            if self.docs.is_empty() {
                // An empty store is never serviced. Drop queued replies and
                // disconnect outstanding workers before their openings arrive.
                (self.sender.channel, self.receiver) = channel();
            }
        }
        if let Some(host) = host {
            host.document_free(id);
        }
    }

    /// Scroll view `id` by `pixels` logical pixels at once (a wheel or a
    /// touchpad, which move as fast as the hand).
    pub fn wheel(&mut self, id: u32, pixels: f32) {
        if let Some(doc) = self.docs.get_mut(&id) {
            doc.scroll_by(pixels);
            doc.jump(doc.target);
            self.follow_views();
        }
    }

    /// The left button went down at (U, V) of view `id` (0..1 across it).
    pub fn press(&mut self, id: u32, (u, v): (f32, f32)) {
        if let Some(doc) = self.docs.get_mut(&id) {
            let at = (u * doc.surface().0, doc.top + v * doc.surface().1);
            doc.drag = Some(Drag { from: at, to: at });
        }
    }

    /// The pointer moved to (U, V) of view `id` with the button down.
    pub fn motion(&mut self, id: u32, (u, v): (f32, f32)) -> bool {
        let Some(doc) = self.docs.get_mut(&id) else { return false };
        let to = (u * doc.surface().0, doc.top + v * doc.surface().1);
        let Some(drag) = doc.drag.as_mut() else { return false };
        drag.to = to;
        doc.dirty = true;
        true
    }

    /// The button went up: a click follows a link, a drag selects text.
    pub fn release(&mut self, id: u32) {
        let Some(doc) = self.docs.get_mut(&id) else { return };
        let (Some(drag), Some(source)) = (doc.drag.take(), doc.source.clone()) else { return };
        doc.dirty = true;
        let (Some((page, from)), Some((other, to))) = (point_on(&doc.column, drag.from), point_on(&doc.column, drag.to)) else { return };
        let to = match other.cmp(&page) {
            std::cmp::Ordering::Equal => to,
            std::cmp::Ordering::Greater => (doc.column.sizes[page].0 / doc.column.scale, doc.column.sizes[page].1 / doc.column.scale),
            std::cmp::Ordering::Less => (0.0, 0.0),
        };
        let sender = self.sender.clone();
        let answers = self.answers.clone();
        answers.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let moved = (drag.to.0 - drag.from.0).hypot(drag.to.1 - drag.from.1) >= CLICK_SLOP;
        let page = u32::try_from(page).unwrap_or(u32::MAX - 1) + 1;
        std::thread::spawn(move || {
            let event = if moved {
                source.select(page, from, to).ok().map(|(text, rects)| DocumentEvent::Selected { page, text, rects })
            } else {
                source.link_at(page, from.0, from.1)
            };
            if let Some(event) = event {
                let _ = sender.send(Message::Event(id, event));
            }
            answers.fetch_sub(1, std::sync::atomic::Ordering::Relaxed);
        });
    }

    /// The loop's part, at NOW: take what engine threads sent, take up the
    /// scrolls asked for, and redraw the views that changed. One that scrolls
    /// is left to the next frame of a window showing it.
    pub fn serve(&mut self, now: Instant, host: &mut dyn DocumentGpuHost) {
        self.receive(host);
        for doc in self.docs.values_mut() { doc.pass(now); }
        self.redraw(|_, doc| doc.glide.is_none(), host);
    }

    /// The part of a frame at NOW, before it composites: move the scrolls of
    /// the views its window SHOWS, and redraw what changed.
    pub fn draw(&mut self, now: Instant, shows: impl Fn(u32) -> bool, host: &mut dyn DocumentGpuHost) {
        for (&id, doc) in &mut self.docs {
            if shows(id) { doc.ease(now); }
        }
        self.redraw(|id, doc| doc.glide.is_none() || shows(id), host);
    }

    /// Redraw the views that changed, of those WANTED, and tell the place of
    /// each that stands still.
    fn redraw(&mut self, wanted: impl Fn(u32, &Doc) -> bool, host: &mut dyn DocumentGpuHost) {
        self.follow_views();
        for (&id, doc) in &mut self.docs {
            if doc.failed || !doc.dirty || !wanted(id, doc) { continue; }
            match redraw(id, doc, self.scale, &self.sender, host) {
                Err(error) => doc.failure(id, error, &mut self.events),
                Ok(true) => {
                    if let Some(event) = doc.staged() { self.events.push((id, event)); }
                }
                Ok(false) => {}
            }
            if doc.glide.is_none() && !doc.presentation.staging() {
                tell_place(id, doc, &mut self.events);
            }
        }
    }

    fn receive(&mut self, host: &mut dyn DocumentGpuHost) {
        while let Ok(message) = self.receiver.try_recv() {
            match message {
                Message::Opened(id, opened) => self.opened(id, opened),
                Message::Sizes(id, sizes) => self.sized(id, sizes),
                Message::Picture(id, key, picture) => self.pictured(id, key, picture, host),
                Message::Event(id, event) => self.event(id, event),
            }
        }
    }

    fn opened(&mut self, id: u32, opened: Opened) {
        let Some(doc) = self.docs.get_mut(&id) else { return };
        match opened {
            Ok(Opening { pages: 0, .. }) => {
                doc.failed = true;
                self.events.push((id, DocumentEvent::Failed { error: "Document has no pages".into(), password: false }));
            }
            Ok(Opening { source, pages, first_page }) => {
                let edition = source.edition();
                doc.source = Some(source);
                doc.sizes = vec![first_page; pages as usize];
                doc.relayout();
                if let Some((page, y, center)) = doc.goal {
                    doc.goto(page, y, center);
                }
                self.events.push((id, DocumentEvent::Ready { pages, edition }));
            }
            Err((error, password)) => {
                doc.failed = true;
                self.events.push((id, DocumentEvent::Failed { error, password }));
            }
        }
    }

    fn pictured(&mut self, id: u32, key: PageKey, picture: Result<Picture, String>, host: &mut dyn DocumentGpuHost) {
        let Some(doc) = self.docs.get_mut(&id) else { return };
        if doc.asked.remove(&key).is_none() {
            return;
        }
        let scale = self.scale;
        let uploaded = picture.and_then(|p| {
            ensure_target(id, doc, scale, host)?;
            host.document_page_upload(id, key, p.width, p.height, &p.rgba)
        });
        let shown = doc.column.visible(doc.top, doc.top + doc.surface().1).contains(&(key.page as usize - 1));
        match uploaded {
            Ok(()) => {
                doc.held.retain(|k| *k != key);
                doc.held.push(key);
                // One made ahead changes nothing on the screen.
                doc.dirty |= shown;
            }
            Err(error) => {
                if shown && key == wanted_key(doc, key.page as usize - 1, scale) {
                    if doc.presentation.staging() {
                        doc.failure(id, format!("page {}: {error}", key.page), &mut self.events);
                    } else {
                        // The live view can recover a cleared private cache.
                        self.events.push((id, DocumentEvent::Failed { error, password: false }));
                    }
                }
                if shown {
                    doc.ask_sizes(id, &self.sender);
                }
            }
        }
    }

    /// Every page's size came: lay the pages out at them, the place at the
    /// top kept, or the place Lisp last sent the view to gone to again. A
    /// page tree with fewer pages than its count claimed gives fewer sizes,
    /// and the view shows those pages.
    fn sized(&mut self, id: u32, sizes: Result<Vec<(f32, f32)>, String>) {
        let Some(doc) = self.docs.get_mut(&id) else { return };
        doc.sizes_from = Sizes::Settled;
        if let Presentation::Following { target, .. } = &mut doc.presentation {
            *target = None;
            doc.dirty = true;
        }
        let goal = doc.goal.take();
        match sizes {
            Ok(sizes) if !sizes.is_empty() && sizes != doc.sizes => {
                doc.sizes = sizes;
                doc.relayout();
            }
            Ok(sizes) if sizes.is_empty() => doc.failure(id, "Empty page layout".into(), &mut self.events),
            Ok(_) => {}
            Err(error) => return doc.failure(id, format!("page sizes: {error}"), &mut self.events),
        }
        if let Some((page, y, center)) = goal {
            doc.goto(page, y, center);
        }
    }

    fn event(&mut self, id: u32, event: DocumentEvent) {
        let Some(doc) = self.docs.get_mut(&id) else { return };
        if let DocumentEvent::Selected { page, rects, .. } = &event {
            doc.selection = Some((*page, rects.clone()));
            doc.dirty = true;
        }
        self.events.push((id, event));
    }
}

/// The page and point under column position AT.
fn point_on(column: &Column, at: (f32, f32)) -> Option<(usize, (f32, f32))> {
    let (i, y) = column.page_at(at.1)?;
    Some((i, ((at.0 - column.left(i)) / column.scale, y)))
}

fn tell_place(id: u32, doc: &mut Doc, events: &mut Vec<(u32, DocumentEvent)>) {
    if let Some(place) = doc.place() {
        let goto = doc.answer.replace(0);
        if Some(place) != doc.told {
            doc.told = Some(place);
            events.push((id, DocumentEvent::Moved(DocumentPlace { goto, ..place })));
        }
    }
}

/// The picture of page I (zero-based) DOC wants at SCALE device pixels per logical one.
fn wanted_key(doc: &Doc, i: usize, scale: f32) -> PageKey {
    let (w, h) = doc.column.sizes[i];
    let most = px::of(MAX_PICTURE) * (w / h.max(1.0)).min(1.0);
    let width = px::extent((w * scale).round().clamp(1.0, most.max(1.0)));
    PageKey { page: u32::try_from(i).unwrap_or(u32::MAX - 1) + 1, width, invert: doc.invert }
}

/// Give DOC's surface a target of its size at SCALE, unless it has one.
fn ensure_target(id: u32, doc: &mut Doc, scale: f32, host: &mut dyn DocumentGpuHost) -> Result<(), String> {
    if !doc.sized {
        host.document_target(id, doc.logical, scale)?;
        doc.sized = true;
    }
    Ok(())
}

/// Redraw DOC's surface: its target, the pages it shows (or their nearest
/// pictures meanwhile), and ask for what is missing.
fn redraw(id: u32, doc: &mut Doc, scale: f32, sender: &DocumentSender, host: &mut dyn DocumentGpuHost) -> Result<bool, String> {
    doc.dirty = false;
    if doc.presentation.staging() {
        doc.ask_sizes(id, sender);
        if doc.sizes_from != Sizes::Settled || matches!(doc.presentation, Presentation::Following { target: None, .. }) {
            return Ok(false);
        }
    }
    ensure_target(id, doc, scale, host)?;
    let shown = doc.column.visible(doc.top, doc.top + doc.surface().1);
    ask(id, doc, &shown, scale, sender);
    forget(id, doc, &shown, scale, host);
    if doc.presentation.staging() && (shown.is_empty() || !shown.clone().all(|i| doc.held.contains(&wanted_key(doc, i, scale)))) {
        return Ok(false);
    }
    let draw = drawing(doc, &shown, scale);
    let result = host.document_draw(id, &draw);
    if !draw.pages.is_empty() {
        doc.ask_sizes(id, sender);
    }
    result.map(|()| doc.presentation.staging())
}

/// The pages to keep ready: those shown, and the next two and one before.
fn wanted(doc: &Doc, shown: &std::ops::Range<usize>) -> std::ops::Range<usize> {
    shown.start.saturating_sub(1)..(shown.end + 2).min(doc.sizes.len())
}

fn ask(id: u32, doc: &mut Doc, shown: &std::ops::Range<usize>, scale: f32, sender: &DocumentSender) {
    let Some(source) = doc.source.clone() else { return };
    let keys: Vec<(PageKey, bool)> = wanted(doc, shown).map(|i| (wanted_key(doc, i, scale), !shown.contains(&i))).collect();
    doc.asked.retain(|key, pending| {
        let keep = keys.iter().any(|(k, _)| k == key);
        if !keep { pending.cancel(); }
        keep
    });
    for (key, ahead) in keys {
        if doc.held.contains(&key) || doc.asked.contains_key(&key) {
            continue;
        }
        let sender = sender.clone();
        let pending = source.render(key, ahead, Box::new(move |picture| {
            let _ = sender.send(Message::Picture(id, key, picture));
        }));
        doc.asked.insert(key, pending);
    }
}

/// Drop the pictures past the limit, those of pages farthest from view first.
fn forget(id: u32, doc: &mut Doc, shown: &std::ops::Range<usize>, scale: f32, host: &mut dyn DocumentGpuHost) {
    let near = wanted(doc, shown);
    let current: Vec<PageKey> = near.clone().map(|i| wanted_key(doc, i, scale)).collect();
    let distance = |key: &PageKey| {
        let i = key.page as usize - 1;
        let off = if i < near.start { near.start - i } else { i.saturating_sub(near.end) };
        off * 2 + usize::from(!current.contains(key))
    };
    while doc.held.len() > KEPT_PICTURES + near.len() {
        let Some((index, _)) = doc.held.iter().enumerate().max_by_key(|(_, key)| distance(key)) else { break };
        let key = doc.held.remove(index);
        host.document_page_drop(id, key);
    }
}

/// The best picture held of page I: the wanted one, else the nearest in width.
fn best_held(doc: &Doc, i: usize, scale: f32) -> Option<PageKey> {
    let want = wanted_key(doc, i, scale);
    doc.held.iter().copied().filter(|k| k.page == want.page && k.invert == want.invert)
        .min_by_key(|k| k.width.abs_diff(want.width))
}

fn drawing(doc: &Doc, shown: &std::ops::Range<usize>, scale: f32) -> DocumentDraw {
    let px = |r: [f32; 4]| [r[0] * scale, (r[1] - doc.top) * scale, r[2] * scale, (r[3] - doc.top) * scale];
    let mut pages = Vec::new();
    let mut tints = Vec::new();
    for i in shown.clone() {
        let (w, h) = doc.column.sizes[i];
        let (x, y) = (doc.column.left(i), doc.column.tops[i]);
        let rect = px([x, y, x + w, y + h]);
        match best_held(doc, i, scale) {
            Some(key) => pages.push(PlacedPage { key, rect }),
            None => tints.push(Tint { rect, color: if doc.invert { [0.0, 0.0, 0.0, 1.0] } else { [1.0, 1.0, 1.0, 1.0] } }),
        }
    }
    tints.extend(overlays(doc, shown).into_iter().map(|(rect, color)| Tint { rect: px(rect), color }));
    DocumentDraw { background: doc.background, pages, tints }
}

/// The marks, the selection and the drag box over the pages shown, in
/// column logical pixels.
fn overlays(doc: &Doc, shown: &std::ops::Range<usize>) -> Vec<([f32; 4], [f32; 4])> {
    let on_page = |page: u32, r: &PageRect| {
        let i = page as usize - 1;
        shown.contains(&i).then(|| {
            let (x, y, s) = (doc.column.left(i), doc.column.tops[i], doc.column.scale);
            [x + r[0] * s, y + r[1] * s, x + r[2] * s, y + r[3] * s]
        })
    };
    let mut out: Vec<_> = doc.marks.iter().filter_map(|m| on_page(m.page, &m.rect).map(|r| (r, m.color))).collect();
    if let Some((page, rects)) = &doc.selection {
        out.extend(rects.iter().filter_map(|r| on_page(*page, r)).map(|r| (r, SELECTION)));
    }
    if let Some(drag) = doc.drag {
        let (a, b) = (drag.from, drag.to);
        out.push(([a.0.min(b.0), a.1.min(b.1), a.0.max(b.0), a.1.max(b.1)], [SELECTION[0], SELECTION[1], SELECTION[2], 0.15]));
    }
    out
}

#[cfg(test)]
mod tests;
