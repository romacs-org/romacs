//! Paint a root frame or one of its child layers. The engine retains each
//! one's window glyphs through blinks, point moves and bar-only updates.
use super::{LayoutEngine, Store, color, differ, face_at, ink, new_frame, px, window, window_cursor};
use crate::bars::paint_bars;
use crate::catalog::stamp;
use crate::placed::{hide_cursors_off, place_busy_logo, placed_windows};
use romacs_display_protocol::frame_glyphs::Selected;
use romacs_display_protocol::font::{CharFontTable, ResolvedFontTable, ShapedClusterTable};
use romacs_display_protocol::{
    Color, DisplayFrameId, DisplayWindowId, FaceId, FrameFaceMap, FrameGlyphBuffer, FrameGlyphBuilder, ParentFrameRect,
    PresentedFramePlacement, Rect, TextBlock,
};
use romacs_layout_input::{ChildFrameSnapshot, FrameChrome, FrameSnapshot, OneColumn, WindowEnd};
use std::rc::Rc;
use std::sync::Arc;

/// A frame laid out with every cursor, as if none were turned off.
pub(super) struct Laid {
    snapshot: Rc<FrameSnapshot>,
    cursor: Option<(u64, Color)>,
    /// The room round its windows their ink reaches into (`paint_frame`).
    padding: u32,
    /// The background its windows' separators are tinted from
    /// (`separate_windows`), when a child frame draws them.
    separators: Option<[u8; 3]>,
    pub(super) frame: FrameGlyphBuffer,
    /// Where in FRAME its windows end and its bars begin.
    bars: Bars,
    ends: Vec<WindowEnd>,
}

/// What a frame held when its windows were laid out and its bars were
/// not yet: its rounded fills, the first face id after its windows' faces,
/// and its font tables, shared with the frame until its bars add to them.
/// Its bars' glyphs are their own (`Glyphs::begin_bars`).
struct Bars {
    fills: usize,
    next_face: u32,
    faces: FrameFaceMap,
    fonts: ResolvedFontTable,
    char_fonts: CharFontTable,
    shaped_clusters: ShapedClusterTable,
}

impl Bars {
    fn of(frame: &FrameGlyphBuffer, next_face: u32) -> Self {
        Bars {
            fills: frame.rounded_fills.len(), next_face,
            faces: frame.faces.clone(), fonts: frame.fonts.clone(),
            char_fonts: frame.char_fonts.clone(), shaped_clusters: frame.shaped_clusters.clone(),
        }
    }

    /// Restore the faces and glyphs the windows alone published.
    fn undo(&self, frame: &mut FrameGlyphBuffer) {
        frame.rows.drop_bars();
        frame.rounded_fills.truncate(self.fills);
        frame.faces = self.faces.clone();
        frame.fonts = self.fonts.clone();
        frame.char_fonts = self.char_fonts.clone();
        frame.shaped_clusters = self.shaped_clusters.clone();
    }
}

impl LayoutEngine {
    /// SNAPSHOT laid out at PRESENTATION. A frame that differs from the last
    /// one only in which cursors are off (GNU's blink, `internal-show-cursor`)
    /// is not laid out again: the last layout shows it, less those cursors.
    ///
    /// # Errors
    /// Returns an error for an invalid frame or presentation, or if a
    /// window or bar cannot be laid out with the available fonts.
    pub fn layout_frame(&mut self, snapshot: &Rc<FrameSnapshot>, presentation: u64, cursor: Option<(u64, Color)>) -> Result<(FrameGlyphBuffer, Vec<WindowEnd>), String> {
        self.store.adopt_catalog();
        let (mut frame, ends) = layout_retained(&mut self.last, snapshot, 0, presentation, cursor, &mut self.store)?;
        frame.afterglow = snapshot.chrome.style.afterglow;
        Ok((frame, ends))
    }

    /// SNAPSHOT's child frames laid out at PRESENTATION, each its own frame
    /// placed over the root frame, lowest first, and their windows' ends.
    /// The root frame's layout never depends on them. Each is retained as
    /// the root is, while it is shown.
    ///
    /// # Errors
    /// Returns an error if a child has an invalid placement, presentation
    /// or stacking index, or if laying out its windows fails.
    pub fn layout_children(&mut self, snapshot: &FrameSnapshot, presentation: u64, cursor: Option<(u64, Color)>) -> Result<(Vec<FrameGlyphBuffer>, Vec<WindowEnd>), String> {
        let mut kept = std::mem::take(&mut self.children);
        let mut frames = Vec::with_capacity(snapshot.children.len());
        let mut ends = Vec::new();
        for (z, child) in snapshot.children.iter().enumerate() {
            let z = i32::try_from(z).map_err(|_| "too many child frames")?;
            let mut last = kept.iter().position(|laid| laid.snapshot.id == child.id).map(|at| kept.remove(at));
            let (frame, child_ends) = layout_child(&mut last, snapshot, child, presentation, z, cursor, &mut self.store)?;
            self.children.extend(last);
            frames.push(frame);
            ends.extend(child_ends);
        }
        romacs_layout_input::cancel::check()?;
        Ok((frames, ends))
    }
}

impl Laid {
    /// A growing face table moves band face IDs even when all faces seen
    /// in both snapshots still agree. Only reuse the bands at the same IDs.
    fn can_reuse_windows(&self, next: &FrameSnapshot) -> bool {
        let old = &self.snapshot;
        old.tab_bar.is_some() == next.tab_bar.is_some()
            && old.pane_headers.is_some() == next.pane_headers.is_some()
            && old.windows_lay_out_like(next, false)
            && old.windows.iter().zip(&next.windows).all(|(a, b)| a.snapshot.faces.len() == b.snapshot.faces.len())
    }

    fn refresh(&mut self, next: &Rc<FrameSnapshot>, store: &mut Store) -> Result<(), String> {
        store.frame_rules(next);
        let bars = self.snapshot.tab_bar != next.tab_bar || self.snapshot.pane_headers != next.pane_headers;
        if bars { self.bars.undo(&mut self.frame); }
        // The windows agree apart from point. A bar-only update walks none.
        if !bars || self.snapshot.windows.iter().zip(&next.windows).any(|(a, b)| a.snapshot.point_byte != b.snapshot.point_byte) {
            self.move_cursors(next, store)?;
        }
        if bars {
            paint_bars(&mut self.frame, next, store, self.bars.next_face)?;
            self.frame.layout_identity = next_layout_identity();
        }
        if store.check {
            let (mut whole, _, ends) = paint_frame(next, self.frame.presentation_id.get(), self.cursor, self.padding, store)?;
            whole.layout_identity = self.frame.layout_identity;
            if whole != self.frame {
                store.mismatch(&format!("a frame of moved cursors paints otherwise than a whole one: {}", differ(&whole, &self.frame)));
            }
            if ends != self.ends { store.mismatch(&format!("a frame of moved cursors ends {:?}, whole {ends:?}", self.ends)); }
        }
        self.snapshot = Rc::clone(next);
        Ok(())
    }

    /// Its layout's identity, shown with SEPARATORS over its windows: others
    /// are other glyphs, so another identity.
    fn identity_with(&mut self, separators: Option<[u8; 3]>) -> u64 {
        if self.separators != separators {
            self.separators = separators;
            self.frame.layout_identity = next_layout_identity();
        }
        self.frame.layout_identity
    }

    /// Place the cursors and ends of NEXT's windows. A window whose point
    /// stayed keeps its own: nothing else of it moved.
    fn move_cursors(&mut self, next: &FrameSnapshot, store: &mut Store) -> Result<(), String> {
        // At most one a window, in the windows' order.
        let mut cursors = std::mem::take(&mut self.frame.window_cursors).into_iter().peekable();
        store.pass(|store| {
            for ((old, placed), end) in self.snapshot.windows.iter().zip(&next.windows).zip(&mut self.ends) {
                let held = cursors.next_if(|cursor| cursor.window_id.get() == placed.snapshot.id.cast_signed());
                if old.snapshot.point_byte == placed.snapshot.point_byte {
                    self.frame.window_cursors.extend(held);
                    continue;
                }
                let origin = (px::of(placed.x), px::of(placed.y));
                let cursor = window_cursor(placed, self.cursor);
                let paint = window::Paint::Cursor(&mut self.frame);
                *end = store.kept(&OneColumn, |kept| window::append_window(&placed.snapshot, paint, kept, origin, ink::Room::default(), cursor))?;
            }
            Ok(())
        })
    }
}

/// SNAPSHOT laid out at PRESENTATION, from the layout LAST keeps of it
/// where that still holds, its windows' ink reaching into the PADDING
/// round them.
fn layout_retained(last: &mut Option<Laid>, snapshot: &Rc<FrameSnapshot>, padding: u32, presentation: u64, cursor: Option<(u64, Color)>, store: &mut Store) -> Result<(FrameGlyphBuffer, Vec<WindowEnd>), String> {
    // Another frame, font catalog or padding invalidates the retained layout.
    if last.as_ref().is_some_and(|laid| laid.frame.font_catalog_generation != store.catalog || laid.snapshot.id != snapshot.id || laid.padding != padding) {
        *last = None;
    }
    let laid = match &mut *last {
        Some(laid) if laid.cursor == cursor && laid.snapshot.lays_out_like(snapshot) => laid,
        Some(laid) if laid.cursor == cursor && laid.can_reuse_windows(snapshot) => {
            // Refresh edits the retained frame in place. On failure it
            // no longer represents the snapshot that would reuse it.
            if let Err(error) = laid.refresh(snapshot, store) {
                *last = None;
                return Err(error);
            }
            laid
        }
        slot => {
            let (mut frame, bars, ends) = paint_frame(snapshot, presentation, cursor, padding, store)?;
            frame.layout_identity = next_layout_identity();
            slot.insert(Laid { snapshot: Rc::clone(snapshot), cursor, padding, separators: None, frame, bars, ends })
        }
    };
    romacs_layout_input::cancel::check()?;
    let mut frame = laid.frame.clone();
    stamp(&mut frame, snapshot.id, presentation, store.catalog)?;
    frame.background_alpha = snapshot.background_alpha;
    frame.busy_logo_foreground = snapshot.chrome.focus.map(color);
    frame.busy_plate = snapshot.chrome.busy_plate.map(|(ink, radius)| (color(ink), radius));
    hide_cursors_off(&mut frame, &snapshot.windows);
    Ok((frame, laid.ends.clone()))
}

/// A fresh `FrameGlyphBuffer::layout_identity`: every new layout gets
/// one, and a frame reused from the last layout keeps it.
fn next_layout_identity() -> u64 {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
}

/// Say that the boxes of FRAME from FIRST on that select do so in BUFFER.
fn own_selections(frame: &mut FrameGlyphBuffer, first: usize, buffer: Option<u64>) {
    if frame.blocks[first..].iter().all(|block| block.selected.is_none()) { return; }
    for selected in Arc::make_mut(&mut frame.blocks)[first..].iter_mut().filter_map(|block| block.selected.as_mut()) { selected.buffer = buffer; }
}

/// SNAPSHOT laid out with every cursor its windows own, on or off, its
/// windows' ink reaching into the PADDING round them no window owns.
fn paint_frame(snapshot: &FrameSnapshot, presentation: u64, cursor: Option<(u64, Color)>, padding: u32, store: &mut Store) -> Result<(FrameGlyphBuffer, Bars, Vec<WindowEnd>), String> {
    let (windows, size, chrome) = (&snapshot.windows, (snapshot.width, snapshot.height), &snapshot.chrome);
    store.frame_rules(snapshot);
    let first = windows.first().ok_or("empty frame")?;
    let mut frame = new_frame(snapshot.id, size.0, size.1, presentation, store.catalog)?;
    frame.background = color(first.snapshot.faces.first().ok_or("missing face")?.background);
    frame.busy_caption = chrome.busy_caption.map(|ink| (color(ink), FaceId::of_default()));
    let mut ends = Vec::with_capacity(windows.len());
    let paddings = ink::paddings(windows, size.0, padding);
    let mut next_face = 0u32;
    store.pass(|store| {
        for (placed, &padding) in placed_windows(windows, size).zip(&paddings) {
            let placed = placed?;
            let cursor = window_cursor(placed, cursor);
            let echo_face = (placed.snapshot.id == chrome.minibuffer).then_some(next_face);
            let boxes = frame.blocks.len();
            ends.push(store.window(&placed.snapshot, Some((&mut frame, &mut next_face)), ((px::of(placed.x), px::of(placed.y)), padding), cursor, &snapshot.no_font, &OneColumn)?);
            own_selections(&mut frame, boxes, placed.buffer_id);
            if let (Some(ink), Some(face)) = (chrome.busy_caption, echo_face.map(FaceId::new))
                && frame.faces.contains_key(&face)
            {
                frame.busy_caption = Some((color(ink), face));
            }
        }
        Ok(())
    })?;
    let bars = Bars::of(&frame, next_face);
    paint_bars(&mut frame, snapshot, store, next_face)?;
    place_busy_logo(&mut frame, snapshot, &ends);
    Ok((frame, bars, ends))
}

/// SNAPSHOT's windows as panes (VM2-PANE-CHROME): each window's box (its
/// text area, margins and fringes, not its dividers) but the
/// mini-window's, with the frame's corners and hairline, the selected
/// window's edge in the focus colour and all but the lit one dimmed; none
/// in GNU's look.
pub(super) fn panes(snapshot: &FrameSnapshot) -> Vec<romacs_display_protocol::Pane> {
    let chrome = &snapshot.chrome;
    if !chrome.drawn() { return vec![]; }
    snapshot.windows.iter().filter(|placed| placed.snapshot.id != chrome.minibuffer).map(|placed| {
        let (left, right) = placed.snapshot.chrome.insets();
        let selected = placed.snapshot.id == chrome.selected;
        let edge = if selected { chrome.focus.or(chrome.border) } else { chrome.border };
        // A pane's box holds its header, the tab-line slot above its body; a floating one sits on the body.
        let header = snapshot.pane_headers.iter().flat_map(|h| &h.headers).find(|h| h.window == placed.snapshot.id && h.shape != romacs_layout_input::HeaderShape::Float).map_or(0, |h| h.height);
        let y = placed.y.saturating_sub(header);
        romacs_display_protocol::Pane {
            bounds: Rect::new(px::of(placed.x - left), px::of(y), px::of(left + placed.snapshot.width + right), px::of(placed.y - y + placed.snapshot.height)),
            radius: px::of(chrome.radius),
            edge: edge.map(color),
            dim: if placed.snapshot.id == chrome.lit { 0.0 } else { chrome.dim },
        }
    }).collect()
}

/// CHILD of ROOT as a frame to lay out: its own windows, shared, under
/// ROOT's fonts, with no bars, panes or children.
fn child_snapshot(root: &FrameSnapshot, child: &ChildFrameSnapshot) -> FrameSnapshot {
    FrameSnapshot {
        font_selection: root.font_selection,
        font_alternatives: root.font_alternatives.clone(),
        fontsets: std::sync::Arc::clone(&root.fontsets),
        id: child.id,
        width: child.width,
        height: child.height,
        windows: child.windows.clone(),
        background_alpha: child.background_alpha,
        children: vec![],
        tab_bar: None,
        chrome: FrameChrome::default(),
        pane_headers: None,
        no_font: root.no_font.clone(),
    }
}

/// CHILD of SNAPSHOT as a frame of its own: its windows inside its border,
/// on its background, placed over the root frame at stacking Z. A child
/// window has the cursor only when it is the selected window.
fn layout_child(last: &mut Option<Laid>, snapshot: &FrameSnapshot, child: &ChildFrameSnapshot, presentation: u64, z: i32, cursor: Option<(u64, Color)>, store: &mut Store) -> Result<(FrameGlyphBuffer, Vec<WindowEnd>), String> {
    if child.id == 0 || child.id == snapshot.id || child.windows.is_empty() { return Err("invalid child frame".into()); }
    let cursor = cursor.filter(|(id, _)| child.windows.iter().any(|w| w.snapshot.id == *id))
        .map(|(id, root)| (id, child.cursor_color.map_or(root, color)));
    let padding = if child.radius > 0 { child.border } else { 0 };
    let (mut frame, ends) = layout_retained(last, &Rc::new(child_snapshot(snapshot, child)), padding, presentation, cursor, store)?;
    if let Some(laid) = last {
        let separated = child.radius > 0 && child.windows.len() > 1;
        frame.layout_identity = laid.identity_with(separated.then_some(child.background));
    }
    frame.pointer_passthrough = child.pointer_passthrough;
    frame.background = color(child.background);
    frame.border_width = px::of(child.border);
    frame.border_color = color(child.border_color);
    frame.frame_placement = PresentedFramePlacement::new(
        DisplayFrameId::new(child.id), frame.presentation_id, Some(DisplayFrameId::new(snapshot.id)),
        ParentFrameRect::new(px::signed(i64::from(child.x)), px::signed(i64::from(child.y)), frame.width, frame.height).map_err(|e| e.to_string())?, z,
    );
    let style = &snapshot.chrome.style;
    frame.layer = layer_look(child, snapshot);
    frame.afterglow = style.afterglow;
    let selected = child.selection.and_then(|row| selection_box(child, ends.first()?, row, style));
    if let Some(selected) = selected { Arc::make_mut(&mut frame.blocks).insert(0, selected); }
    // A rounded layer is light, not chrome: its border is padding, unpainted,
    // and a hairline parts its stacked windows (a picker's input from its list).
    if child.radius > 0 {
        frame.border_width = 0.0;
        separate_windows(child, &mut frame);
    }
    Ok((frame, ends))
}

/// How CHILD looks over ROOT, in its style.
fn layer_look(child: &ChildFrameSnapshot, root: &FrameSnapshot) -> romacs_display_protocol::Layer {
    let style = &root.chrome.style;
    let page = root.windows.first().and_then(|w| w.snapshot.faces.first()).map(|face| color(face.background));
    romacs_display_protocol::Layer {
        radius: px::of(child.radius),
        glow: child.glow.map(color),
        glow_light: style.glow,
        shadow: child.shadow.then_some(style.shadow),
        outline: child.outline.map(color),
        ground: child.ground.zip(page).map(|(below, color)| romacs_display_protocol::Ground {
            below: px::of(below), outlined: root.chrome.border.is_some(), color,
        }),
    }
}

/// A 1px line across CHILD above each of its windows but the topmost, in
/// its background lifted 15% toward the default foreground.
fn separate_windows(child: &ChildFrameSnapshot, frame: &mut FrameGlyphBuffer) {
    let Some(top) = child.windows.iter().map(|w| w.y).min() else { return };
    let Some(fg) = child.windows.first().and_then(|w| w.snapshot.faces.first()).map(|f| f.foreground) else { return };
    // Mix 3/20 foreground and round to the nearest channel, ties up.
    let channel = |i: usize| (17 * u32::from(child.background[i]) + 3 * u32::from(fg[i]) + 10) / 20;
    let line = Color::from_pixel(channel(0) << 16 | channel(1) << 8 | channel(2));
    // Over the windows' rows, as bars are: those stay shared with the layout kept.
    frame.rows.begin_bars();
    let mut frame = FrameGlyphBuilder::new(frame);
    for placed in child.windows.iter().filter(|w| w.y > top && w.snapshot.height > 0) {
        frame.add_background(0.0, px::of(placed.y) - 1.0, px::of(child.width), 1.0, line);
    }
}

/// The box of row ROW of CHILD's first window, laid out as END: a picker's
/// selected row (Zed's inset `ListItem`, ideas and values only): the
/// window's width and up to 4px of the padding either side, the row's
/// height, STYLE's corners, in the background of the face at the
/// row's start; none past the rows shown or under a header line. It lies
/// under the text as any box does.
fn selection_box(child: &ChildFrameSnapshot, end: &WindowEnd, row: u32, style: &romacs_layout_input::Style) -> Option<TextBlock> {
    let placed = child.windows.first()?;
    let window = &placed.snapshot;
    let shown = end.rows.get(row as usize).filter(|_| window.header_line.is_none())?;
    let face = face_at(&window.text, shown.start, 0) as usize;
    let (x, y) = (px::of(placed.x), px::of(placed.y));
    let inset = x.min(4.0);
    let (x, width) = (x - inset, px::of(window.width) + 2.0 * inset);
    Some(TextBlock {
        window: DisplayWindowId::new(window.id.cast_signed()), depth: 0,
        bounds: Rect::new(x, y + shown.y, width, shown.height), clip: Rect::new(x, y, width, px::of(window.height)),
        radius: style.band_radius,
        fill: Some(color(window.faces.get(face)?.background)), edge: None, rail: None,
        base: color(window.faces.first()?.background), within: None, selected: Some(Selected { row: u64::from(row), buffer: placed.buffer_id }),
    })
}
