//! What a window made to show a buffer records in it (window.c
//! `set_window_buffer`:4356): one more `buffer-display-count` and the time in
//! `buffer-display-time`, which `clean-buffer-list` and `ibuffer` read.
use crate::{Result, Value, Vm};

impl Vm {
    /// BUFFER is shown in a window now: its `buffer-display-count`, while an
    /// integer, counts one more showing, and `buffer-display-time` is now.
    pub(crate) fn note_buffer_shown(&mut self, buffer: Value) -> Result<()> {
        let index = buffer.index(0)?.checked_sub(1).ok_or("buffer required")?;
        let count = self.slot("buffer-display-count");
        let more = self.value_in_buffer(count, buffer)?.integer_value().and_then(|n| n.checked_add(1));
        if let Some(more) = more.and_then(|n| Value::integer(n).ok()) {
            self.set_per_buffer_of(index, "buffer-display-count", more);
        }
        let now = self.lisp_time_now()?;
        self.set_per_buffer_of(index, "buffer-display-time", now);
        Ok(())
    }

    /// A new window showing BUFFER, as `make_frame`'s and split-window's
    /// `set_window_buffer` show it (`note_buffer_shown`). A window made with
    /// no buffer yet (nil) records no showing.
    pub(crate) fn allocate_window_showing(&mut self, buffer: Value) -> Result<Value> {
        let window = self.allocate_window(buffer)?;
        if buffer != Value::NIL { self.note_buffer_shown(buffer)?; }
        Ok(window)
    }
}
