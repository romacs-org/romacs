//! A prefix outside the lines touched by redisplay has no effect on row
//! breaks. Validate the union of those reads with the property index.
use super::{Key, Query, QueryOpts, Range, Reply, Result, Text, Value, Vm, store_key};
use romacs_layout_input::LineWrap;
use std::cell::Cell;

pub(super) enum Scope {
    Buffer,
    Measure(Range<usize>),
    Read,
}

fn present(text: &Text, key: Key) -> bool {
    text.store().props().summary_mask() & romacs_store::props::key_bit(store_key(key)) != 0
}

fn absent(text: &Text, key: Key, range: Range<usize>) -> bool {
    text.store().props().prop_unlike_by(romacs_store::Dir::Forward, range, store_key(key), |p| p.is_none()).is_none()
}

impl Vm {
    /// Whether a query can read BUFFER directly as shown by WINDOW.
    pub(crate) fn is_plain_for_query(&mut self, window: Value, buffer: Value) -> Result<bool> {
        self.plain_view(window, buffer, false, &Scope::Buffer)
    }

    /// Truncated redisplay can validate substitutions in just the bytes
    /// the row walker read. All other queries need a whole-buffer proof.
    pub(crate) fn query_redisplay(&mut self, window: Value, buffer: Value, opts: QueryOpts, q: Query) -> Result<Option<Reply>> {
        let prefixes = self.window_line_wrap(window, buffer)? == romacs_layout_input::LineWrap::Truncate;
        if !self.plain_view(window, buffer, prefixes, &Scope::Read)? { return Ok(None); }
        self.query_buffer(window, buffer, opts, q, Some(prefixes))
    }

    pub(crate) fn plain_measurement(&mut self, window: Value, buffer: Value, span: Range<usize>) -> Result<bool> {
        let text = self.shown_text(buffer)?;
        let end = if span.is_empty() || (span.end > 0 && text.newline_at(span.end - 1)) {
            span.end.saturating_add(1).min(text.accessible().end.0)
        } else { span.end };
        self.plain_view(window, buffer, false, &Scope::Measure(span.start..end))
    }

    pub(super) fn prefixes_clear(&mut self, window: Value, buffer: Value, scope: &Scope) -> Result<bool> {
        let [line, wrap] = self.prefix_defaults(buffer)?;
        if line != Value::NIL { return Ok(false); }
        let text = self.shown_text(buffer)?;
        let clear = |key| !present(text, key) || match scope {
            Scope::Buffer => false,
            Scope::Read => true,
            Scope::Measure(span) => absent(text, key, span.clone()),
        };
        if !clear(Key::LINE_PREFIX) { return Ok(false); }
        if wrap == Value::NIL && clear(Key::WRAP_PREFIX) { return Ok(true); }
        Ok(self.window_line_wrap(window, buffer)? == LineWrap::Truncate)
    }
}

pub(super) struct Reads {
    // CELL(Plain)
    first: Cell<usize>,
    // CELL(Plain)
    last: Cell<usize>,
    wrapped: bool,
}

impl Reads {
    pub(super) fn new(text: &Text, wrap: LineWrap) -> Option<Self> {
        let wrapped = wrap != LineWrap::Truncate;
        (present(text, Key::LINE_PREFIX) || wrapped && present(text, Key::WRAP_PREFIX))
            .then(|| Self { first: Cell::new(usize::MAX), last: Cell::new(0), wrapped })
    }

    pub(super) fn include(&self, range: &Range<usize>) {
        self.first.set(self.first.get().min(range.start));
        self.last.set(self.last.get().max(range.end));
    }

    pub(super) fn intersects(self, text: &Text) -> bool {
        let first = self.first.get();
        let bounds = text.accessible();
        if first == usize::MAX { return false; }
        let head = crate::window::line_start(text, bounds.start.0, first);
        let end = self.last.get().saturating_add(1).min(bounds.end.0);
        !absent(text, Key::LINE_PREFIX, head..end) || self.wrapped && !absent(text, Key::WRAP_PREFIX, head..end)
    }
}
