//! Native document views: what the evaluator, the render thread and the
//! renderer exchange about one document surface. The render thread owns the
//! view (scroll, zoom, marks) and draws pages the document engine renders;
//! Lisp sends requests and hears events. Coordinates on a page are PDF points
//! from its top-left corner; pages count from 1.

/// How wide a page is shown.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum DocumentFit {
    /// The surface's width.
    Width,
    /// The whole page in the surface.
    Page,
    /// Logical pixels per point.
    Scale(f32),
}

/// A rectangle on a page, in points: x0 y0 x1 y1.
pub type PageRect = [f32; 4];

/// A tinted area of a page: a search hit, an agent's mark, a note.
#[derive(Debug, Clone, PartialEq)]
pub struct DocumentMark {
    pub page: u32,
    pub rect: PageRect,
    /// sRGB components and alpha, each 0..=1.
    pub color: [f32; 4],
}

/// What Lisp asks of a live document view.
#[derive(Debug, Clone, PartialEq)]
pub enum DocumentChange {
    /// Follow SOURCE offscreen until all visible pixels are ready.
    Stage { source: u32, revision: u32 },
    /// The evaluator published this view. Report its first presentation.
    Publish,
    /// Scroll by `lines` lines plus `pages` surface heights (negative up),
    /// animated.
    Scroll { lines: f32, pages: f32 },
    /// Show `page` with point `y` of it at the surface's top (the page's top
    /// when None); `center` puts `y` a third of the way down instead.
    /// The next settled viewport answers the latest request's sequence.
    Goto { page: u32, y: Option<f32>, center: bool, sequence: u32 },
    Fit(DocumentFit),
    /// Zoom by a factor around the surface's centre.
    Zoom(f32),
    Invert(bool),
    /// Replace every mark.
    Marks(Vec<DocumentMark>),
    /// New logical size of the surface.
    Resize { width: u32, height: u32 },
    /// Page background shown around pages, sRGB 0..=1.
    Background([f32; 3]),
    /// Drop the text selection.
    Unselect,
}

/// Where the view is: the page at the surface's top third, how far down it
/// the surface's top is (points), and the scale (logical pixels per point).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DocumentPlace {
    pub page: u32,
    pub top: f32,
    pub scale: f32,
    /// The jump answered, zero for layout alone, or None for a user scroll.
    pub goto: Option<u32>,
}

/// A queued event can be overtaken by a native wheel or scale change.
#[derive(Debug, Clone, Default)]
pub struct DrawTicket(std::sync::Arc<std::sync::atomic::AtomicBool>);

impl PartialEq for DrawTicket {
    fn eq(&self, other: &Self) -> bool {
        std::sync::Arc::ptr_eq(&self.0, &other.0)
    }
}

impl DrawTicket {
    pub fn invalidate(&self) {
        self.0.store(true, std::sync::atomic::Ordering::Release);
    }

    #[must_use]
    pub fn current(&self) -> bool {
        !self.0.load(std::sync::atomic::Ordering::Acquire)
    }
}

/// The engine's hold on exactly the bytes it opened. Each ready event,
/// question and surface owns a reference independently. The display
/// protocol knows the metadata, but never needs to link the PDF engine.
pub struct EditionHandle {
    pub doc: u64,
    pub file: String,
    pub identity: String,
    pub private: bool,
    _owner: Box<dyn Send + Sync>,
}

impl EditionHandle {
    pub fn new(doc: u64, file: String, identity: String, private: bool, owner: impl Send + Sync + 'static) -> std::sync::Arc<Self> {
        std::sync::Arc::new(Self { doc, file, identity, private, _owner: Box::new(owner) })
    }
}

impl std::fmt::Debug for EditionHandle {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("Edition").field(&self.doc).finish()
    }
}

impl PartialEq for EditionHandle {
    fn eq(&self, other: &Self) -> bool {
        std::ptr::eq(self, other)
    }
}

/// What the render thread reports about one document view.
#[derive(Debug, Clone, PartialEq)]
pub enum DocumentEvent {
    /// The entire settled viewport was drawn at this revision.
    Staged { revision: u32, pages: u32, place: DocumentPlace, ticket: DrawTicket },
    Presented,
    /// Page count and the edition actually supplying the pages.
    Ready { pages: u32, edition: Option<std::sync::Arc<EditionHandle>> },
    /// Could not be opened. Terminal. `password` when it needs one.
    Failed { error: String, password: bool },
    /// The view moved or answered a jump, even one to the same place.
    Moved(DocumentPlace),
    /// A link was clicked: to a page (and point down it) or a URI.
    Link { page: Option<u32>, y: Option<f32>, uri: Option<String> },
    /// Text was selected with the pointer.
    Selected { page: u32, text: String, rects: Vec<PageRect> },
}

impl DocumentEvent {
    /// The Lisp event type symbol name.
    #[must_use]
    pub fn kind(&self) -> &'static str {
        match self {
            Self::Staged { .. } => "staged",
            Self::Presented => "presented",
            Self::Ready { .. } => "ready",
            Self::Failed { .. } => "failed",
            Self::Moved(_) => "moved",
            Self::Link { .. } => "link",
            Self::Selected { .. } => "selected",
        }
    }
}

/// A question about a document, answered by the document engine without
/// showing it (text for agents, the outline, search).
#[derive(Debug, Clone, PartialEq)]
pub enum DocumentQuery {
    /// Capture a stable private PDF on a worker.
    Snapshot,
    /// Open with the same clone-or-public policy as a surface.
    Edition,
    /// Ask about an existing edition, retaining it while the answer runs.
    Of(std::sync::Arc<EditionHandle>, Box<Self>),
    /// Its page count and title.
    Info,
    /// Every page's label, in order.
    Labels,
    /// Its headings, depth-first.
    Outline,
    /// A page's text.
    Text { page: u32 },
    /// A page's links.
    Links { page: u32 },
    /// Where TEXT is on pages FIRST to LAST, whatever its case.
    Search { first: u32, last: u32, text: String },
    /// Matching pages only, in page order.
    SearchPages { first: u32, last: u32, text: String },
    /// The text between two points of a page.
    Select { page: u32, from: (f32, f32), to: (f32, f32) },
    /// A PNG of a page, or of RECT of it, WIDTH pixels wide, written to FILE.
    Picture { page: u32, width: u32, file: std::path::PathBuf, rect: Option<PageRect> },
    /// A page's words with their boxes, those centred in RECT when given.
    Words { page: u32, rect: Option<PageRect> },
}

/// A link's destination: a page (and a point down it) or a URI.
#[derive(Debug, Clone, PartialEq)]
pub enum LinkTarget {
    Page { page: u32, y: Option<f32> },
    Uri(String),
}

/// The engine's answer to a [`DocumentQuery`], in the same order.
#[derive(Debug, Clone, PartialEq)]
pub enum DocumentAnswer {
    Edition(std::sync::Arc<EditionHandle>),
    Info { pages: u32, title: Option<String> },
    Labels(Vec<Option<String>>),
    /// (LEVEL TITLE PAGE) each.
    Outline(Vec<(u32, String, Option<u32>)>),
    Text(String),
    Links(Vec<(PageRect, LinkTarget)>),
    /// Each hit's page and boxes, one per line it covers, in page order.
    Hits(Vec<(u32, Vec<PageRect>)>),
    MatchingPages(Vec<u32>),
    Selection { text: String, rects: Vec<PageRect> },
    /// The PNG's size and the area of the page it shows, in points.
    Picture { width: u32, height: u32, area: PageRect },
    /// The words, and the same joined into lines, as labels read: (TEXT RECT) each.
    Words { words: Vec<(String, PageRect)>, lines: Vec<(String, PageRect)> },
}
