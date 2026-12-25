//! Pure window geometry: rectangles, split/resize/prepared-size validation,
//! proportional subtree layout, frame band reservation, insets/dividers, and
//! window-part hit testing.
//!
//! Operates strictly on plain IDs, dimensions and node snapshots — no VM,
//! Lisp values, or GC.

/// Canonical character cell metrics (line height and column width in pixels).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CellSize {
    pub line: u32,
    pub column: u32,
}

impl CellSize {
    /// Minimum pixel extent for a live window along `axis`.
    #[must_use]
    pub const fn min_window_extent(self, axis: SplitAxis) -> u32 {
        match axis {
            SplitAxis::Horizontal => 2 * self.column,
            SplitAxis::Vertical => self.line,
        }
    }

    /// Canonical cell unit along `axis`.
    #[must_use]
    pub const fn unit(self, axis: SplitAxis) -> u32 {
        match axis {
            SplitAxis::Horizontal => self.column,
            SplitAxis::Vertical => self.line,
        }
    }

    /// Whether a window rectangle of `width` x `height` satisfies the safe minimum.
    #[must_use]
    pub const fn is_safe_window(self, width: u32, height: u32) -> bool {
        width >= 2 * self.column && height >= self.line
    }

    /// Whether a top-level frame text area of `width` x `height` satisfies the
    /// safe minimum (at least two lines and two columns, non-zero cell metrics).
    #[must_use]
    pub const fn is_safe_frame(self, width: u32, height: u32) -> bool {
        self.line > 0
            && self.column > 0
            && (height as u64) >= 2 * (self.line as u64)
            && (width as u64) >= 2 * (self.column as u64)
    }
}

/// Axis along which a combination window divides its children or a resize runs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SplitAxis {
    Horizontal,
    Vertical,
}

impl SplitAxis {
    #[must_use]
    pub const fn from_horizontal(horizontal: bool) -> Self {
        if horizontal { Self::Horizontal } else { Self::Vertical }
    }

    #[must_use]
    pub const fn is_horizontal(self) -> bool {
        matches!(self, Self::Horizontal)
    }
}

/// Axis-aligned pixel rectangle in frame coordinates.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Rect {
    pub x: u32,
    pub y: u32,
    pub width: u32,
    pub height: u32,
}

impl Rect {
    #[must_use]
    pub const fn new(x: u32, y: u32, width: u32, height: u32) -> Self {
        Self { x, y, width, height }
    }

    #[must_use]
    pub const fn origin(self, axis: SplitAxis) -> u32 {
        match axis {
            SplitAxis::Horizontal => self.x,
            SplitAxis::Vertical => self.y,
        }
    }

    #[must_use]
    pub const fn extent(self, axis: SplitAxis) -> u32 {
        match axis {
            SplitAxis::Horizontal => self.width,
            SplitAxis::Vertical => self.height,
        }
    }
}

/// Plain snapshot of a window node for prepared-size validation and application.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PreparedNode {
    pub index: usize,
    pub new_pixel: u32,
    pub axis: SplitAxis,
    pub children: Vec<PreparedNode>,
}

/// Result of placing one node along a resized axis.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AxisPlacement {
    pub index: usize,
    pub edge: u32,
    pub extent: u32,
}

/// Validate GNU's prepared-size invariant for `node` along `axis`, optionally
/// omitting the child whose `index` matches `omit` (used during deletion).
#[must_use]
pub fn validate_prepared(node: &PreparedNode, axis: SplitAxis, cell: CellSize, omit: Option<usize>) -> bool {
    if node.children.is_empty() {
        return node.new_pixel >= cell.min_window_extent(axis);
    }
    let mut sum = 0u64;
    for child in &node.children {
        if omit == Some(child.index) {
            continue;
        }
        if !validate_prepared(child, axis, cell, omit) {
            return false;
        }
        if node.axis == axis {
            sum += u64::from(child.new_pixel);
        } else if child.new_pixel != node.new_pixel {
            return false;
        }
    }
    node.axis != axis || sum == u64::from(node.new_pixel)
}

/// Validate that `root`'s prepared size equals `expected_size` and its subtree
/// passes [`validate_prepared`].
#[must_use]
pub fn validate_prepared_root(
    root: &PreparedNode,
    axis: SplitAxis,
    expected_size: u32,
    cell: CellSize,
    omit: Option<usize>,
) -> bool {
    root.new_pixel == expected_size && validate_prepared(root, axis, cell, omit)
}

/// Compute the `(index, edge, extent)` placements for `node` and its subtree
/// along `axis` starting at `edge`.
pub fn plan_prepared_edges(
    node: &PreparedNode,
    axis: SplitAxis,
    edge: u32,
    out: &mut Vec<AxisPlacement>,
) {
    out.push(AxisPlacement { index: node.index, edge, extent: node.new_pixel });
    let same = node.axis == axis;
    let mut at = edge;
    for child in &node.children {
        plan_prepared_edges(child, axis, at, out);
        if same {
            at = at.saturating_add(child.new_pixel);
        }
    }
}

/// Validate a split of a window with `old_extent` into `(old_new_pixel, new_pixels)`
/// along `axis`, assuming the existing subtree already passed `validate_prepared`.
#[must_use]
pub fn split_sizes_fit(
    old_extent: u32,
    old_new_pixel: u32,
    new_pixels: u32,
    axis: SplitAxis,
    cell: CellSize,
) -> bool {
    new_pixels >= cell.min_window_extent(axis)
        && new_pixels.checked_add(old_new_pixel) == Some(old_extent)
}

/// Starting edges `(old_edge, new_edge)` along the split axis when splitting a
/// window starting at `origin`.
#[must_use]
pub const fn split_edges(origin: u32, old_new_pixel: u32, new_pixels: u32, before: bool) -> (u32, u32) {
    if before {
        (origin + new_pixels, origin)
    } else {
        (origin, origin + old_new_pixel)
    }
}

/// Remaining `new_total` for a newly split window given its parent's extent,
/// canonical cell unit, and the sum of its siblings' `new_total` values.
#[must_use]
pub fn split_new_total(parent_extent: u32, unit: u32, sibling_totals_sum: i64) -> i64 {
    let parent_total = i64::from(parent_extent / unit.max(1));
    parent_total.saturating_sub(sibling_totals_sum)
}

/// Normal-size fraction for a child promoted during window recombination.
#[must_use]
pub fn recombine_normal_share(child_extent: u32, parent_extent: u32) -> f64 {
    f64::from(child_extent) / f64::from(parent_extent.max(1))
}

/// Plain snapshot of a window node for proportional geometry planning.
#[derive(Clone, Debug, PartialEq)]
pub struct PlanNode {
    pub index: usize,
    pub width: u32,
    pub height: u32,
    pub axis: SplitAxis,
    pub normal_lines: Option<f64>,
    pub children: Vec<PlanNode>,
}

/// Placed rectangle produced by [`plan_subtree_geometry`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PlacedRect {
    pub index: usize,
    pub rect: Rect,
}

/// Failure when planning a window subtree into a target rectangle.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PlanError {
    BelowSafeMinimum,
}

/// Cumulative normal sizes of a vertical combination's children, or all zeros
/// (last child takes all growth) when any child has no numeric normal size.
#[must_use]
pub fn growth_shares(children: &[PlanNode]) -> Vec<f64> {
    let normals: Option<Vec<f64>> = children.iter().map(|c| c.normal_lines).collect();
    match normals {
        Some(normals) => normals
            .iter()
            .scan(0.0, |sum, &n| {
                *sum += n;
                Some(*sum)
            })
            .collect(),
        None => vec![0.0; children.len()],
    }
}

/// Plan `node`'s subtree inside `rect`, distributing vertical mini-window
/// growth `(now, wanted)` proportionally by children's `normal_lines`.
///
/// # Errors
///
/// Returns [`PlanError::BelowSafeMinimum`] when any node's planned rectangle
/// is smaller than two columns wide or one line tall.
#[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "window pixel coordinates fit within u32 after clamping to [edge, total]")]
pub fn plan_subtree_geometry(
    node: &PlanNode,
    rect: Rect,
    growth: (i64, i64),
    cell: CellSize,
    out: &mut Vec<PlacedRect>,
) -> Result<(), PlanError> {
    if !cell.is_safe_window(rect.width, rect.height) {
        return Err(PlanError::BelowSafeMinimum);
    }
    out.push(PlacedRect { index: node.index, rect });
    if node.children.is_empty() {
        return Ok(());
    }
    let horizontal = node.axis.is_horizontal();
    let shares = if horizontal { Vec::new() } else { growth_shares(&node.children) };
    let total = i64::from(rect.extent(node.axis));
    let old_total = i64::from(if horizontal { node.width } else { node.height });
    let stable = if horizontal { (old_total, total) } else { (old_total - growth.0, total - growth.1) };
    let (mut old_edge, mut edge, mut accum) = (0i64, 0i64, (0i64, 0i64));
    let count = node.children.len();
    for (i, child) in node.children.iter().enumerate() {
        old_edge += i64::from(if horizontal { child.width } else { child.height });
        let (child_growth, next) = if horizontal {
            let next = if i + 1 == count { total } else { old_edge * total / old_total.max(1) };
            (growth, next)
        } else {
            step_vertical_child(i, count, &shares, old_edge, total, stable, growth, &mut accum)
        };
        let next = next.clamp(edge, total);
        let size = (next - edge) as u32;
        let child_rect = if horizontal {
            Rect::new(rect.x + edge as u32, rect.y, size, rect.height)
        } else {
            Rect::new(rect.x, rect.y + edge as u32, rect.width, size)
        };
        plan_subtree_geometry(child, child_rect, child_growth, cell, out)?;
        edge = next;
    }
    Ok(())
}

#[expect(clippy::too_many_arguments, reason = "internal step helper carrying the vertical loop scalars")]
fn step_vertical_child(
    index: usize,
    count: usize,
    shares: &[f64],
    old_edge: i64,
    total: i64,
    (stable_old, stable_new): (i64, i64),
    growth: (i64, i64),
    accum: &mut (i64, i64),
) -> ((i64, i64), i64) {
    let upto = (
        share_at(index, count, shares, growth.0),
        share_at(index, count, shares, growth.1),
    );
    let stable_edge = old_edge - upto.0;
    let next = if index + 1 == count {
        total
    } else {
        stable_edge * stable_new / stable_old.max(1) + upto.1
    };
    let delta = (upto.0 - accum.0, upto.1 - accum.1);
    *accum = upto;
    (delta, next)
}

#[expect(clippy::cast_possible_truncation, clippy::cast_precision_loss, reason = "mini-window growth in pixels fits safely in f64/i64")]
fn share_at(index: usize, count: usize, shares: &[f64], growth: i64) -> i64 {
    if index + 1 == count {
        growth
    } else {
        (shares[index] * growth as f64).round() as i64
    }
}

/// Frame text area inside a symmetric internal border.
#[must_use]
pub fn frame_inner_size(native_width: u32, native_height: u32, border: u32) -> Option<(u32, u32)> {
    let double = border.checked_mul(2)?;
    Some((native_width.checked_sub(double)?, native_height.checked_sub(double)?))
}

/// Inputs describing a top-level frame's chrome bands.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TopFrameChrome {
    pub inner_width: u32,
    pub inner_height: u32,
    pub cell: CellSize,
    /// Previous canonical line height before this layout, used with
    /// `mini_reserved` to recover the current mini-window growth (`now`).
    pub prev_line: u32,
    pub mini_lines: u32,
    pub mini_reserved: u32,
    pub hosted_mini: bool,
    pub tab_bar_lines: u32,
}

/// Computed band reservations and rectangles for a top-level frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TopFrameBands {
    pub mini_height: u32,
    pub tab_bar_height: u32,
    pub root_rect: Rect,
    pub mini_rect: Option<Rect>,
    pub growth: (i64, i64),
}

/// Compute a top-level frame's root and mini-window rectangles, chrome band
/// heights, and vertical mini-window growth `(now, wanted)`.
#[must_use]
pub fn plan_top_frame_bands(chrome: TopFrameChrome) -> TopFrameBands {
    let line = chrome.cell.line;
    let mini_height = if chrome.hosted_mini {
        0
    } else {
        chrome
            .mini_lines
            .saturating_mul(line)
            .min(chrome.inner_height.saturating_sub(line))
    };
    let now = (i64::from(chrome.prev_line) - i64::from(chrome.mini_reserved)).min(0);
    let wanted = if chrome.hosted_mini {
        0
    } else {
        i64::from(line) - i64::from(mini_height)
    };
    let tab_bar_height = chrome
        .tab_bar_lines
        .saturating_mul(line)
        .min(chrome.inner_height.saturating_sub(mini_height + line));
    let root_height = chrome.inner_height.saturating_sub(mini_height + tab_bar_height);
    let root_rect = Rect::new(0, tab_bar_height, chrome.inner_width, root_height);
    let mini_rect = (!chrome.hosted_mini).then(|| {
        Rect::new(0, chrome.inner_height.saturating_sub(mini_height), chrome.inner_width, mini_height)
    });
    TopFrameBands {
        mini_height,
        tab_bar_height,
        root_rect,
        mini_rect,
        growth: (now, wanted),
    }
}

/// Check whether `mini_new_pixel` and `root_new_pixel` preserve the combined
/// height of root + mini-window, returning the new mini-window line count.
#[must_use]
pub fn resize_mini_window_lines(
    root_height: u32,
    mini_height: u32,
    root_new_pixel: u32,
    mini_new_pixel: u32,
    line: u32,
) -> Option<u32> {
    if mini_new_pixel == 0 || root_height.checked_add(mini_height) != root_new_pixel.checked_add(mini_new_pixel) {
        return None;
    }
    Some((mini_new_pixel / line.max(1)).max(1))
}

/// Right and bottom divider widths for a window at `window` within `root`.
#[must_use]
pub const fn window_dividers(
    window: Rect,
    root: Rect,
    is_mini: bool,
    is_child_frame: bool,
    frame_dividers: [u32; 2],
) -> [u32; 2] {
    if is_mini || (frame_dividers[0] == 0 && frame_dividers[1] == 0) {
        return [0, 0];
    }
    let bottommost = window.y + window.height >= root.y + root.height;
    let below = !bottommost || !is_child_frame;
    [
        if rightmost(window, root) { 0 } else { frame_dividers[0] },
        if below { frame_dividers[1] } else { 0 },
    ]
}

/// What stands beside a window's text, left and right, in pixels: its
/// margins, its fringes and its right divider. Where the text starts, how
/// wide it is and what a pixel beside it hits all come from here.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Sides {
    pub margins: [u32; 2],
    /// How much of each margin, on the far side of the rest of it, is only
    /// what centring the text leaves empty.
    pub room: [u32; 2],
    pub fringes: [u32; 2],
    /// The fringes stand outside the margins, not between them and the text.
    pub fringes_outside_margins: bool,
    pub divider: u32,
}

impl Sides {
    /// MARGINS, in columns COLUMN wide, as pixels.
    #[must_use]
    pub fn margin_pixels(margins: [u32; 2], column: u32) -> [u32; 2] { margins.map(|columns| columns.saturating_mul(column)) }

    /// The sides of a window WIDTH wide whose text takes MEASURE pixels at
    /// most: what it leaves over widens the margins alike, an odd pixel on
    /// the right.
    #[must_use]
    pub fn centred(self, width: u32, measure: Option<u32>) -> Self {
        let Some(measure) = measure else { return self };
        let (rest, [left, right]) = (self.shown_width(width).saturating_sub(measure), self.margins);
        let room = [rest / 2, rest.div_ceil(2)];
        Self { margins: [left + room[0], right + room[1]], room, ..self }
    }

    /// Where the text starts, from the window's left edge.
    #[must_use]
    pub const fn start(self) -> u32 { self.margins[0].saturating_add(self.fringes[0]) }

    /// The text's width in a window WIDTH wide: negative where the sides
    /// alone are wider, as a split can leave a window with margins.
    #[must_use]
    pub fn body_width(self, width: u32) -> i64 {
        let sides = [self.margins[0], self.margins[1], self.fringes[0], self.fringes[1], self.divider];
        i64::from(width) - sides.map(i64::from).iter().sum::<i64>()
    }

    /// The text's width where a window shows it: none at least.
    #[must_use]
    pub fn shown_width(self, width: u32) -> u32 { u32::try_from(self.body_width(width)).unwrap_or(0) }

    /// Whether a window WIDTH wide keeps the two COLUMNs of text GNU's
    /// `set-window-fringes` and `set-window-margins` ask for. They leave
    /// the divider out.
    #[must_use]
    pub fn leave_text(self, width: u32, column: u32) -> bool {
        Self { divider: 0, ..self }.body_width(width) >= 2 * i64::from(column)
    }

    /// The text's box in WINDOW, above its BOTTOM divider.
    #[must_use]
    pub fn text_rect(self, window: Rect, bottom: u32) -> Rect {
        Rect {
            x: window.x + self.start(),
            y: window.y,
            width: self.shown_width(window.width),
            height: window.height.saturating_sub(bottom),
        }
    }

    /// Where each side starts, from the window's left edge, beside text
    /// BODY wide: `[[left_fringe, left_margin], [right_fringe, right_margin]]`.
    #[must_use]
    pub fn edges(self, body: i64) -> [[i64; 2]; 2] {
        let [fringes, margins, room] = [self.fringes, self.margins, self.room].map(|side| side.map(i64::from));
        let right = i64::from(self.start()) + body;
        if self.fringes_outside_margins {
            [[0, fringes[0] + room[0]], [right + margins[1], right]]
        } else {
            [[margins[0], room[0]], [right, right + fringes[1]]]
        }
    }

    /// The part X is in beside or on text BODY wide. The room beside a
    /// centred text is the text's: a click there is on the row it is beside.
    fn part(self, body: i64, x: i64) -> Part {
        let start = i64::from(self.start());
        if (start..start + body).contains(&x) { return Part::Text; }
        let [fringes, margins] = [self.fringes, self.margins].map(|side| side.map(i64::from));
        let (left, past) = (x < start, x - start - body);
        let fringe = match (left, self.fringes_outside_margins) {
            (true, true) => x < fringes[0],
            (true, false) => x >= margins[0],
            (false, true) => past >= margins[1],
            (false, false) => past < fringes[1],
        };
        let [margin_left, margin_right] = self.edges(body).map(|edges| edges[1]);
        match (left, fringe) {
            (true, true) => Part::LeftFringe,
            (false, true) => Part::RightFringe,
            (true, false) if x >= margin_left => Part::LeftMargin,
            (false, false) if x < margin_right + margins[1] - i64::from(self.room[1]) => Part::RightMargin,
            _ => Part::Text,
        }
    }
}

/// Stable `(columns, rows)` body cell dimensions for a planned window size.
#[expect(clippy::cast_possible_truncation, reason = "clamped to u16::MAX before cast")]
#[must_use]
pub fn stable_body_cells(
    width: u32,
    height: u32,
    sides: Sides,
    bottom_divider: u32,
    has_mode_line: bool,
    cell: CellSize,
) -> (u16, u16) {
    let columns = (sides.shown_width(width) / cell.column.max(1)).clamp(2, u32::from(u16::MAX)) as u16;
    let band = u32::from(has_mode_line);
    let rows = (height.saturating_sub(bottom_divider) / cell.line.max(1))
        .saturating_sub(band)
        .clamp(1, u32::from(u16::MAX)) as u16;
    (columns, rows)
}

/// Whether WINDOW reaches the right edge of its frame's ROOT.
#[must_use]
pub const fn rightmost(window: Rect, root: Rect) -> bool { window.x + window.width >= root.x + root.width }

/// Vertical text-area height in pixels for `window-body-height` / `window-text-height`:
/// the window less its mode, tab and header lines and its bottom divider.
#[must_use]
pub fn body_height_pixels(window_height: u32, mode_line: i64, tab_line: i64, header_line: i64, bottom_divider: u32) -> i64 {
    i64::from(window_height) - mode_line - tab_line - header_line - i64::from(bottom_divider)
}

/// Convert pixel extent into whole canonical cells (floor or ceiling).
#[must_use]
pub fn total_cells(pixels: u32, unit: u32, ceiling: bool) -> i64 {
    let unit = unit.max(1);
    i64::from(if ceiling { pixels.div_ceil(unit) } else { pixels / unit })
}

/// Compute a validated `set-window-new-pixel` result in `0..=i32::MAX`.
#[must_use]
pub fn compute_new_pixel(current: u32, delta: i64, add: bool) -> Option<u32> {
    let base = if add { i64::from(current) } else { 0 };
    base.checked_add(delta)
        .and_then(|n| u32::try_from(n).ok())
        .filter(|&n| i32::try_from(n).is_ok())
}

/// A part of a window, as `coordinates_in_window` names it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Part {
    Text,
    ModeLine,
    TabLine,
    HeaderLine,
    LeftFringe,
    RightFringe,
    LeftMargin,
    RightMargin,
    RightDivider,
    BottomDivider,
}

impl Part {
    /// The symbol that names it in a mouse position, `None` for the text area.
    #[must_use]
    pub const fn name(self) -> Option<&'static str> {
        Some(match self {
            Self::Text => return None,
            Self::ModeLine => "mode-line",
            Self::TabLine => "tab-line",
            Self::HeaderLine => "header-line",
            Self::LeftFringe => "left-fringe",
            Self::RightFringe => "right-fringe",
            Self::LeftMargin => "left-margin",
            Self::RightMargin => "right-margin",
            Self::RightDivider => "right-divider",
            Self::BottomDivider => "bottom-divider",
        })
    }
}

/// Plain pixel dimensions needed to classify coordinates inside a window.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct WindowPartMetrics {
    pub width: i64,
    pub height: i64,
    pub body_width: i64,
    pub sides: Sides,
    pub mode_line: i64,
    /// The tab line above the header line (Romacs's pane header).
    pub tab_line: i64,
    pub header_line: i64,
    pub bottom_divider: i64,
}

/// Classify pixel `(x, y)` relative to a window's top-left corner (`window.c`
/// `coordinates_in_window`).
#[must_use]
pub fn part_at(m: WindowPartMetrics, x: i64, y: i64) -> Part {
    let bottom = m.height - m.bottom_divider;
    if y >= bottom { return Part::BottomDivider; }
    if x >= m.width - i64::from(m.sides.divider) { return Part::RightDivider; }
    if y >= bottom - m.mode_line { return Part::ModeLine; }
    if y < m.tab_line { return Part::TabLine; }
    if y < m.tab_line + m.header_line { return Part::HeaderLine; }
    m.sides.part(m.body_width, x)
}

#[cfg(test)]
mod tests {
    use super::*;

    const CELL: CellSize = CellSize { line: 20, column: 10 };

    #[test]
    fn prepared_validation_checks_sum_cross_axis_minimums_and_omit() {
        let tree = PreparedNode {
            index: 0,
            new_pixel: 400,
            axis: SplitAxis::Horizontal,
            children: vec![
                PreparedNode { index: 1, new_pixel: 200, axis: SplitAxis::Vertical, children: vec![] },
                PreparedNode { index: 2, new_pixel: 200, axis: SplitAxis::Vertical, children: vec![] },
            ],
        };
        assert!(validate_prepared_root(&tree, SplitAxis::Horizontal, 400, CELL, None));
        assert!(!validate_prepared_root(&tree, SplitAxis::Horizontal, 390, CELL, None));
        // Cross-axis requires every child's new_pixel to match the parent's.
        assert!(!validate_prepared(&tree, SplitAxis::Vertical, CELL, None));

        // Omitting child 2 fails unless child 1 absorbed its pixels.
        assert!(!validate_prepared(&tree, SplitAxis::Horizontal, CELL, Some(2)));
        let resized_for_delete = PreparedNode {
            index: 0,
            new_pixel: 400,
            axis: SplitAxis::Horizontal,
            children: vec![
                PreparedNode { index: 1, new_pixel: 400, axis: SplitAxis::Vertical, children: vec![] },
                PreparedNode { index: 2, new_pixel: 10, axis: SplitAxis::Vertical, children: vec![] },
            ],
        };
        assert!(validate_prepared_root(&resized_for_delete, SplitAxis::Horizontal, 400, CELL, Some(2)));

        // Leaf below minimum width (2 * column = 20) fails.
        let tiny = PreparedNode { index: 0, new_pixel: 19, axis: SplitAxis::Vertical, children: vec![] };
        assert!(!validate_prepared(&tiny, SplitAxis::Horizontal, CELL, None));
        assert!(!validate_prepared(&tiny, SplitAxis::Vertical, CELL, None));
    }

    #[test]
    fn plan_prepared_edges_advances_only_along_matching_axis() {
        let tree = PreparedNode {
            index: 0,
            new_pixel: 300,
            axis: SplitAxis::Horizontal,
            children: vec![
                PreparedNode { index: 1, new_pixel: 120, axis: SplitAxis::Vertical, children: vec![] },
                PreparedNode {
                    index: 2,
                    new_pixel: 180,
                    axis: SplitAxis::Vertical,
                    children: vec![
                        PreparedNode { index: 3, new_pixel: 180, axis: SplitAxis::Vertical, children: vec![] },
                        PreparedNode { index: 4, new_pixel: 180, axis: SplitAxis::Vertical, children: vec![] },
                    ],
                },
            ],
        };
        let mut out = Vec::new();
        plan_prepared_edges(&tree, SplitAxis::Horizontal, 10, &mut out);
        assert_eq!(
            out,
            vec![
                AxisPlacement { index: 0, edge: 10, extent: 300 },
                AxisPlacement { index: 1, edge: 10, extent: 120 },
                AxisPlacement { index: 2, edge: 130, extent: 180 },
                AxisPlacement { index: 3, edge: 130, extent: 180 },
                AxisPlacement { index: 4, edge: 130, extent: 180 },
            ]
        );
    }

    #[test]
    fn split_helpers_match_before_and_after_edges() {
        assert!(split_sizes_fit(400, 200, 200, SplitAxis::Horizontal, CELL));
        assert!(!split_sizes_fit(400, 390, 10, SplitAxis::Horizontal, CELL));
        assert!(!split_sizes_fit(400, 210, 200, SplitAxis::Horizontal, CELL));
        assert_eq!(split_edges(50, 200, 100, true), (150, 50));
        assert_eq!(split_edges(50, 200, 100, false), (50, 250));
        assert_eq!(split_new_total(400, 10, 25), 15);
        assert!((recombine_normal_share(150, 300) - 0.5).abs() < f64::EPSILON);
    }

    #[test]
    fn plan_subtree_geometry_round_trips_mini_window_growth_without_drift() {
        let make_tree = |h0, h1| PlanNode {
            index: 0,
            width: 800,
            height: h0 + h1,
            axis: SplitAxis::Vertical,
            normal_lines: Some(1.0),
            children: vec![
                PlanNode { index: 1, width: 800, height: h0, axis: SplitAxis::Vertical, normal_lines: Some(0.5), children: vec![] },
                PlanNode { index: 2, width: 800, height: h1, axis: SplitAxis::Vertical, normal_lines: Some(0.5), children: vec![] },
            ],
        };
        let initial = make_tree(210, 210);
        let mut shrunk = Vec::new();
        // Mini-window grows by 3 lines (60px): growth goes 0 -> -60.
        plan_subtree_geometry(&initial, Rect::new(0, 0, 800, 360), (0, -60), CELL, &mut shrunk).unwrap();
        assert_eq!(shrunk[1].rect, Rect::new(0, 0, 800, 180));
        assert_eq!(shrunk[2].rect, Rect::new(0, 180, 800, 180));

        // Restoring mini-window back to 1 line (-60 -> 0) recovers exact edges.
        let after_shrink = make_tree(shrunk[1].rect.height, shrunk[2].rect.height);
        let mut restored = Vec::new();
        plan_subtree_geometry(&after_shrink, Rect::new(0, 0, 800, 420), (-60, 0), CELL, &mut restored).unwrap();
        assert_eq!(restored[1].rect, Rect::new(0, 0, 800, 210));
        assert_eq!(restored[2].rect, Rect::new(0, 210, 800, 210));
    }

    #[test]
    fn plan_subtree_geometry_rejects_below_minimum() {
        let leaf = PlanNode { index: 0, width: 100, height: 100, axis: SplitAxis::Vertical, normal_lines: Some(1.0), children: vec![] };
        let mut out = Vec::new();
        assert_eq!(
            plan_subtree_geometry(&leaf, Rect::new(0, 0, 10, 100), (0, 0), CELL, &mut out),
            Err(PlanError::BelowSafeMinimum)
        );
    }

    #[test]
    fn top_frame_bands_places_tab_bar_root_and_mini() {
        let bands = plan_top_frame_bands(TopFrameChrome {
            inner_width: 800,
            inner_height: 600,
            cell: CELL,
            prev_line: CELL.line,
            mini_lines: 2,
            mini_reserved: 20,
            hosted_mini: false,
            tab_bar_lines: 1,
        });
        assert_eq!(bands.mini_height, 40);
        assert_eq!(bands.tab_bar_height, 20);
        assert_eq!(bands.root_rect, Rect::new(0, 20, 800, 540));
        assert_eq!(bands.mini_rect, Some(Rect::new(0, 560, 800, 40)));
        assert_eq!(bands.growth, (0, -20));

        // Hosted mini-window reserves 0 pixels and produces no mini_rect.
        let hosted = plan_top_frame_bands(TopFrameChrome {
            inner_width: 800,
            inner_height: 600,
            cell: CELL,
            prev_line: CELL.line,
            mini_lines: 2,
            mini_reserved: 0,
            hosted_mini: true,
            tab_bar_lines: 0,
        });
        assert_eq!(hosted.mini_height, 0);
        assert_eq!(hosted.mini_rect, None);
        assert_eq!(hosted.root_rect, Rect::new(0, 0, 800, 600));
    }

    #[test]
    fn cell_height_change_uses_previous_line_for_mini_growth() {
        // Old line/mini_reserved = 20/20 (ungrown); incoming cell line = 10,
        // inner_height = 620 -> mini_height = 10, target root height = 610.
        let new_cell = CellSize { line: 10, column: 10 };
        let bands = plan_top_frame_bands(TopFrameChrome {
            inner_width: 800,
            inner_height: 620,
            cell: new_cell,
            prev_line: 20,
            mini_lines: 1,
            mini_reserved: 20,
            hosted_mini: false,
            tab_bar_lines: 0,
        });
        assert_eq!(bands.root_rect, Rect::new(0, 0, 800, 610));
        assert_eq!(bands.growth, (0, 0));

        // Vertical split of old root height 600 into 300+300 (non-numeric normal
        // sizes, where a stale now = -10 would freeze the first child at 300
        // instead of rescaling proportionally to 305).
        let split_no_normal = PlanNode {
            index: 0,
            width: 800,
            height: 600,
            axis: SplitAxis::Vertical,
            normal_lines: None,
            children: vec![
                PlanNode { index: 1, width: 800, height: 300, axis: SplitAxis::Vertical, normal_lines: None, children: vec![] },
                PlanNode { index: 2, width: 800, height: 300, axis: SplitAxis::Vertical, normal_lines: None, children: vec![] },
            ],
        };
        let mut out = Vec::new();
        plan_subtree_geometry(&split_no_normal, bands.root_rect, bands.growth, new_cell, &mut out).unwrap();
        assert_eq!(out[1].rect, Rect::new(0, 0, 800, 305));
        assert_eq!(out[2].rect, Rect::new(0, 305, 800, 305));

        // Unequal 200+400 split with 0.5/0.5 normal_lines: now = 0 scales to
        // 203+407 (whereas now = -10 would have shifted 5px to 205+405).
        let split_unequal = PlanNode {
            index: 0,
            width: 800,
            height: 600,
            axis: SplitAxis::Vertical,
            normal_lines: Some(1.0),
            children: vec![
                PlanNode { index: 1, width: 800, height: 200, axis: SplitAxis::Vertical, normal_lines: Some(0.5), children: vec![] },
                PlanNode { index: 2, width: 800, height: 400, axis: SplitAxis::Vertical, normal_lines: Some(0.5), children: vec![] },
            ],
        };
        out.clear();
        plan_subtree_geometry(&split_unequal, bands.root_rect, bands.growth, new_cell, &mut out).unwrap();
        assert_eq!(out[1].rect, Rect::new(0, 0, 800, 203));
        assert_eq!(out[2].rect, Rect::new(0, 203, 800, 407));

        // Reverse direction: old line 10 with 2-line mini_reserved = 20
        // (now = -10) transitioning to cell line 20 must keep now = -10.
        let grown = plan_top_frame_bands(TopFrameChrome {
            inner_width: 800,
            inner_height: 620,
            cell: CellSize { line: 20, column: 10 },
            prev_line: 10,
            mini_lines: 1,
            mini_reserved: 20,
            hosted_mini: false,
            tab_bar_lines: 0,
        });
        assert_eq!(grown.growth, (-10, 0));
    }

    #[test]
    fn dividers_fringes_margins_and_insets_match_boundaries() {
        let root = Rect::new(0, 0, 800, 580);
        let left = Rect::new(0, 0, 400, 580);
        let right = Rect::new(400, 0, 400, 580);
        assert_eq!(window_dividers(left, root, false, false, [4, 2]), [4, 2]);
        assert_eq!(window_dividers(right, root, false, false, [4, 2]), [0, 2]);
        assert_eq!(window_dividers(right, root, false, true, [4, 2]), [0, 0]);
        assert_eq!(window_dividers(left, root, true, false, [4, 2]), [0, 0]);

        // Two columns of text must stay; the divider does not count.
        let sides = |columns, fringe| Sides {
            margins: Sides::margin_pixels(columns, 10), fringes: [fringe; 2], divider: 4, ..Sides::default()
        };
        assert!(sides([3, 3], 10).leave_text(100, 10));
        assert!(!sides([3, 3], 11).leave_text(100, 10));
        assert!(!sides([429_496_730, 3], 10).leave_text(100, 10), "a margin past every width is refused, not wrapped to 4 pixels");

        let sides = sides([1, 2], 8);
        assert_eq!((sides.start(), sides.body_width(200), sides.body_width(40)), (18, 150, -10));
        assert_eq!(sides.text_rect(Rect::new(10, 20, 200, 100), 2), Rect::new(28, 20, 150, 98));
        assert_eq!(sides.text_rect(Rect::new(10, 20, 40, 100), 2).width, 0);
        assert_eq!(stable_body_cells(200, 100, sides, 2, true, CELL), (15, 3));
    }

    #[test]
    fn a_measure_centres_the_text_and_leaves_what_the_sides_already_take() {
        use Part::{LeftFringe, LeftMargin, RightFringe, RightMargin, Text};
        let bare = Sides::default();
        assert_eq!(bare.centred(961, Some(720)).margins, [120, 121]);
        assert_eq!([719, 720, 721, 722].map(|width| bare.centred(width, Some(720)).margins), [[0, 0], [0, 0], [0, 1], [1, 1]]);
        assert_eq!(bare.centred(961, None), bare);
        let sides = Sides { margins: [30, 50], fringes: [8, 8], divider: 5, ..bare };
        let wide = sides.centred(961, Some(720));
        assert_eq!((wide.margins, wide.start(), wide.body_width(961)), ([100, 120], 108, 720));
        assert_eq!(sides.centred(40, Some(720)), sides, "a window its sides already fill");
        // The room past the margins it was given is the text's.
        assert_eq!([0, 69, 70, 99, 100, 108, 828, 836, 885, 886, 955].map(|x| wide.part(720, x)),
                   [Text, Text, LeftMargin, LeftMargin, LeftFringe, Text, RightFringe, RightMargin, RightMargin, Text, Text]);
        assert_eq!(wide.edges(720), [[100, 70], [828, 836]]);
        let outside = Sides { fringes_outside_margins: true, ..wide };
        assert_eq!([7, 8, 77, 78, 107, 108, 828, 877, 878, 947, 948].map(|x| outside.part(720, x)),
                   [LeftFringe, Text, Text, LeftMargin, LeftMargin, Text, RightMargin, RightMargin, Text, Text, RightFringe]);
    }

    #[test]
    fn part_at_and_side_edges_respect_fringes_outside_margins() {
        let sides = Sides { margins: [20, 20], fringes: [8, 8], divider: 4, ..Sides::default() };
        let inside = WindowPartMetrics {
            width: 200,
            height: 120,
            body_width: 120,
            mode_line: 20,
            tab_line: 0,
            header_line: 16,
            sides,
            bottom_divider: 2,
        };
        assert_eq!(part_at(inside, 10, 118), Part::BottomDivider);
        assert_eq!(part_at(inside, 196, 50), Part::RightDivider);
        assert_eq!(part_at(inside, 50, 100), Part::ModeLine);
        assert_eq!(part_at(inside, 50, 10), Part::HeaderLine);
        assert_eq!(part_at(inside, 5, 50), Part::LeftMargin);
        assert_eq!(part_at(inside, 22, 50), Part::LeftFringe);
        assert_eq!(part_at(inside, 30, 50), Part::Text);
        assert_eq!(part_at(inside, 150, 50), Part::RightFringe);
        assert_eq!(part_at(inside, 160, 50), Part::RightMargin);
        assert_eq!(sides.edges(120), [[20, 0], [148, 156]]);

        let outside = WindowPartMetrics { sides: Sides { fringes_outside_margins: true, ..sides }, ..inside };
        assert_eq!(part_at(outside, 5, 50), Part::LeftFringe);
        assert_eq!(part_at(outside, 10, 50), Part::LeftMargin);
        assert_eq!(part_at(outside, 150, 50), Part::RightMargin);
        assert_eq!(part_at(outside, 170, 50), Part::RightFringe);
        assert_eq!(outside.sides.edges(120), [[0, 8], [168, 148]]);
        // Without margins each side is all fringe, wherever it stands.
        for fringes_outside_margins in [false, true] {
            let bare = WindowPartMetrics { sides: Sides { margins: [0, 0], fringes_outside_margins, ..sides }, ..inside };
            assert_eq!([0, 7, 8, 127, 128, 135].map(|x| part_at(bare, x, 50)),
                       [Part::LeftFringe, Part::LeftFringe, Part::Text, Part::Text, Part::RightFringe, Part::RightFringe]);
        }
        assert_eq!(Part::Text.name(), None);
        assert_eq!(Part::ModeLine.name(), Some("mode-line"));

        // A tab line stacks above the header line.
        let tabbed = WindowPartMetrics { tab_line: 24, ..inside };
        assert_eq!(part_at(tabbed, 50, 10), Part::TabLine);
        assert_eq!(part_at(tabbed, 50, 30), Part::HeaderLine);
        assert_eq!(part_at(tabbed, 50, 41), Part::Text);
        assert_eq!(Part::TabLine.name(), Some("tab-line"));
    }

    #[test]
    fn cell_and_pixel_arithmetic_helpers_handle_boundaries() {
        assert_eq!(frame_inner_size(800, 600, 10), Some((780, 580)));
        assert_eq!(frame_inner_size(10, 600, 10), None);
        assert_eq!(resize_mini_window_lines(400, 20, 360, 60, 20), Some(3));
        assert_eq!(resize_mini_window_lines(400, 20, 360, 50, 20), None);
        assert_eq!(resize_mini_window_lines(400, 20, 420, 0, 20), None);
        assert_eq!(total_cells(25, 10, false), 2);
        assert_eq!(total_cells(25, 10, true), 3);
        assert_eq!(compute_new_pixel(100, 50, true), Some(150));
        assert_eq!(compute_new_pixel(100, -150, true), None);
        assert_eq!(compute_new_pixel(100, 50, false), Some(50));
        assert_eq!(body_height_pixels(200, 20, 0, 20, 2), 158);
        assert_eq!(body_height_pixels(200, 20, 24, 20, 2), 134);
    }
}
