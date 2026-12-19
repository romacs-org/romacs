//! Project a window's logical point onto the glyph to draw. The VM's
//! publication and public position queries retain the logical byte.
use super::{Result, ShownText, Value, Vm, WindowSnapshot};
use crate::display::Segment;
use std::sync::Arc;
use romacs_layout_input::{CursorKind, Query, Reply, view::Split};

impl Vm {
    pub(super) fn project_caret(&mut self, window: Value, mut snapshot: Arc<WindowSnapshot>) -> Result<Arc<WindowSnapshot>> {
        let Some(byte) = self.upstream_byte(window)? else { return Ok(snapshot) };
        let buffer = self.window(window)?.buffer;
        let pos = snapshot.point_byte;
        if self.published_buffer_byte(snapshot.id, pos) != byte {
            self.window_mut(window)?.upstream = Value::NIL;
            return Ok(snapshot);
        }
        let query = Query::Split { win_start: snapshot.start_byte, pos, before: true };
        if let Some(Reply::Split(Some(split))) = self.query_snapshot(&snapshot, buffer, query)?
            && editable(self.display_state.segments(snapshot.id), split)
        {
            let snapshot = Arc::make_mut(&mut snapshot);
            snapshot.point_byte = split.cell;
            for kind in [&mut snapshot.cursor.selected, &mut snapshot.cursor.unselected] {
                if let CursorKind::Bar(width) = *kind { *kind = CursorKind::TrailingBar(width); }
            }
        }
        Ok(snapshot)
    }
}

impl ShownText {
    pub(crate) fn editable_split(&self, split: Split) -> Option<Split> {
        editable(self.segments.as_deref(), split).then(|| Split {
            cell: self.buffer_byte(split.cell), point: self.buffer_byte(split.point), ..split
        })
    }
}

/// A gap in buffer bytes or a display string between the graphemes
/// cannot be crossed by an ordinary text click.
fn editable(segments: Option<&[Segment]>, split: Split) -> bool {
    let Some(segments) = segments else { return true };
    let i = segments.partition_point(|s| s.display + s.len <= split.cell);
    let Some(first) = segments.get(i) else { return false };
    let mut at = first.display;
    let mut buffer = first.buffer;
    for s in &segments[i..] {
        if s.string || s.display != at || s.buffer != buffer { return false; }
        at += s.len;
        buffer += s.len;
        if at > split.point { return true; }
    }
    at == split.point
}
