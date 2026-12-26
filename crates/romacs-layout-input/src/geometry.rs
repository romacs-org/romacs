//! Screen row and point geometry shared by redisplay and motion.

/// What laying a window out established about the text it published, in
/// byte offsets into that text: where its last displayed row ends (GNU's
/// `window_end_pos`) and how far its fully visible rows reach, which is
/// where point can be without redisplay choosing another start.
#[derive(Clone, Debug, PartialEq)]
pub struct WindowEnd {
    pub id: u64,
    /// The byte after the last displayed character.
    pub end: usize,
    /// Every position before this byte is on a fully visible row or one
    /// that starts above the text area: one past the text's length when its
    /// end position is on one too.
    pub visible_end: usize,
    /// The text area's height: the window's less its mode and header lines'.
    pub body_height: f32,
    /// The rows laid out from the window start, top to bottom, through the
    /// first that reaches the text area's bottom.
    pub rows: Vec<Row>,
    /// The text area's top in the frame, which the rows' Y count from.
    pub origin_y: f32,
    /// Display bytes of visible cells on reordered rows, in physical run order.
    pub visual_spans: Vec<std::ops::Range<usize>>,
    /// Where point shows, when a laid-out row holds it.
    pub point: Option<PointPlace>,
}

/// Where a query's goal x counts from: the text area's left edge
/// (line numbers included, as a pointer coordinate) or the text's left
/// edge (after any line-number gutter, as `vertical-motion`'s COLS).
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Goal {
    Window(f32),
    Text(f32),
}

/// How clipping maps the row holding point to display bytes.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub enum RowCoverage {
    /// Use the untruncated sides of point.
    #[default]
    Sides,
    /// Reordered text. See `WindowEnd::visual_spans`.
    Spans,
}

/// Point on its row, in pixels from the text area's left edge, as GNU's
/// `hscroll_window_tree` reads the cursor: X, where the cursor is drawn,
/// which a truncated row keeps inside the text area (`set_cursor_from_row`
/// puts it on the glyph past the row's last position); `LINE_X`, where point
/// is on its line laid out unscrolled and infinitely wide, from the
/// line's start; GUTTER, what stands before the text; whether
/// the row is TRUNCATED on the LEFT (scrolled) or RIGHT; and whether point
/// is `AT_EOL`, on its line's newline or the text's end.
#[derive(Clone, Copy, Debug, Default, PartialEq, romacs_snapshot::Snapshot)]
pub struct PointPlace {
    pub coverage: RowCoverage,
    /// Cursor cell width when horizontal scrolling starts at the right edge.
    pub rtl_width: Option<f32>,
    pub x: f32,
    pub line_x: f32,
    pub gutter: f32,
    /// The room a box keeps right of the line.
    pub right: f32,
    pub truncated_left: bool,
    pub truncated_right: bool,
    pub at_eol: bool,
}

/// One screen row: the byte it starts at, its top and its height.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Row {
    pub start: usize,
    pub y: f32,
    pub height: f32,
}
