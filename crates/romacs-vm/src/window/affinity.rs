//! An upstream caret belongs to a window, even while another window
//! edits the same buffer. Its marker follows edits before the boundary.
use crate::{Result, Value, Vm};

impl Vm {
    pub(crate) fn upstream_byte(&self, window: Value) -> Result<Option<usize>> {
        let w = self.window(window)?;
        if w.upstream == Value::NIL { return Ok(None); }
        let marker = self.marker(w.upstream)?;
        if marker.buffer != w.buffer { return Ok(None); }
        self.marker_byte(marker)
    }

    pub(crate) fn set_upstream(&mut self, window: Value, point: Option<Value>) -> Result<()> {
        let w = self.window(window)?;
        let (id, buffer) = (w.id, w.buffer);
        if point.is_none() && w.upstream == Value::NIL { return Ok(()); }
        let marker = if let Some(position) = point {
            let marker = self.window_marker(buffer, position)?;
            self.set_marker_bias(marker, romacs_store::Bias::Right)?;
            marker
        } else { Value::NIL };
        self.window_mut(window)?.upstream = marker;
        // A click can switch the block without changing logical point.
        self.display_state.repaint_window(id);
        Ok(())
    }
}
