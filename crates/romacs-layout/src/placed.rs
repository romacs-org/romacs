//! A frame's placed windows: which are refused, whose cursors are off, and
//! where the busy logo may stand over them.
use romacs_display_protocol::{FrameGlyphBuffer, px, Rect};
use romacs_layout_input::{FrameSnapshot, PlacedWindowSnapshot, WindowEnd, WindowSnapshot};

/// No cursor in one of WINDOWS whose cursor `internal-show-cursor`
/// turned off, which is a blink, or whose buffer has none, which is not.
pub(crate) fn hide_cursors_off(frame: &mut FrameGlyphBuffer, windows: &[PlacedWindowSnapshot]) {
    let ids = |hidden: fn(&WindowSnapshot) -> bool| -> Vec<i64> {
        windows.iter().filter(|w| hidden(&w.snapshot)).map(|w| w.snapshot.id.cast_signed()).collect()
    };
    let blinked = ids(|w| w.cursor_off);
    frame.cursor_blinked_off = frame.window_cursors.iter().any(|c| c.active && blinked.contains(&c.window_id.get()));
    frame.window_cursors.retain(|c| !blinked.contains(&c.window_id.get()));
}

/// Where in FRAME the busy logo may stand: the text area of the last of
/// SNAPSHOT's windows, laid out as ENDS, and each buffer's, but the
/// minibuffer's.
pub(crate) fn place_busy_logo(frame: &mut FrameGlyphBuffer, snapshot: &FrameSnapshot, ends: &[WindowEnd]) {
    let mut corner = (0, 0);
    for (placed, end) in snapshot.windows.iter().zip(ends) {
        if placed.snapshot.id == snapshot.chrome.minibuffer { continue; }
        let area = Rect::new(px::of(placed.x), end.origin_y, px::of(placed.snapshot.width), end.body_height);
        let edge = (placed.y + placed.snapshot.height, placed.x + placed.snapshot.width);
        if edge >= corner {
            corner = edge;
            frame.busy_logo_text_area = Some(area);
        }
        if let Some(id) = placed.buffer_id { frame.busy_logo_owner_areas.push((id, area)); }
    }
}

/// WINDOWS, each refused when its id repeats or its extent does not fit
/// a frame WIDTH by HEIGHT.
pub(crate) fn placed_windows(windows: &[PlacedWindowSnapshot], (width, height): (u32, u32)) -> impl Iterator<Item = Result<&PlacedWindowSnapshot, String>> {
    let mut ids = std::collections::HashSet::new();
    // An EMPTY extent draws nothing, so it cannot overflow the frame and its
    // origin is not meaningful: GNU clamps a body width to
    // `max(width / denom, 0)` (src/window.c:1136-1137) and keeps
    // redisplaying, and a window whose margins exceed its own width legally
    // has its body origin outside the frame. Requiring such a body to fit
    // rejected the whole frame and the error propagated out of the GUI loop,
    // killing redisplay. A NON-empty extent must still fit, and arithmetic
    // overflow is still refused in both cases.
    let fits = |origin: u32, extent: u32, limit: u32| match origin.checked_add(extent) {
        None => false,
        Some(end) => extent == 0 || end <= limit,
    };
    windows.iter().map(move |placed| {
        if !ids.insert(placed.snapshot.id)
            || !fits(placed.x, placed.snapshot.width, width)
            || !fits(placed.y, placed.snapshot.height, height) {
            return Err("invalid or duplicate placed window".into());
        }
        Ok(placed)
    })
}
