//! `line-spacing`: the room each glyph of a window has above and below it.
use super::{Result, Value, Vm};
use crate::data::Object;
use crate::known::Known;
use romacs_display_protocol::px;
use romacs_layout_input::Spacing;

impl Vm {
    /// The room of the rows of WINDOW showing BUFFER. The mini-window has
    /// none.
    pub(crate) fn window_spacing(&mut self, window: Value, buffer: Value) -> Result<Spacing> {
        if self.window(window)?.mini { return Ok(Spacing::default()); }
        self.buffer_spacing(window, buffer)
    }

    /// The room BUFFER's rows would have in WINDOW: its `line-spacing`, else
    /// the frame's, at most `MOST_LINES`. A terminal's screen and a batch
    /// session have none.
    fn buffer_spacing(&mut self, window: Value, buffer: Value) -> Result<Spacing> {
        if !self.ui.window_system_open() || self.terminal_binding_for_buffer(buffer).is_some() { return Ok(Spacing::default()); }
        let frame = self.window(window)?.frame;
        let own = self.buffer_known(buffer, Known::LineSpacing)?;
        let value = if own == Value::NIL { self.frame_parameter_known(frame, Known::LineSpacing)?.unwrap_or(Value::NIL) } else { own };
        if value == Value::NIL { return Ok(Spacing::default()); }
        let parts = self.cons_pair_if(value).map_or([value, Value::NIL], |(above, below)| [above, below]);
        let table = self.display_faces_for(window, buffer)?;
        let line = self.default_row_height(&table);
        let [first, second] = parts.map(|part| self.spacing_pixels(part, line));
        let total = room(first + second).min(room(MOST_LINES * f64::from(line)));
        // One number is halved, an odd pixel above.
        let above = if self.cons_pair_if(value).is_some() { room(first).min(total) } else { total.div_ceil(2) };
        Ok(Spacing { above, below: total - above })
    }

    /// The height of a row of plain text in WINDOW, or by default of the
    /// current buffer in the selected one: of its default face, taller where
    /// the text is zoomed, with its room; and that room.
    pub(crate) fn plain_row(&mut self, window: Option<Value>) -> Result<(u32, Spacing)> {
        let (selected, current) = (self.selected_window_value()?, self.buffer_cell());
        let shown = self.window(window.unwrap_or(selected))?.buffer;
        // Another buffer than the shown one may be on its way to any window.
        let (window, buffer) = window.map_or((selected, current), |window| (window, shown));
        let spacing = if shown == buffer { self.window_spacing(window, buffer)? } else { self.buffer_spacing(window, buffer)? };
        let table = self.display_faces_for(window, buffer)?;
        Ok((self.default_row_height(&table).max(1) + spacing.total(), spacing))
    }

    /// The height of a row of plain text in WINDOW (`plain_row`).
    pub(crate) fn window_row_height(&mut self, window: Value) -> Result<u32> { Ok(self.plain_row(Some(window))?.0) }

    /// The pixels of PART of a `line-spacing`: itself, or that fraction of
    /// a default row LINE pixels tall.
    fn spacing_pixels(&self, part: Value, line: u32) -> f64 {
        match (part.integer_value(), self.object_if(part)) {
            (Some(n), _) => px::signed64(n).max(0.0),
            (_, Some(Object::Float(part))) => (part * f64::from(line)).max(0.0),
            _ => 0.0,
        }
    }
}

/// The most room a row has, in lines: with more a small window would show
/// no row at all.
const MOST_LINES: f64 = 2.0;

/// PIXELS whole, and as many as a row can have at most.
fn room(pixels: f64) -> u16 { u16::try_from(px::truncate64(pixels)).unwrap_or(u16::MAX) }
